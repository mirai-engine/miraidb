package sqlite_compat

import "base:intrinsics"

// c_va_arg reads the next C variable argument of type T, as C's va_arg does.
//
// On x86-64 System V (Linux, the BSDs) the va_list is read by hand: LLVM's
// va_arg instruction, which intrinsics.c_va_arg lowers to, is miscompiled there
// in an unoptimized build when the va_list arrives through a pointer: its
// address was read from a stack slot the code never wrote, and sqlite3_mprintf
// crashed on its first argument in a -debug build (DE-19, found by the
// sanitized suite on glibc). printf.odin's readers take it that way. The layout is the
// ABI's: an integer or a pointer comes from the six general registers' save area
// while gp_offset is under 48, a double from the eight vector registers' while
// fp_offset is under 176, and then from the stack, eight bytes each. Elsewhere
// (Windows, where a va_list is a char*, and arm64) the intrinsic is used.
when ODIN_ARCH == .amd64 && ODIN_OS != .Windows {
	@(private)
	Sysv_Va_List :: struct {
		gp_offset:         u32,
		fp_offset:         u32,
		overflow_arg_area: [^]u8,
		reg_save_area:     [^]u8,
	}

	#assert(size_of(intrinsics.c_va_list) == size_of(Sysv_Va_List))

	@(private)
	c_va_arg :: proc "contextless" (list: ^intrinsics.c_va_list, $T: typeid) -> T
		where size_of(T) <= 8 && (intrinsics.type_is_integer(T) || intrinsics.type_is_pointer(T) ||
		intrinsics.type_is_multi_pointer(T) || intrinsics.type_is_cstring(T) || T == f64) {
		v := (^Sysv_Va_List)(list)
		word: u64
		when T == f64 {
			if v.fp_offset < 176 {
				word = (^u64)(&v.reg_save_area[v.fp_offset])^
				v.fp_offset += 16
				return transmute(f64)word
			}
		} else {
			if v.gp_offset < 48 {
				word = (^u64)(&v.reg_save_area[v.gp_offset])^
				v.gp_offset += 8
				// The low bytes are the value: x86-64 is little-endian.
				return (^T)(&word)^
			}
		}
		word = (^u64)(v.overflow_arg_area)^
		v.overflow_arg_area = v.overflow_arg_area[8:]
		return (^T)(&word)^
	}
} else {
	@(private)
	c_va_arg :: #force_inline proc "contextless" (list: ^intrinsics.c_va_list, $T: typeid) -> T {
		return intrinsics.c_va_arg(list, T)
	}
}
