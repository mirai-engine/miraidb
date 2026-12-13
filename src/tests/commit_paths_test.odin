package tests

// The commit paths (R2.1, DE-57): every way a transaction commits takes the
// same steps in the same order, so what one refuses another does not let
// through half done.

import "core:testing"

import db "../engine"

@(private = "file")
paths_count :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) -> i64 {
	stmt := db.embed_prepare(conn, sql)
	if !testing.expectf(t, stmt != nil, "prepare %s: %s", sql, db.embed_error(conn), loc = loc) do return -1
	defer db.embed_finalize(stmt)
	has_row, err := db.embed_step(stmt)
	defer db.error_free(&err)
	if !testing.expectf(t, db.error_ok(err) && has_row, "step %s: %s", sql, err.message, loc = loc) do return -1
	return db.embed_column_int(stmt, 0)
}

@(private = "file")
paths_ok :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) {
	err := db.embed_exec(conn, sql)
	defer db.error_free(&err)
	testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message, loc = loc)
}

// A commit hook that refuses the commit refuses all of it: the attached
// databases committed their part before the hook was asked, and kept it
// (DE-57, DUR-6).
@(test)
test_a_refused_commit_leaves_the_attached_databases_alone :: proc(t: ^testing.T) {
	conn, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	paths_ok(t, conn, "ATTACH ':memory:' AS aux")
	paths_ok(t, conn, "CREATE TABLE aux.t (v INT)")
	paths_ok(t, conn, "CREATE TABLE m (v INT)")
	conn.session.hooks.commit = proc(ctx: rawptr) -> bool {return true}
	defer conn.session.hooks.commit = nil
	paths_ok(t, conn, "BEGIN")
	paths_ok(t, conn, "INSERT INTO aux.t VALUES (1)")
	paths_ok(t, conn, "INSERT INTO m VALUES (1)")
	refused := db.embed_exec(conn, "COMMIT")
	testing.expect(t, !db.error_ok(refused), "the hook refused the commit")
	db.error_free(&refused)
	// A transaction that wrote only the attached database asks the hook too.
	paths_ok(t, conn, "BEGIN")
	paths_ok(t, conn, "INSERT INTO aux.t VALUES (2)")
	refused = db.embed_exec(conn, "COMMIT")
	testing.expect(t, !db.error_ok(refused), "the hook refused the attached-only commit")
	db.error_free(&refused)
	conn.session.hooks.commit = nil
	if db.embed_in_transaction(conn) do paths_ok(t, conn, "ROLLBACK")
	testing.expect_value(t, paths_count(t, conn, "SELECT count(*) FROM aux.t"), i64(0))
	testing.expect_value(t, paths_count(t, conn, "SELECT count(*) FROM m"), i64(0))
}

// A transaction that wrote an attached database cannot be prepared for a
// group: the group commits the main store's part only, and the attached part
// was dropped without a word (DE-57, DUR-6).
@(test)
test_a_transaction_with_an_attached_write_is_not_prepared :: proc(t: ^testing.T) {
	conn, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	paths_ok(t, conn, "ATTACH ':memory:' AS aux")
	paths_ok(t, conn, "CREATE TABLE aux.t (v INT)")
	paths_ok(t, conn, "BEGIN")
	paths_ok(t, conn, "INSERT INTO aux.t VALUES (1)")
	tx := db.embed_current_tx(conn)
	if !testing.expect(t, tx != nil, "an open transaction") do return
	prepared, prepare_err := db.tx_prepare(tx)
	// Preparing closes the transaction, whatever it answers.
	conn.tx = nil
	defer db.prepared_destroy(prepared)
	testing.expect(t, prepared == nil, "nothing to commit in a group")
	testing.expect_value(t, prepare_err.kind, db.Error_Kind.Sql_Unsupported)
	db.error_free(&prepare_err)
}
