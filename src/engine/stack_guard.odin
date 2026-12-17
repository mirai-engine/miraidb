package engine

import "base:intrinsics"

// --- Stack room --------------------------------------------------------------
//
// Some SQL nests by recursion: a trigger whose body fires another trigger, a
// view that reads a view. SQLite bounds those by count (1000 triggers deep),
// and a count alone does not protect this engine: a level costs tens of
// kilobytes of stack, and a thread's stack is 1 MiB on Windows, so a chain of 23
// triggers ended the process. stack_room_low says when the running thread has
// less than STACK_RESERVE left, and the nesting is refused with an error before
// it overflows.

// STACK_RESERVE is the stack a level must leave for the work after it: the
// statement it runs and the error it may unwind with. AddressSanitizer pads
// every frame with redzones, so a sanitized build leaves four times as much: a
// chain of triggers overflowed 128 KiB there (DE-19, the sanitized suite).
STACK_RESERVE :: 512 * 1024 when .Address in ODIN_SANITIZER_FLAGS else 128 * 1024

// stack_room_low reports whether the calling thread has less than STACK_RESERVE
// of its stack left. A platform that does not say where the stack ends answers
// false, and its nesting is bounded by the counts alone.
//
// It is not instrumented: AddressSanitizer on Linux moves a local whose address
// is taken to a "fake stack" on the heap (detect_stack_use_after_return, on by
// default there), and the marker's address would then say nothing about the
// thread's stack: every trigger was refused as too deep (DE-19, the sanitized
// suite on glibc).
@(no_sanitize_address)
stack_room_low :: proc() -> bool {
	low := stack_low_limit()
	if low == 0 do return false
	marker: u8
	here := uintptr(&marker)
	intrinsics.volatile_store(&marker, 0)
	return here < low + STACK_RESERVE
}

// stack_low_limit is the lowest address of the calling thread's stack (stacks
// grow down on every platform this engine builds for), found once per thread.
@(private)
stack_low_limit :: proc() -> uintptr {
	@(thread_local) cached: uintptr
	@(thread_local) known: bool
	if !known {
		cached = stack_os_low_limit()
		known = true
	}
	return cached
}
