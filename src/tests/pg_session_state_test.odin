package tests

import "core:strings"
import "core:testing"

import db "../engine"

// What PostgreSQL keeps outside a transaction, or gives back at its end or
// the session's (DE-108): a nextval a rollback does not take back, SET LOCAL
// to the end of the transaction, advisory locks that go with their session
// or transaction, DEALLOCATE, comments that follow their object, and NULL
// last in a window's and an aggregate's ORDER BY.

@(private = "file")
conn_exec :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) {
	err := db.embed_exec(conn, sql)
	testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message, loc = loc)
	db.error_free(&err)
}

@(private = "file")
conn_variable :: proc(conn: ^db.Embed_Conn, name: string) -> (string, bool) {
	value, found := db.session_get_variable(&conn.session, name)
	if !found do return "", false
	defer db.value_deep_free(value, context.allocator)
	return strings.clone(value.s, context.temp_allocator), true
}

@(test)
test_nextval_is_not_rolled_back :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	conn := db.embed_wrap(store)
	defer db.embed_close(conn)
	conn_exec(t, conn, "CREATE SEQUENCE s")
	conn_exec(t, conn, "BEGIN")
	conn_exec(t, conn, "SELECT nextval('s')")
	conn_exec(t, conn, "SELECT nextval('s')")
	conn_exec(t, conn, "ROLLBACK")
	testing.expect_value(t, scalar(t, store, "SELECT nextval('s')").i, i64(3))
	// setval is not taken back either.
	conn_exec(t, conn, "BEGIN")
	conn_exec(t, conn, "SELECT setval('s', 40)")
	conn_exec(t, conn, "ROLLBACK")
	testing.expect_value(t, scalar(t, store, "SELECT nextval('s')").i, i64(41))
	// A RESTART is the sequence's again.
	run_done(t, store, "ALTER SEQUENCE s RESTART WITH 7")
	testing.expect_value(t, scalar(t, store, "SELECT nextval('s')").i, i64(7))
	// A sequence a rolled-back transaction made, and gave values from, is not
	// the one made again under its name.
	conn_exec(t, conn, "BEGIN")
	conn_exec(t, conn, "CREATE SEQUENCE r")
	conn_exec(t, conn, "SELECT nextval('r')")
	conn_exec(t, conn, "ROLLBACK")
	run_done(t, store, "CREATE SEQUENCE r")
	testing.expect_value(t, scalar(t, store, "SELECT nextval('r')").i, i64(1))
}

@(test)
test_set_local_lasts_to_the_end_of_the_transaction :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	conn := db.embed_wrap(store)
	defer db.embed_close(conn)
	conn_exec(t, conn, "SET app_x = 'outer'")
	conn_exec(t, conn, "BEGIN")
	conn_exec(t, conn, "SET LOCAL app_x = 'inner'")
	conn_exec(t, conn, "SET LOCAL app_x = 'again'")
	conn_exec(t, conn, "SET LOCAL app_y = 'new'")
	inner, _ := conn_variable(conn, "app_x")
	testing.expect_value(t, inner, "again")
	conn_exec(t, conn, "COMMIT")
	after, _ := conn_variable(conn, "app_x")
	testing.expect_value(t, after, "outer")
	_, has_y := conn_variable(conn, "app_y")
	testing.expect(t, !has_y)
	// A rollback gives it back too.
	conn_exec(t, conn, "BEGIN")
	conn_exec(t, conn, "SET LOCAL app_x = 'inner'")
	conn_exec(t, conn, "ROLLBACK")
	rolled, _ := conn_variable(conn, "app_x")
	testing.expect_value(t, rolled, "outer")
	// Outside a transaction it does nothing.
	conn_exec(t, conn, "SET LOCAL app_x = 'alone'")
	alone, _ := conn_variable(conn, "app_x")
	testing.expect_value(t, alone, "outer")
}

@(test)
test_set_rolls_back_with_its_transaction :: proc(t: ^testing.T) {
	// A plain SET in a transaction lasts past its COMMIT and not past its
	// ROLLBACK, as PostgreSQL's (DE-113): it outlived the rollback.
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	conn := db.embed_wrap(store)
	defer db.embed_close(conn)
	conn_exec(t, conn, "SET app_x = 'outer'")
	conn_exec(t, conn, "BEGIN")
	conn_exec(t, conn, "SET app_x = 'inner'")
	conn_exec(t, conn, "SET app_y = 'new'")
	inner, _ := conn_variable(conn, "app_x")
	testing.expect_value(t, inner, "inner")
	conn_exec(t, conn, "ROLLBACK")
	rolled, _ := conn_variable(conn, "app_x")
	testing.expect_value(t, rolled, "outer")
	_, has_y := conn_variable(conn, "app_y")
	testing.expect(t, !has_y)
	// A commit keeps it, and a SET LOCAL after it ends with the transaction.
	conn_exec(t, conn, "BEGIN")
	conn_exec(t, conn, "SET app_x = 'kept'")
	conn_exec(t, conn, "SET LOCAL app_x = 'local'")
	conn_exec(t, conn, "COMMIT")
	kept, _ := conn_variable(conn, "app_x")
	testing.expect_value(t, kept, "kept")
	// Outside a transaction a SET stays.
	conn_exec(t, conn, "SET app_x = 'alone'")
	alone, _ := conn_variable(conn, "app_x")
	testing.expect_value(t, alone, "alone")
}

