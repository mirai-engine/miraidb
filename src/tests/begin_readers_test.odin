package tests

import "core:strings"
import "core:testing"

import db "../engine"

@(private = "file")
count_rows :: proc(t: ^testing.T, conn: ^db.Embed_Conn) -> i64 {
	stmt := db.embed_prepare(conn, "SELECT count(*) FROM t")
	if !testing.expect(t, stmt != nil) do return -1
	defer db.embed_finalize(stmt)
	_, err := db.embed_step(stmt)
	if !testing.expectf(t, db.error_ok(err), "count: %s", err.message) {
		db.error_free(&err)
		return -1
	}
	return db.embed_column_int(stmt, 0)
}

@(private = "file")
exec_ok :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) {
	err := db.embed_exec(conn, sql)
	testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message)
	db.error_free(&err)
}

// An open BEGIN holds the store's writer, not its lock: another connection on
// the same store, here on the same thread, reads the committed rows at once,
// and its write gives up with "database is locked" at its busy timeout instead
// of waiting for a transaction this thread could never commit. Both used to
// wait forever (AUDIT-14 C-3).
@(test)
test_open_begin_does_not_block_readers :: proc(t: ^testing.T) {
	first, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(first)
	second := db.embed_wrap(first.store)
	defer db.embed_close(second)
	exec_ok(t, first, "CREATE TABLE t (id INTEGER PRIMARY KEY)")
	exec_ok(t, first, "INSERT INTO t VALUES (1)")
	exec_ok(t, first, "BEGIN")
	exec_ok(t, first, "INSERT INTO t VALUES (2)")

	testing.expect_value(t, count_rows(t, second), i64(1))
	refused := db.embed_exec(second, "INSERT INTO t VALUES (3)")
	testing.expectf(t, strings.contains(refused.message, "database is locked"), "a second writer: %q", refused.message)
	db.error_free(&refused)
	begun := db.embed_exec(second, "BEGIN")
	testing.expectf(t, strings.contains(begun.message, "database is locked"), "a second BEGIN: %q", begun.message)
	db.error_free(&begun)

	exec_ok(t, first, "COMMIT")
	testing.expect_value(t, count_rows(t, second), i64(2))
	exec_ok(t, second, "INSERT INTO t VALUES (3)")
	testing.expect_value(t, count_rows(t, first), i64(3))
}

// PRAGMA page_size=N and PRAGMA page_count take the store's lock to read. A
// write transaction held that lock exclusively, so either one inside a BEGIN
// waited for itself forever; it holds the writer now, and both answer.
@(test)
test_pragmas_inside_a_transaction_answer :: proc(t: ^testing.T) {
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	exec_ok(t, conn, "CREATE TABLE t (id INTEGER PRIMARY KEY)")
	exec_ok(t, conn, "BEGIN")
	exec_ok(t, conn, "INSERT INTO t VALUES (1)")
	exec_ok(t, conn, "PRAGMA page_size = 8192")
	exec_ok(t, conn, "PRAGMA page_count")
	exec_ok(t, conn, "COMMIT")
	testing.expect_value(t, count_rows(t, conn), i64(1))
}
