package tests

import "core:testing"

import db "../engine"

// A string or blob past the length limit is "too big", whichever function
// grows it, before the value is built (AUDIT-14 R-11). The limit is lowered on
// this thread, as sqlite3_limit lowers it for a connection, so the test does
// not need gigabytes.
@(test)
test_values_past_the_length_limit_are_too_big :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, err.kind == .None, "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE w (v TEXT)")
	run_done(t, store, "INSERT INTO w VALUES ('abcdefghij'), ('klmnopqrst')")

	// SQLite's answers at its default limit.
	testing.expect_value(t, scalar(t, store, "SELECT length(zeroblob(2000000))").i, i64(2_000_000))
	testing.expect_value(t, scalar(t, store, "SELECT length(zeroblob(-5))").i, i64(0))
	testing.expect_value(t, scalar(t, store, "SELECT typeof(zeroblob(-5))").s, "blob")
	testing.expect_value(t, scalar(t, store, "SELECT length(randomblob(0))").i, i64(1))
	testing.expect_value(t, scalar(t, store, "SELECT length(randomblob(-1))").i, i64(1))

	previous := db.sql_set_max_length(100)
	defer db.sql_set_max_length(previous == db.PRINTF_LIMIT ? 0 : previous)
	too_big := []string {
		"SELECT printf('%.60c', 'x') || printf('%.60c', 'y')",
		"WITH RECURSIVE d(s, n) AS (SELECT 'ab', 0 UNION ALL SELECT s || s, n + 1 FROM d WHERE n < 40) SELECT max(length(s)) FROM d",
		"SELECT replace('aaaaaaaaaa', 'a', 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb')",
		"SELECT concat(printf('%.60c', 'x'), printf('%.60c', 'y'))",
		"SELECT concat_ws(',', printf('%.60c', 'x'), printf('%.60c', 'y'))",
		"SELECT group_concat(v, printf('%.95c', '-')) FROM w",
		"SELECT printf('%200s', 'x')",
		"SELECT zeroblob(101)",
		"SELECT randomblob(101)",
	}
	for statement in too_big {
		result, run_err := db.sql_execute(store, statement)
		testing.expectf(t, run_err.kind == .Invalid_Argument && run_err.message == "string or blob too big", "%s: %v %s", statement, run_err.kind, run_err.message)
		db.error_free(&run_err)
		db.sql_result_destroy(&result)
	}
	// What fits still runs.
	testing.expect_value(t, scalar(t, store, "SELECT length(printf('%.50c', 'x') || printf('%.50c', 'y'))").i, i64(100))
}