@(test)
test_advisory_locks_go_with_their_session_and_transaction :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	holder := db.embed_wrap(store)
	conn_exec(t, holder, "SELECT pg_advisory_lock(5)")
	testing.expect(t, !scalar(t, store, "SELECT pg_try_advisory_lock(5)").b)
	db.embed_close(holder)
	testing.expect(t, scalar(t, store, "SELECT pg_try_advisory_lock(5)").b)
	testing.expect(t, scalar(t, store, "SELECT pg_advisory_unlock(5)").b)
	// A transaction's lock goes when it ends, the session's when it unlocks.
	other := db.embed_wrap(store)
	defer db.embed_close(other)
	conn_exec(t, other, "BEGIN")
	conn_exec(t, other, "SELECT pg_advisory_xact_lock(6)")
	conn_exec(t, other, "SELECT pg_advisory_lock(6)")
	testing.expect(t, !scalar(t, store, "SELECT pg_try_advisory_lock(6)").b)
	conn_exec(t, other, "COMMIT")
	testing.expect(t, !scalar(t, store, "SELECT pg_try_advisory_lock(6)").b)
	conn_exec(t, other, "SELECT pg_advisory_unlock(6)")
	testing.expect(t, scalar(t, store, "SELECT pg_try_advisory_lock(6)").b)
	testing.expect(t, scalar(t, store, "SELECT pg_advisory_unlock(6)").b)
	// pg_advisory_unlock gives back the session's holds, not a transaction's.
	conn_exec(t, other, "BEGIN")
	conn_exec(t, other, "SELECT pg_advisory_xact_lock(8)")
	conn_exec(t, other, "SELECT pg_advisory_unlock(8)")
	testing.expect(t, !scalar(t, store, "SELECT pg_try_advisory_lock(8)").b)
	conn_exec(t, other, "COMMIT")
	testing.expect(t, scalar(t, store, "SELECT pg_try_advisory_lock(8)").b)
	// Outside a block the statement is the transaction.
	conn_exec(t, other, "SELECT pg_advisory_xact_lock(7)")
	testing.expect(t, scalar(t, store, "SELECT pg_try_advisory_lock(7)").b)
}

@(test)
test_pg_objects_follow_their_names :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	// DEALLOCATE drops what PREPARE kept.
	run_done(t, store, "PREPARE plan AS SELECT 1")
	run_done(t, store, "DEALLOCATE plan")
	testing.expect(t, run_error(t, store, "EXECUTE plan").kind != .None)
	testing.expect(t, run_error(t, store, "DEALLOCATE plan").kind != .None)
	// A comment follows a rename and goes with its object.
	run_done(t, store, "CREATE TABLE c (a INT)")
	run_done(t, store, "COMMENT ON TABLE c IS 'kept'")
	run_done(t, store, "COMMENT ON COLUMN c.a IS 'col'")
	run_done(t, store, "ALTER TABLE c RENAME TO d")
	run_done(t, store, "ALTER TABLE d RENAME COLUMN a TO b")
	testing.expect_value(t, scalar(t, store, "SELECT obj_description('d'::regclass, 'pg_class')").s, "kept")
	testing.expect_value(t, scalar(t, store, "SELECT col_description('d'::regclass, 1)").s, "col")
	run_done(t, store, "ALTER TABLE d ADD COLUMN e INT")
	run_done(t, store, "COMMENT ON COLUMN d.e IS 'e'")
	run_done(t, store, "ALTER TABLE d DROP COLUMN e")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM _pg_comment").i, i64(2))
	run_done(t, store, "DROP TABLE d")
	run_done(t, store, "CREATE TABLE d (b INT)")
	testing.expect_value(t, scalar(t, store, "SELECT obj_description('d'::regclass, 'pg_class')").kind, db.Value_Kind.Null)
	run_done(t, store, "CREATE VIEW w AS SELECT 1 AS one")
	run_done(t, store, "COMMENT ON VIEW w IS 'view'")
	run_done(t, store, "DROP VIEW w")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM _pg_comment").i, i64(0))
}

@(test)
test_postgres_nulls_order_windows_and_aggregates :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE n (x INT)")
	run_done(t, store, "INSERT INTO n VALUES (2), (NULL), (1)")
	windows := "SELECT group_concat(coalesce(x, 'n') || ':' || r, ' ') FROM (SELECT x, row_number() OVER (ORDER BY x) AS r FROM n ORDER BY r)"
	aggregate := "SELECT group_concat(coalesce(x, 'n'), ',' ORDER BY x) FROM n"
	descending := "SELECT group_concat(coalesce(x, 'n'), ',' ORDER BY x DESC) FROM n"
	testing.expect_value(t, scalar(t, store, windows).s, "n:1 1:2 2:3")
	testing.expect_value(t, scalar(t, store, aggregate).s, "n,1,2")
	store.default_session.postgres = true
	testing.expect_value(t, scalar(t, store, windows).s, "1:1 2:2 n:3")
	testing.expect_value(t, scalar(t, store, aggregate).s, "1,2,n")
	testing.expect_value(t, scalar(t, store, descending).s, "n,2,1")
}
