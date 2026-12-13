package tests

import "core:fmt"
import "core:testing"

import db "../engine"

// A trigger does not fire while it runs, and a chain of different triggers may
// be long: SQLite's rule with recursive_triggers off, its depth limit 1000.
// A trigger that wrote its own table fired itself until a limit of 8 refused
// the whole statement, and so did a chain of nine triggers (AUDIT-16 SQL-3).
@(test)
test_triggers_follow_sqlite_s_recursion_rule :: proc(t: ^testing.T) {
	store := fresh_db(t, "trigger_rule")
	if store == nil do return
	defer cleanup_db(store, "trigger_rule")

	run_done(t, store, "CREATE TABLE self (a INTEGER)")
	run_done(t, store, "CREATE TRIGGER self_more AFTER INSERT ON self WHEN NEW.a < 50 BEGIN INSERT INTO self VALUES (NEW.a + 1); END")
	run_done(t, store, "INSERT INTO self VALUES (1)")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM self").i, i64(2))

	CHAIN :: 20
	for i in 0 ..= CHAIN do run_done(t, store, fmt.tprintf("CREATE TABLE c%d (a INTEGER)", i))
	for i in 0 ..< CHAIN {
		run_done(t, store, fmt.tprintf("CREATE TRIGGER c%d_next AFTER INSERT ON c%d BEGIN INSERT INTO c%d VALUES (NEW.a + 1); END", i, i, i + 1))
	}
	run_done(t, store, "INSERT INTO c0 VALUES (0)")
	testing.expect_value(t, scalar(t, store, fmt.tprintf("SELECT a FROM c%d", CHAIN)).i, i64(CHAIN))

	// A chain longer than the thread's stack can hold is refused before it
	// overflows: 23 levels ended the process of a debug build.
	DEEP :: 400
	for i in 0 ..= DEEP do run_done(t, store, fmt.tprintf("CREATE TABLE d%d (a INTEGER)", i))
	for i in 0 ..< DEEP {
		run_done(t, store, fmt.tprintf("CREATE TRIGGER d%d_next AFTER INSERT ON d%d BEGIN INSERT INTO d%d VALUES (NEW.a + 1); END", i, i, i + 1))
	}
	refused := run_error(t, store, "INSERT INTO d0 VALUES (0)")
	testing.expect_value(t, refused.message, "too many levels of trigger recursion")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM d0").i, i64(0))
}

// Views that read views nest as deep as the thread allows, up to 100: the
// limit was 8 (AUDIT-16). Past what the stack holds, or past 100, the read is
// refused with an error, not ended by an overflow.
@(test)
test_views_nest_deeper :: proc(t: ^testing.T) {
	store := fresh_db(t, "view_depth")
	if store == nil do return
	defer cleanup_db(store, "view_depth")
	run_done(t, store, "CREATE TABLE base (a INTEGER)")
	run_done(t, store, "INSERT INTO base VALUES (1)")
	run_done(t, store, "CREATE VIEW v0 AS SELECT a FROM base")
	for i in 1 ..= 150 do run_done(t, store, fmt.tprintf("CREATE VIEW v%d AS SELECT a + 1 AS a FROM v%d", i, i - 1))
	testing.expect_value(t, scalar(t, store, "SELECT a FROM v12").i, i64(13))
	deep := run_error(t, store, "SELECT a FROM v150")
	testing.expect_value(t, deep.kind, db.Error_Kind.Sql_Unsupported)
}

// iif takes SQLite's 3.48 form: pairs of condition and value, then an
// optional else, NULL without one (AUDIT-16 SQL-5).
@(test)
test_iif_takes_pairs :: proc(t: ^testing.T) {
	store := fresh_db(t, "iif_pairs")
	if store == nil do return
	defer cleanup_db(store, "iif_pairs")
	testing.expect(t, scalar(t, store, "SELECT iif(0, 'x')").kind == .Null)
	testing.expect_value(t, scalar(t, store, "SELECT iif(0, 'a', 1, 'b', 'c')").s, "b")
	testing.expect_value(t, scalar(t, store, "SELECT iif(0, 'a', 0, 'b', 'c')").s, "c")
	testing.expect_value(t, scalar(t, store, "SELECT if('0', 'a', 'b')").s, "b")
}
