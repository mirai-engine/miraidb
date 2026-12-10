package tests

import "core:testing"

import db "../engine"

// A transaction remembers which triggers a table has for an event (DE-08),
// for the catalog it read them at: a trigger created or dropped in the same
// transaction, after the answer was kept, fires or stops firing at once.
@(test)
test_a_transaction_sees_the_triggers_it_creates_and_drops :: proc(t: ^testing.T) {
	conn, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	exec :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) {
		run_err := db.embed_exec(conn, sql)
		testing.expectf(t, db.error_ok(run_err), "%s: %s", sql, run_err.message)
		db.error_free(&run_err)
	}
	heard :: proc(t: ^testing.T, conn: ^db.Embed_Conn) -> i64 {
		stmt := db.embed_prepare(conn, "SELECT count(*) FROM heard")
		if !testing.expect(t, stmt != nil) do return -1
		defer db.embed_finalize(stmt)
		has_row, step_err := db.embed_step(stmt)
		db.error_free(&step_err)
		if !has_row do return -1
		return db.embed_column_int(stmt, 0)
	}
	exec(t, conn, "CREATE TABLE t (a INT)")
	exec(t, conn, "CREATE TABLE heard (a INT)")
	exec(t, conn, "CREATE TRIGGER other AFTER INSERT ON heard BEGIN SELECT 1; END")
	exec(t, conn, "BEGIN")
	// No trigger on t yet: the transaction keeps that answer.
	exec(t, conn, "INSERT INTO t VALUES (1)")
	exec(t, conn, "CREATE TRIGGER hear AFTER INSERT ON t WHEN NEW.a > 0 BEGIN INSERT INTO heard VALUES (NEW.a); END")
	exec(t, conn, "INSERT INTO t VALUES (2), (3)")
	testing.expect_value(t, heard(t, conn), 2)
	exec(t, conn, "COMMIT")
	exec(t, conn, "BEGIN")
	exec(t, conn, "INSERT INTO t VALUES (4)")
	testing.expect_value(t, heard(t, conn), 3)
	exec(t, conn, "DROP TRIGGER hear")
	exec(t, conn, "INSERT INTO t VALUES (5)")
	testing.expect_value(t, heard(t, conn), 3)
	exec(t, conn, "ROLLBACK")
	// The rollback took the drop back, and the row 4 heard with it: the
	// trigger fires again.
	testing.expect_value(t, heard(t, conn), 2)
	exec(t, conn, "INSERT INTO t VALUES (6)")
	testing.expect_value(t, heard(t, conn), 3)
}

// A transaction remembers which tables refer to a parent (phase 2), for the
// catalog it read them at: a child table created after the answer was kept is
// seen at once, and its foreign key holds.
@(test)
test_a_transaction_sees_the_foreign_keys_it_creates :: proc(t: ^testing.T) {
	conn, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	exec :: proc(conn: ^db.Embed_Conn, sql: string) -> db.Error_Kind {
		run_err := db.embed_exec(conn, sql)
		kind := run_err.kind
		db.error_free(&run_err)
		return kind
	}
	testing.expect_value(t, exec(conn, "CREATE TABLE p (id INT PRIMARY KEY, v INT)"), db.Error_Kind.None)
	testing.expect_value(t, exec(conn, "INSERT INTO p VALUES (1, 0), (2, 0)"), db.Error_Kind.None)
	testing.expect_value(t, exec(conn, "BEGIN"), db.Error_Kind.None)
	// No table refers to p yet: the transaction keeps that answer.
	testing.expect_value(t, exec(conn, "UPDATE p SET v = 1 WHERE id = 1"), db.Error_Kind.None)
	testing.expect_value(t, exec(conn, "CREATE TABLE c (id INT PRIMARY KEY, p INT REFERENCES p (id))"), db.Error_Kind.None)
	testing.expect_value(t, exec(conn, "INSERT INTO c VALUES (10, 1)"), db.Error_Kind.None)
	testing.expect(t, exec(conn, "UPDATE p SET id = 5 WHERE id = 1") != .None)
	testing.expect_value(t, exec(conn, "COMMIT"), db.Error_Kind.None)
	// A later transaction reads the catalog again, the child included.
	testing.expect(t, exec(conn, "UPDATE p SET id = 6 WHERE id = 1") != .None)
	testing.expect_value(t, exec(conn, "UPDATE p SET id = 7 WHERE id = 2"), db.Error_Kind.None)
}
