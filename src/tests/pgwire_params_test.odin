package tests

import "core:testing"

import db "../engine"

// A text parameter whose type the client left open is read as a number only
// when it is written the one way a number prints: anything else is the text
// the client sent (AUDIT-14 R-8). strconv took '00123' as 123, '0x10' as 16
// and '1_000' as 1000, and wrapped twenty digits.

@(private = "file")
param_text :: proc(t: ^testing.T, text: string, oid: u32 = 0) -> db.Value {
	value, ok := db.pg_decode_param(transmute([]u8)text, false, oid)
	testing.expect(t, ok)
	return value
}

@(private = "file")
expect_text :: proc(t: ^testing.T, text: string, oid: u32 = 0, loc := #caller_location) {
	value := param_text(t, text, oid)
	defer db.value_deep_free(value, context.allocator)
	testing.expectf(t, value.kind == .String && value.s == text, "%q came back as %v", text, value, loc = loc)
}

@(test)
test_a_text_parameter_keeps_what_is_not_a_number :: proc(t: ^testing.T) {
	expect_text(t, "00123")
	expect_text(t, "0x10")
	expect_text(t, "1_000")
	expect_text(t, "+5")
	expect_text(t, "-0012.5")
	expect_text(t, " 7")
	// Past 64 bits an integer is not wrapped into one that fits.
	expect_text(t, "18446744073709551616")
	expect_text(t, "-9223372036854775809")
	// A parameter the client declared as text is text, whatever it reads as.
	expect_text(t, "42", 25)
	expect_text(t, "1.5", 1043)
}

@(test)
test_a_text_parameter_reads_a_number_written_plainly :: proc(t: ^testing.T) {
	value := param_text(t, "123")
	testing.expect(t, value.kind == .Int && value.i == 123)
	value = param_text(t, "-9223372036854775808")
	testing.expect(t, value.kind == .Int && value.i == min(i64))
	value = param_text(t, "0")
	testing.expect(t, value.kind == .Int && value.i == 0)
	value = param_text(t, "18446744073709551615")
	testing.expect(t, value.kind == .Uint && value.u == max(u64))
	value = param_text(t, "2.5")
	testing.expect(t, value.kind == .Float && value.f == 2.5)
	value = param_text(t, "0.5e3")
	testing.expect(t, value.kind == .Float && value.f == 500)
}
