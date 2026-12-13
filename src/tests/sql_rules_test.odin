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

// Names that need quotes survive the statements the engine writes for them:
// an export, PRAGMA table_info of a view, and the tables behind fts5 and
// rtree (AUDIT-16 SQL-7, SQL-21, SQL-22).
@(test)
test_names_that_need_quotes :: proc(t: ^testing.T) {
	store, host := fresh_host(t, "quoted_names")
	if store == nil do return
	defer destroy_host(store, host, "quoted_names")
	run_done(t, store, `CREATE TABLE "my t" (a INTEGER)`)
	run_done(t, store, `INSERT INTO "my t" VALUES (1)`)
	run_done(t, store, `CREATE TABLE "order" (b TEXT)`)
	run_done(t, store, `INSERT INTO "order" VALUES ('x')`)
	dump := db.export_sql(host, context.temp_allocator)
	testing.expectf(t, strings_contains(dump, `INSERT INTO "my t" VALUES (1);`), "%s", dump)
	testing.expectf(t, strings_contains(dump, `INSERT INTO "order" VALUES ('x');`), "%s", dump)

	run_done(t, store, `CREATE VIEW "my view" AS SELECT a FROM "my t"`)
	// A view's columns are SQLite's answer, under its rules.
	store.sqlite_rules = true
	info := run(t, store, `PRAGMA table_info("my view")`)
	testing.expect_value(t, len(info.rows), 1)
	db.sql_result_destroy(&info)
	store.sqlite_rules = false

	run_done(t, store, `CREATE VIRTUAL TABLE "my docs" USING fts5(body)`)
	run_done(t, store, `INSERT INTO "my docs" (body) VALUES ('hello world')`)
	testing.expect_value(t, scalar(t, store, `SELECT count(*) FROM "my docs" WHERE "my docs" MATCH 'hello'`).i, i64(1))
	run_done(t, store, `CREATE VIRTUAL TABLE "my boxes" USING rtree(id, x0, x1, y0, y1)`)
	run_done(t, store, `INSERT INTO "my boxes" VALUES (1, 0, 1, 0, 1)`)
	testing.expect_value(t, scalar(t, store, `SELECT count(*) FROM "my boxes"`).i, i64(1))
}

// The arithmetic of AUDIT-16's DE-63 that was left: avg and total go on in
// floating point past an i64 (SQL-17), a date outside 0000-9999 is NULL
// (SQL-16), the math functions answer NULL where SQLite does (SQL-18), and a
// sequence past i64 max is "database or disk is full", not ids handed out
// again, and a rowid past it is one picked at random, as in SQLite (SQL-20).
@(test)
test_arithmetic_at_its_edges :: proc(t: ^testing.T) {
	store := fresh_db(t, "arith_edges")
	if store == nil do return
	defer cleanup_db(store, "arith_edges")
	run_done(t, store, "CREATE TABLE big (x INTEGER)")
	run_done(t, store, "INSERT INTO big VALUES (9223372036854775807), (9223372036854775807)")
	testing.expect_value(t, scalar(t, store, "SELECT avg(x) FROM big").f, f64(9223372036854775807))
	testing.expect_value(t, scalar(t, store, "SELECT total(x) FROM big").f, 2 * f64(9223372036854775807))
	overflow := run_error(t, store, "SELECT sum(x) FROM big")
	testing.expect_value(t, overflow.message, "integer overflow")

	testing.expect(t, scalar(t, store, "SELECT datetime(1e20, 'unixepoch')").kind == .Null)
	testing.expect(t, scalar(t, store, "SELECT julianday(-1)").kind == .Null)
	testing.expect(t, scalar(t, store, "SELECT date('2000-01-01', '+8000 years')").kind == .Null)
	testing.expect_value(t, scalar(t, store, "SELECT date('9999-12-31')").s, "9999-12-31")

	run_done(t, store, "CREATE TABLE seq (id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)")
	run_done(t, store, "INSERT INTO seq VALUES (9223372036854775807, 'top')")
	full := run_error(t, store, "INSERT INTO seq (v) VALUES ('next')")
	testing.expect_value(t, full.kind, db.Error_Kind.Full)
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM seq").i, i64(1))
	run_done(t, store, "CREATE TABLE ids (id INTEGER PRIMARY KEY, v TEXT)")
	run_done(t, store, "INSERT INTO ids VALUES (9223372036854775807, 'top')")
	// Without AUTOINCREMENT, SQLite picks an unused positive rowid at random,
	// also past a row the same statement staged.
	run_done(t, store, "INSERT INTO ids (v) VALUES ('next')")
	run_done(t, store, "INSERT INTO ids (v) VALUES ('staged'), ('staged')")
	testing.expect_value(t, scalar(t, store, "SELECT count(DISTINCT id) FROM ids").i, i64(4))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM ids WHERE id BETWEEN 1 AND 9223372036854775806").i, i64(3))

	// Under SQLite's rules a math function with no answer is NULL; under the
	// native (PostgreSQL) ones it is refused.
	store.sqlite_rules = true
	testing.expect(t, scalar(t, store, "SELECT sqrt(-1)").kind == .Null)
	testing.expect(t, scalar(t, store, "SELECT mod(5, 0)").kind == .Null)
	testing.expect_value(t, scalar(t, store, "SELECT mod(5.5, 2)").f, 1.5)
	testing.expect(t, scalar(t, store, "SELECT power(-8, 0.5)").kind == .Null)
	testing.expect(t, scalar(t, store, "SELECT acos(2)").kind == .Null)
	store.sqlite_rules = false
	refused := run_error(t, store, "SELECT acos(2)")
	testing.expect_value(t, refused.kind, db.Error_Kind.Invalid_Argument)
}

// OR REPLACE replaces the row a unique index created earlier in the same
// transaction says collides: that index is not in the table until the commit,
// and the collision was refused instead (found by mirror_fuzz).
@(test)
test_or_replace_sees_a_unique_index_staged_in_the_transaction :: proc(t: ^testing.T) {
	store := fresh_db(t, "staged_unique_replace")
	if store == nil do return
	defer cleanup_db(store, "staged_unique_replace")
	run_done(t, store, "CREATE TABLE t (s TEXT PRIMARY KEY, a INTEGER)")
	run_done(t, store, "INSERT INTO t VALUES ('x', 1)")
	tx := db.tx_begin_write(store)
	in_tx :: proc(t: ^testing.T, tx: ^db.Tx, sql: string, loc := #caller_location) {
		result, err := db.sql_execute_in_tx(tx, sql)
		testing.expectf(t, err.kind == .None, "%s: %v %s", sql, err.kind, err.message, loc = loc)
		db.error_free(&err)
		db.sql_result_destroy(&result)
	}
	in_tx(t, tx, "CREATE UNIQUE INDEX t_a ON t (a)")
	in_tx(t, tx, "INSERT OR REPLACE INTO t VALUES ('y', 1)")
	in_tx(t, tx, "INSERT OR REPLACE INTO t VALUES ('z', 2), ('w', 2)")
	commit_err := db.tx_commit(tx)
	testing.expectf(t, commit_err.kind == .None, "commit: %s", commit_err.message)
	db.error_free(&commit_err)
	testing.expect_value(t, scalar(t, store, "SELECT group_concat(s, ',') FROM (SELECT s FROM t ORDER BY s)").s, "w,y")
}
