package tests

import "core:testing"
import "core:time"

import db "../engine"

// A result decoder handed a server's error answers that error, at once: it read
// the error's bytes as a result, took them for a count of columns in the
// billions and looped on empty strings for minutes. A message whose counts its
// bytes cannot hold is refused as truncated.
@(test)
test_a_result_decoder_answers_an_error_message_at_once :: proc(t: ^testing.T) {
	message := db.wire_encode_error(db.errf(.Invalid_Argument, "variable answer is not set"))
	defer delete(message)
	started := time.now()
	result, err := db.wire_decode_result(message, context.allocator)
	defer db.error_free(&err)
	defer db.sql_result_destroy(&result)
	testing.expect(t, time.since(started) < time.Second)
	testing.expect_value(t, err.kind, db.Error_Kind.Invalid_Argument)
	testing.expect_value(t, err.message, "variable answer is not set")

	// A result message that claims more columns than it has bytes for.
	forged := make([]u8, 4 + 24 + 4)
	defer delete(forged)
	forged[0] = u8(db.WIRE_RESULT)
	forged[4 + 24], forged[4 + 25], forged[4 + 26], forged[4 + 27] = 0xff, 0xff, 0xff, 0x7f
	started = time.now()
	bad, bad_err := db.wire_decode_result(forged, context.allocator)
	defer db.error_free(&bad_err)
	defer db.sql_result_destroy(&bad)
	testing.expect(t, time.since(started) < time.Second)
	testing.expect(t, !db.error_ok(bad_err))
}
