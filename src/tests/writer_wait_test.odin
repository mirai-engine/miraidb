package tests

import "core:testing"
import "core:time"

import db "../engine"

// Every statement that writes outside a transaction waits for another
// connection's open transaction as its own session says, and gives up with
// "database is locked". PRAGMA user_version, application_id and page_size, and
// VACUUM, used to wait for the writer without a limit: on a server that held its
// statement lock meanwhile, the open transaction's COMMIT never got in and the
// whole server hung (AUDIT-16 CON-1). Here the wait gives up at once, so a
// statement that still waits without a limit hangs this test.

@(private = "file")
refuse_at_once :: proc(ctx: rawptr, count: int, started: time.Tick) -> bool {return false}

@(private = "file")
expect_locked :: proc(t: ^testing.T, session: ^db.Session, sql: string) {
	result, err := db.sql_execute_in(session, sql)
	defer db.sql_result_destroy(&result)
	defer db.error_free(&err)
	testing.expectf(t, err.kind == .Locked, "%s: got %v %s", sql, err.kind, err.message)
}

@(test)
test_writes_give_up_on_another_transaction :: proc(t: ^testing.T) {
	store := fresh_db(t, "writer_wait")
	if store == nil do return
	defer cleanup_db(store, "writer_wait")
	other: db.Session
	db.session_init(&other, store)
	defer db.session_destroy(&other)
	other.writer_wait = refuse_at_once

	// A page size takes effect at once on a database with no table yet.
	holder := db.tx_begin_write(store)
	expect_locked(t, &other, "PRAGMA page_size = 8192")
	db.tx_rollback(holder)

	if err := run_err(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY)"); !testing.expect(t, db.error_ok(err)) do return
	holder = db.tx_begin_write(store)
	for sql in ([]string{"INSERT INTO t VALUES (1)", "PRAGMA user_version = 7", "PRAGMA application_id = 3", "VACUUM"}) {
		expect_locked(t, &other, sql)
	}
	db.tx_rollback(holder)

	// With the writer free, each of them runs.
	for sql in ([]string{"INSERT INTO t VALUES (1)", "PRAGMA user_version = 7", "PRAGMA application_id = 3", "VACUUM"}) {
		result, err := db.sql_execute_in(&other, sql)
		testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message)
		db.sql_result_destroy(&result)
		db.error_free(&err)
	}
	testing.expect_value(t, scalar(t, store, "PRAGMA user_version").i, i64(7))
}
