package tests

import "core:strings"
import "core:testing"

import db "../engine"

// RENAME TABLE inside a transaction (AUDIT-16 DE-71): the statements after it
// see the table under its new name only (B), a table the transaction created
// can be renamed (C, SQLite's migration: create, copy, drop, rename), and an
// index change staged before the rename follows the table (A, which failed the
// commit halfway).

@(private = "file")
rt_run :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) {
	err := db.embed_exec(conn, sql)
	testing.expectf(t, err.kind == .None, "%s: %v %s", sql, err.kind, err.message, loc = loc)
	db.error_free(&err)
}

@(private = "file")
rt_error :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) -> db.Error_Kind {
	err := db.embed_exec(conn, sql)
	defer db.error_free(&err)
	return err.kind
}

// rt_int is the first column of the first row, as an integer.
@(private = "file")
rt_int :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) -> i64 {
	stmt := db.embed_prepare(conn, sql)
	if !testing.expectf(t, stmt != nil, "%s: %s", sql, db.embed_error(conn), loc = loc) do return -1
	defer db.embed_finalize(stmt)
	_, err := db.embed_step(stmt)
	if !testing.expectf(t, err.kind == .None, "%s: %s", sql, err.message, loc = loc) {
		db.error_free(&err)
		return -1
	}
	return db.embed_column_int(stmt, 0)
}

// rt_text is the first column of the first row, as text.
@(private = "file")
rt_text :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) -> string {
	stmt := db.embed_prepare(conn, sql)
	if !testing.expectf(t, stmt != nil, "%s: %s", sql, db.embed_error(conn), loc = loc) do return ""
	defer db.embed_finalize(stmt)
	_, err := db.embed_step(stmt)
	if !testing.expectf(t, err.kind == .None, "%s: %s", sql, err.message, loc = loc) {
		db.error_free(&err)
		return ""
	}
	return strings.clone(db.embed_column_text(stmt, 0), context.temp_allocator)
}

