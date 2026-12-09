package tests

import "core:testing"

import db "../engine"

// A correlated subquery that reads one table through an index by a value of
// the outer row is planned once per statement and runs as a lookup (DE-09):
// its answers are the ones sql_exec_select gives, rows in row id order, the
// whole WHERE checked, and the shapes it does not take (a table the
// transaction wrote, a table with a policy) still answer through the
// general path.
@(test)
test_a_correlated_lookup_answers_as_the_general_path :: proc(t: ^testing.T) {
	conn, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	exec :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) {
		run_err := db.embed_exec(conn, sql)
		testing.expectf(t, db.error_ok(run_err), "%s: %s", sql, run_err.message)
		db.error_free(&run_err)
	}
	text :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) -> string {
		stmt := db.embed_prepare(conn, sql)
		if !testing.expectf(t, stmt != nil, "prepare %s: %s", sql, db.embed_error(conn)) do return "error"
		defer db.embed_finalize(stmt)
		has_row, step_err := db.embed_step(stmt)
		if !testing.expectf(t, db.error_ok(step_err), "%s: %s", sql, step_err.message) {
			db.error_free(&step_err)
			return "error"
		}
		if !has_row do return ""
		if db.embed_column_type(stmt, 0) == .Null do return "null"
		return db.embed_column_text(stmt, 0)
	}
	exec(t, conn, "CREATE TABLE o (id INTEGER PRIMARY KEY, k INT, name TEXT)")
	exec(t, conn, "CREATE TABLE p (id INTEGER PRIMARY KEY, v INT, tag TEXT)")
	exec(t, conn, "CREATE TABLE m (id INTEGER PRIMARY KEY, k INT, w INT)")
	exec(t, conn, "CREATE INDEX m_k ON m (k)")
	exec(t, conn, "CREATE TABLE c (id INTEGER PRIMARY KEY, word TEXT COLLATE NOCASE)")
	exec(t, conn, "CREATE INDEX c_word ON c (word)")
	exec(t, conn, "INSERT INTO o VALUES (1, 10, 'a'), (2, 20, 'B'), (3, 99, 'c')")
	exec(t, conn, "INSERT INTO p VALUES (10, 100, 'x'), (20, 200, 'y')")
	// m holds two rows for k = 10. They go in key order: the engine orders
	// candidates by its internal row id, which is insertion order, where SQLite
	// orders them by rowid, the INTEGER PRIMARY KEY (DE-24).
	exec(t, conn, "INSERT INTO m VALUES (3, 10, 30), (5, 20, 50), (7, 10, 70)")
	exec(t, conn, "INSERT INTO c VALUES (1, 'A'), (2, 'b')")

	// By the INTEGER PRIMARY KEY; a missing row is NULL.
	testing.expect_value(t, text(t, conn, "SELECT group_concat(coalesce((SELECT v FROM p WHERE p.id = o.k), 'none'), ',') FROM o"), "100,200,none")
	// The WHERE is checked whole: the extra conjunct drops a row.
	testing.expect_value(t, text(t, conn, "SELECT group_concat(coalesce((SELECT v FROM p WHERE p.id = o.k AND p.tag = 'y'), 'none'), ',') FROM o"), "none,200,none")
	// A non-unique index: a scalar takes the row with the lowest id.
	testing.expect_value(t, text(t, conn, "SELECT group_concat((SELECT w FROM m WHERE m.k = o.k), ',') FROM o WHERE o.id < 3"), "30,50")
	testing.expect_value(t, text(t, conn, "SELECT group_concat(o.id, ',') FROM o WHERE EXISTS (SELECT 1 FROM m WHERE m.k = o.k)"), "1,2")
	testing.expect_value(t, text(t, conn, "SELECT group_concat(o.id, ',') FROM o WHERE 30 IN (SELECT w FROM m WHERE m.k = o.k)"), "1")
	// A row value IN counts the subquery's columns.
	testing.expect_value(t, text(t, conn, "SELECT group_concat(o.id, ',') FROM o WHERE (o.k, 50) IN (SELECT k, w FROM m WHERE m.k = o.k)"), "2")
	// The index folds the column's collation, so the probe does too.
	testing.expect_value(t, text(t, conn, "SELECT group_concat(coalesce((SELECT id FROM c WHERE c.word = o.name), 0), ',') FROM o"), "1,2,0")

	// A table the transaction wrote: its index lacks the staged row.
	exec(t, conn, "BEGIN")
	exec(t, conn, "INSERT INTO p VALUES (99, 990, 'z')")
	testing.expect_value(t, text(t, conn, "SELECT group_concat(coalesce((SELECT v FROM p WHERE p.id = o.k), 'none'), ',') FROM o"), "100,200,990")
	exec(t, conn, "ROLLBACK")
	// A table with a row policy. Its predicate is parsed inside a function
	// call (coalesce), where the context's allocator is the transaction's
	// arena: the store kept that parse, the arena was reused, and the next
	// statement read the policy as "not a predicate" and leaked it (DE-25).
	exec(t, conn, "CREATE POLICY only_x ON p USING (tag = 'x')")
	for _ in 0 ..< 3 {
		testing.expect_value(t, text(t, conn, "SELECT group_concat(coalesce((SELECT v FROM p WHERE p.id = o.k), 'none'), ',') FROM o"), "100,none,none")
	}
}
