package tests

import "core:testing"

import db "../engine"

// PostgreSQL's counters do not go back with a rollback (DE-113): over its
// wire a SERIAL key and a sequence never give again what a rolled-back
// transaction took, in this process or in one started after it.

// rolled_back runs statements in a write transaction of the store's session
// and rolls it back, answering the first value the last one gave.
@(private = "file")
rolled_back :: proc(t: ^testing.T, store: ^db.Store, statements: []string, loc := #caller_location) -> i64 {
	tx := db.tx_begin_write_in(&store.default_session)
	answer := i64(-1)
	for sql in statements {
		result, err := db.sql_execute_in_tx_params(tx, sql, nil)
		testing.expectf(t, err.kind == .None, "%s: %s", sql, err.message, loc = loc)
		db.error_free(&err)
		if len(result.rows) > 0 && len(result.rows[0]) > 0 do answer = result.rows[0][0].i
		db.sql_result_destroy(&result)
	}
	db.tx_rollback(tx)
	return answer
}

@(test)
test_pg_counters_survive_rollback_and_restart :: proc(t: ^testing.T) {
	store := fresh_db(t, "pg_counters")
	if store == nil do return
	store.default_session.postgres = true
	run_done(t, store, "CREATE TABLE s (id SERIAL PRIMARY KEY, v TEXT)")
	run_done(t, store, "CREATE SEQUENCE q")
	testing.expect_value(t, rolled_back(t, store, {"INSERT INTO s (v) VALUES ('a')", "SELECT nextval('q')"}), i64(1))
	run_done(t, store, "INSERT INTO s (v) VALUES ('b')")
	testing.expect_value(t, scalar(t, store, "SELECT id FROM s WHERE v = 'b'").i, i64(2))
	testing.expect_value(t, scalar(t, store, "SELECT nextval('q')").i, i64(2))
	// Rolled back last, with nothing committed after: the next process still
	// does not give 3.
	rolled_back(t, store, {"INSERT INTO s (v) VALUES ('c')"})
	testing.expect_value(t, rolled_back(t, store, {"SELECT nextval('q')"}), i64(3))
	db.store_close(store)
	reopened, err := db.store_open("_test_pg_counters", {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(err), "reopen: %s", err.message) do return
	defer cleanup_db(reopened, "pg_counters")
	reopened.default_session.postgres = true
	run_done(t, reopened, "INSERT INTO s (v) VALUES ('d')")
	testing.expect_value(t, scalar(t, reopened, "SELECT id FROM s WHERE v = 'd'").i, i64(4))
	testing.expect_value(t, scalar(t, reopened, "SELECT nextval('q')").i, i64(4))
	// The floors are no sequences of the catalog.
	testing.expect_value(t, scalar(t, reopened, "SELECT count(*) FROM pg_catalog.pg_sequences").i, i64(1))
}

// Elsewhere a rolled-back insert's key is given again, as in SQLite.
@(test)
test_native_counters_follow_the_transaction :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE n (id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)")
	rolled_back(t, store, {"INSERT INTO n (v) VALUES ('a')"})
	run_done(t, store, "INSERT INTO n (v) VALUES ('b')")
	testing.expect_value(t, scalar(t, store, "SELECT id FROM n WHERE v = 'b'").i, i64(1))
}