@(test)
test_a_rename_in_a_transaction_is_seen_by_what_follows :: proc(t: ^testing.T) {
	store := fresh_db(t, "rename_tx")
	if store == nil do return
	conn := db.embed_wrap(store)
	rt_run(t, conn, "CREATE TABLE r5 (id INTEGER PRIMARY KEY, v TEXT)")
	rt_run(t, conn, "INSERT INTO r5 VALUES (1, 'a'), (2, 'b')")
	rt_run(t, conn, "CREATE INDEX r5_v ON r5 (v)")

	// B: the new name works in the same transaction, the old one is gone.
	rt_run(t, conn, "BEGIN")
	rt_run(t, conn, "ALTER TABLE r5 RENAME TO r19")
	rt_run(t, conn, "UPDATE r19 SET v = 'c' WHERE id = 2")
	rt_run(t, conn, "INSERT INTO r19 VALUES (3, 'd')")
	testing.expect_value(t, rt_error(t, conn, "SELECT * FROM r5"), db.Error_Kind.Table_Not_Found)
	rt_run(t, conn, "ALTER TABLE r19 ADD COLUMN w INTEGER DEFAULT 7")
	testing.expect_value(t, rt_int(t, conn, "SELECT count(*) FROM r19"), i64(3))
	rt_run(t, conn, "COMMIT")
	testing.expect_value(t, rt_text(t, conn, "SELECT v FROM r19 WHERE id = 2"), "c")
	testing.expect_value(t, rt_int(t, conn, "SELECT sum(w) FROM r19"), i64(21))
	testing.expect_value(t, rt_error(t, conn, "SELECT * FROM r5"), db.Error_Kind.Table_Not_Found)

	// A: index changes staged before the rename follow the table.
	rt_run(t, conn, "BEGIN")
	rt_run(t, conn, "DROP INDEX r5_v")
	rt_run(t, conn, "CREATE INDEX r19_w ON r19 (w)")
	rt_run(t, conn, "ALTER TABLE r19 RENAME TO r20")
	rt_run(t, conn, "COMMIT")
	testing.expect_value(t, rt_int(t, conn, "SELECT count(*) FROM r20 WHERE w = 7"), i64(3))

	// C: SQLite's migration, all in one transaction.
	rt_run(t, conn, "BEGIN")
	rt_run(t, conn, "CREATE TABLE r20_new (id INTEGER PRIMARY KEY, v TEXT NOT NULL)")
	rt_run(t, conn, "INSERT INTO r20_new SELECT id, v FROM r20")
	rt_run(t, conn, "DROP TABLE r20")
	rt_run(t, conn, "ALTER TABLE r20_new RENAME TO r20")
	rt_run(t, conn, "INSERT INTO r20 VALUES (4, 'e')")
	rt_run(t, conn, "COMMIT")
	testing.expect_value(t, rt_int(t, conn, "SELECT count(*) FROM r20"), i64(4))
	testing.expect_value(t, rt_error(t, conn, "SELECT w FROM r20"), db.Error_Kind.Column_Not_Found)
	testing.expect_value(t, rt_error(t, conn, "SELECT * FROM r20_new"), db.Error_Kind.Table_Not_Found)

	// A rename rolled back leaves the table as it was.
	rt_run(t, conn, "BEGIN")
	rt_run(t, conn, "ALTER TABLE r20 RENAME TO gone")
	rt_run(t, conn, "ROLLBACK")
	testing.expect_value(t, rt_int(t, conn, "SELECT count(*) FROM r20"), i64(4))

	// A name another table holds until the commit is not free; renaming a
	// table back to its own name is.
	rt_run(t, conn, "CREATE TABLE p (x)")
	rt_run(t, conn, "CREATE TABLE q (x)")
	rt_run(t, conn, "BEGIN")
	rt_run(t, conn, "ALTER TABLE p RENAME TO p2")
	testing.expect_value(t, rt_error(t, conn, "ALTER TABLE q RENAME TO p"), db.Error_Kind.Sql_Unsupported)
	rt_run(t, conn, "ALTER TABLE p2 RENAME TO p3")
	rt_run(t, conn, "ALTER TABLE p3 RENAME TO p")
	rt_run(t, conn, "COMMIT")
	testing.expect_value(t, rt_int(t, conn, "SELECT count(*) FROM p"), i64(0))
	// A renamed table dropped in the same transaction goes under its old name.
	rt_run(t, conn, "BEGIN")
	rt_run(t, conn, "ALTER TABLE q RENAME TO q2")
	rt_run(t, conn, "DROP TABLE q2")
	rt_run(t, conn, "COMMIT")
	testing.expect_value(t, rt_error(t, conn, "SELECT * FROM q"), db.Error_Kind.Table_Not_Found)
	testing.expect_value(t, rt_error(t, conn, "SELECT * FROM q2"), db.Error_Kind.Table_Not_Found)
	// A key the renamed table holds still collides: under its new name the
	// committed rows were not looked for, and OR IGNORE added a second row.
	rt_run(t, conn, "CREATE TABLE k (s TEXT PRIMARY KEY, v INTEGER)")
	rt_run(t, conn, "INSERT INTO k VALUES ('one', 1)")
	rt_run(t, conn, "BEGIN")
	rt_run(t, conn, "ALTER TABLE k RENAME TO k2")
	rt_run(t, conn, "INSERT OR IGNORE INTO k2 VALUES ('one', 2)")
	rt_run(t, conn, "INSERT OR REPLACE INTO k2 VALUES ('one', 3)")
	testing.expect_value(t, rt_error(t, conn, "INSERT INTO k2 VALUES ('one', 4)"), db.Error_Kind.Duplicate_Primary_Key)
	rt_run(t, conn, "COMMIT")
	testing.expect_value(t, rt_int(t, conn, "SELECT count(*) FROM k2"), i64(1))
	testing.expect_value(t, rt_int(t, conn, "SELECT v FROM k2"), i64(3))
	db.embed_close(conn)

	// The log replays the same: reopened, the tables are as committed.
	db.store_close(store)
	reopened, open_err := db.store_open("_test_rename_tx", {persistent = true, durable = false})
	if !testing.expectf(t, open_err.kind == .None, "reopen: %s", open_err.message) {
		db.error_free(&open_err)
		db.remove_tree("_test_rename_tx")
		return
	}
	defer db.remove_tree("_test_rename_tx")
	defer db.store_close(reopened)
	testing.expect_value(t, scalar(t, reopened, "SELECT count(*) FROM r20").i, i64(4))
	testing.expect_value(t, scalar(t, reopened, "SELECT count(*) FROM p").i, i64(0))
}
