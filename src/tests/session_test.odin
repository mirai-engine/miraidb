package tests

import "core:fmt"
import "core:testing"

import db "../engine"

// A transaction runs in a session (A5): a connection's in its own, one begun on
// a store with no connection in the store's. Two connections to one store have
// two sessions.
@(test)
test_a_transaction_runs_in_its_connections_session :: proc(t: ^testing.T) {
	a, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(a)
	b := db.embed_wrap(a.store)
	defer db.embed_close(b)
	testing.expect(t, &a.session != &b.session)
	testing.expect(t, a.session.store == a.store && b.session.store == a.store)
	for conn in ([]^db.Embed_Conn{a, b}) {
		err = db.embed_exec(conn, "BEGIN")
		testing.expect(t, db.error_ok(err))
		testing.expect(t, conn.tx != nil && db.tx_session(conn.tx) == &conn.session)
		err = db.embed_exec(conn, "COMMIT")
		testing.expect(t, db.error_ok(err))
	}
	tx := db.tx_begin_read(a.store)
	testing.expect(t, db.tx_session(tx) == &a.store.default_session)
	db.tx_rollback(tx)
}

// Two server connections each keep their own identity and SET variables (A5):
// the store used to carry one identity, set before each request, and one map of
// variables every connection shared.
@(test)
test_two_connections_keep_their_own_identity_and_variables :: proc(t: ^testing.T) {
	store, host := fresh_host(t, "session_identity")
	if store == nil do return
	defer destroy_host(store, host, "session_identity")
	testing.expect(t, db.host_client_connect(host, 1))
	testing.expect(t, db.host_client_connect(host, 2))
	ask :: proc(t: ^testing.T, host: ^db.Host, owner: u64, sql: string) -> string {
		request := db.wire_encode_query(sql, nil)
		defer delete(request)
		response := db.wire_request_owned(host, request, owner)
		defer delete(response)
		result, err := db.wire_decode_result(response, context.allocator)
		if !db.error_ok(err) {
			db.error_free(&err)
			return "error"
		}
		defer db.sql_result_destroy(&result)
		if len(result.rows) == 0 || len(result.rows[0]) == 0 do return ""
		// The last column: a SHOW answers its name, then its value.
		row := result.rows[0]
		value := row[len(row) - 1]
		#partial switch value.kind {
		case .String:
			return fmt.tprintf("%s", value.s)
		case .Int:
			return fmt.tprintf("%d", value.i)
		case .Identity:
			identity := db.value_identity_of(value)
			return fmt.tprintf("%02x%02x%02x%02x", identity[0], identity[1], identity[2], identity[3])
		}
		return fmt.tprintf("%v", value.kind)
	}
	ONE :: "0101010101010101010101010101010101010101010101010101010101010101"
	ask(t, host, 1, "SET identity = '" + ONE + "'")
	ask(t, host, 2, "SET answer = 42")
	// Interleaved: each request runs as its own connection.
	testing.expect_value(t, ask(t, host, 1, "SHOW identity"), "01010101")
	testing.expect_value(t, ask(t, host, 2, "SHOW identity"), "00000000")
	testing.expect_value(t, ask(t, host, 2, "SHOW answer"), "42")
	testing.expect_value(t, ask(t, host, 1, "SHOW answer"), "error")
	testing.expect_value(t, ask(t, host, 1, "SHOW identity"), "01010101")
	db.host_client_disconnect(host, 1)
	db.host_client_disconnect(host, 2)
}

// changes(), last_insert_rowid() and total_changes() are the connection's (A5),
// as in SQLite: another connection's write to the same store leaves them as
// they were. They used to live on the store, so b's insert changed what a read.
@(test)
test_two_connections_keep_their_own_change_counters :: proc(t: ^testing.T) {
	a, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(a)
	b := db.embed_wrap(a.store)
	defer db.embed_close(b)
	ask :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) -> i64 {
		stmt := db.embed_prepare(conn, sql)
		if !testing.expect(t, stmt != nil) do return -1
		defer db.embed_finalize(stmt)
		has_row, step_err := db.embed_step(stmt)
		if !testing.expect(t, db.error_ok(step_err) && has_row) do return -1
		return db.embed_column_int(stmt, 0)
	}
	testing.expect(t, db.error_ok(db.embed_exec(a, "CREATE TABLE t (id INTEGER PRIMARY KEY, v INT)")))
	testing.expect(t, db.error_ok(db.embed_exec(a, "INSERT INTO t (id, v) VALUES (7, 1), (8, 1)")))
	testing.expect(t, db.error_ok(db.embed_exec(b, "INSERT INTO t (id, v) VALUES (20, 2)")))
	testing.expect(t, db.error_ok(db.embed_exec(b, "UPDATE t SET v = 3")))
	testing.expect_value(t, ask(t, a, "SELECT changes()"), 2)
	testing.expect_value(t, ask(t, a, "SELECT last_insert_rowid()"), 8)
	testing.expect_value(t, ask(t, a, "SELECT total_changes()"), 2)
	testing.expect_value(t, ask(t, b, "SELECT changes()"), 3)
	testing.expect_value(t, ask(t, b, "SELECT last_insert_rowid()"), 20)
	testing.expect_value(t, ask(t, b, "SELECT total_changes()"), 4)
}
