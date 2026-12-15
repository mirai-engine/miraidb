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

// One connection's interrupt, progress handler and limits are its own (A5), as
// in SQLite: they used to be the store's, so sqlite3_interrupt on one
// connection stopped the statement of every other. The store's own flag still
// stops every connection's (the server's statement timeout), and a connection
// starts from the limits its store's own session has.
@(test)
test_one_connections_interrupt_and_limits_leave_another_alone :: proc(t: ^testing.T) {
	a, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(a)
	b := db.embed_wrap(a.store)
	defer db.embed_close(b)
	testing.expect(t, db.error_ok(db.embed_exec(a, "CREATE TABLE t (v INT)")))
	testing.expect(t, db.error_ok(db.embed_exec(a, "INSERT INTO t SELECT value FROM generate_series(1, 50)")))
	run :: proc(session: ^db.Session) -> db.Error_Kind {
		result, run_err := db.sql_execute_in(session, "SELECT v FROM t")
		defer db.sql_result_destroy(&result)
		kind := run_err.kind
		db.error_free(&run_err)
		return kind
	}
	db.session_cancel(&a.session)
	testing.expect_value(t, run(&a.session), db.Error_Kind.Cancelled)
	testing.expect_value(t, run(&b.session), db.Error_Kind.None)
	db.session_clear_cancel(&a.session)
	testing.expect_value(t, run(&a.session), db.Error_Kind.None)
	// The store's flag stops both.
	db.store_cancel(a.store)
	testing.expect_value(t, run(&a.session), db.Error_Kind.Cancelled)
	testing.expect_value(t, run(&b.session), db.Error_Kind.Cancelled)
	db.store_clear_cancel(a.store)
	// A progress handler that asks to stop stops its connection alone.
	stop :: proc(ctx: rawptr) -> bool { return true }
	db.session_set_progress(&a.session, 1, stop, nil)
	testing.expect_value(t, run(&a.session), db.Error_Kind.Cancelled)
	testing.expect_value(t, run(&b.session), db.Error_Kind.None)
	db.session_set_progress(&a.session, 0, nil, nil)
	db.session_clear_cancel(&a.session)
	// A limit set on a connection is its own; one set on the store is where a
	// connection opened later starts.
	db.session_set_row_quota(&a.session, 5)
	testing.expect_value(t, run(&a.session), db.Error_Kind.Quota_Exceeded)
	testing.expect_value(t, run(&b.session), db.Error_Kind.None)
	db.store_set_row_quota(a.store, 7)
	c := db.embed_wrap(a.store)
	defer db.embed_close(c)
	testing.expect_value(t, c.session.max_rows_per_query, u64(7))
	testing.expect_value(t, b.session.max_rows_per_query, u64(0))
	testing.expect_value(t, run(&c.session), db.Error_Kind.Quota_Exceeded)
}

// A connection's hooks hear its own changes (A5), as in SQLite: they used to be
// the store's, so a second connection's writes reached the first one's update,
// pre-update and commit hooks.
@(test)
test_a_connections_hooks_hear_its_own_changes :: proc(t: ^testing.T) {
	a, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(a)
	b := db.embed_wrap(a.store)
	defer db.embed_close(b)
	testing.expect(t, db.error_ok(db.embed_exec(a, "CREATE TABLE t (id INTEGER PRIMARY KEY, v INT)")))
	Heard :: struct {
		rows, events, commits, rollbacks: int,
	}
	heard: Heard
	a.session.hooks.row_change = proc(ctx: rawptr, change: db.Row_Change, database: string, table: string, rowid: i64) {
		(^Heard)(ctx).rows += 1
	}
	a.session.hooks.row_change_ctx = &heard
	a.session.hooks.row_event = proc(ctx: rawptr, event: ^db.Row_Event) {
		(^Heard)(ctx).events += 1
	}
	a.session.hooks.row_event_ctx = &heard
	a.session.hooks.commit = proc(ctx: rawptr) -> bool {
		(^Heard)(ctx).commits += 1
		return false
	}
	a.session.hooks.commit_ctx = &heard
	a.session.hooks.rollback = proc(ctx: rawptr) {
		(^Heard)(ctx).rollbacks += 1
	}
	a.session.hooks.rollback_ctx = &heard
	testing.expect(t, db.error_ok(db.embed_exec(b, "INSERT INTO t (id, v) VALUES (1, 1), (2, 2)")))
	testing.expect(t, db.error_ok(db.embed_exec(b, "BEGIN")))
	testing.expect(t, db.error_ok(db.embed_exec(b, "UPDATE t SET v = 3")))
	testing.expect(t, db.error_ok(db.embed_exec(b, "ROLLBACK")))
	testing.expect_value(t, heard, Heard{})
	testing.expect(t, db.error_ok(db.embed_exec(a, "INSERT INTO t (id, v) VALUES (3, 3)")))
	testing.expect(t, db.error_ok(db.embed_exec(a, "BEGIN")))
	testing.expect(t, db.error_ok(db.embed_exec(a, "DELETE FROM t WHERE id = 1")))
	testing.expect(t, db.error_ok(db.embed_exec(a, "ROLLBACK")))
	testing.expect_value(t, heard, Heard{rows = 2, events = 2, commits = 1, rollbacks = 1})
}

// PRAGMA foreign_keys is the connection's (A5), as in SQLite: turning the keys
// off on one connection used to turn them off for every connection to the
// store.
@(test)
test_one_connections_foreign_keys_pragma_leaves_another_alone :: proc(t: ^testing.T) {
	a, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(a)
	b := db.embed_wrap(a.store)
	defer db.embed_close(b)
	testing.expect(t, db.error_ok(db.embed_exec(a, "CREATE TABLE p (id INTEGER PRIMARY KEY)")))
	testing.expect(t, db.error_ok(db.embed_exec(a, "CREATE TABLE c (id INTEGER PRIMARY KEY, p INT REFERENCES p (id))")))
	testing.expect(t, db.error_ok(db.embed_exec(a, "PRAGMA foreign_keys = OFF")))
	testing.expect(t, db.error_ok(db.embed_exec(a, "INSERT INTO c (id, p) VALUES (1, 99)")))
	b_err := db.embed_exec(b, "INSERT INTO c (id, p) VALUES (2, 99)")
	testing.expect(t, !db.error_ok(b_err))
	db.error_free(&b_err)
	keys :: proc(t: ^testing.T, conn: ^db.Embed_Conn) -> i64 {
		stmt := db.embed_prepare(conn, "PRAGMA foreign_keys")
		if !testing.expect(t, stmt != nil) do return -1
		defer db.embed_finalize(stmt)
		has_row, step_err := db.embed_step(stmt)
		if !testing.expect(t, db.error_ok(step_err) && has_row) do return -1
		return db.embed_column_int(stmt, 0)
	}
	testing.expect_value(t, keys(t, a), 0)
	testing.expect_value(t, keys(t, b), 1)
}

// A connection's functions and collations are its own (A5), as in SQLite: they
// are found before the store's, and another connection does not reach them. A
// view's tree, kept by the store for every connection, does not carry one
// connection's function to another.
@(test)
test_a_connections_functions_and_collations_are_its_own :: proc(t: ^testing.T) {
	a, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(a)
	b := db.embed_wrap(a.store)
	defer db.embed_close(b)
	answer :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) -> (i64, bool) {
		stmt := db.embed_prepare(conn, sql)
		if stmt == nil do return 0, false
		defer db.embed_finalize(stmt)
		has_row, step_err := db.embed_step(stmt)
		if !db.error_ok(step_err) || !has_row {
			db.error_free(&step_err)
			return 0, false
		}
		return db.embed_column_int(stmt, 0), true
	}
	one :: proc(args: []db.Value, user: rawptr) -> (db.Value, db.Error) {return db.value_int(1), db.ERROR_NONE}
	two :: proc(args: []db.Value, user: rawptr) -> (db.Value, db.Error) {return db.value_int(2), db.ERROR_NONE}
	backwards :: proc(x, y: string, user: rawptr) -> int {
		if x == y do return 0
		return x < y ? 1 : -1
	}
	testing.expect(t, db.error_ok(db.store_register_function(a.store, "pick", 0, one)))
	testing.expect(t, db.error_ok(db.session_register_function(&a.session, "pick", 0, two)))
	testing.expect(t, db.error_ok(db.session_register_function(&a.session, "mine", 0, two)))
	testing.expect(t, db.error_ok(db.session_register_collation(&a.session, "backwards", backwards)))
	value, ok := answer(t, a, "SELECT pick()")
	testing.expect(t, ok && value == 2)
	value, ok = answer(t, b, "SELECT pick()")
	testing.expect(t, ok && value == 1)
	value, ok = answer(t, a, "SELECT mine()")
	testing.expect(t, ok && value == 2)
	_, ok = answer(t, b, "SELECT mine()")
	testing.expect(t, !ok)
	value, ok = answer(t, a, "SELECT 'a' < 'b' COLLATE backwards")
	testing.expect(t, ok && value == 0)
	_, ok = answer(t, b, "SELECT 'a' < 'b' COLLATE backwards")
	testing.expect(t, !ok)
	// A function that replaces a builtin is linked when its statement is
	// resolved (Call_Link). b reads the view first, so the store keeps its
	// tree with b's link; a still reaches its own upper.
	testing.expect(t, db.error_ok(db.store_register_function(a.store, "upper", 1, one, nil, true)))
	testing.expect(t, db.error_ok(db.session_register_function(&a.session, "upper", 1, two, nil, true)))
	testing.expect(t, db.error_ok(db.embed_exec(b, "CREATE VIEW v AS SELECT upper('x') AS p")))
	value, ok = answer(t, b, "SELECT p FROM v")
	testing.expect(t, ok && value == 1)
	value, ok = answer(t, a, "SELECT p FROM v")
	testing.expect(t, ok && value == 2)
	value, ok = answer(t, b, "SELECT p FROM v")
	testing.expect(t, ok && value == 1)
	// A query run by its text is kept by the store, resolved, links and all:
	// b's run is not a's.
	run :: proc(session: ^db.Session) -> i64 {
		result, run_err := db.sql_execute_in(session, "SELECT upper('y')")
		defer db.sql_result_destroy(&result)
		if !db.error_ok(run_err) {
			db.error_free(&run_err)
			return -1
		}
		return result.rows[0][0].i
	}
	testing.expect_value(t, run(&b.session), 1)
	testing.expect_value(t, run(&b.session), 1)
	testing.expect_value(t, run(&a.session), 2)
	testing.expect_value(t, run(&b.session), 1)
	// So is a trigger's body, kept by the store for every connection.
	testing.expect(t, db.error_ok(db.embed_exec(b, "CREATE TABLE t (v INT)")))
	testing.expect(t, db.error_ok(db.embed_exec(b, "CREATE TABLE heard (v INT)")))
	testing.expect(t, db.error_ok(db.embed_exec(b, "CREATE TRIGGER t_heard AFTER INSERT ON t BEGIN INSERT INTO heard VALUES (upper('z')); END")))
	testing.expect(t, db.error_ok(db.embed_exec(b, "INSERT INTO t VALUES (1)")))
	testing.expect(t, db.error_ok(db.embed_exec(b, "INSERT INTO t VALUES (2)")))
	testing.expect(t, db.error_ok(db.embed_exec(a, "INSERT INTO t VALUES (3)")))
	value, ok = answer(t, b, "SELECT sum(v) FROM heard")
	testing.expect(t, ok && value == 4)
}

// ATTACH is the connection's (A5), as in SQLite: another connection to the
// store does not see the database, a name only it has does not resolve for
// the other one (not even through the store's kept trees), and DETACH, or the
// connection closing, closes it.
@(test)
test_a_connections_attached_databases_are_its_own :: proc(t: ^testing.T) {
	a, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(a)
	b := db.embed_wrap(a.store)
	defer db.embed_close(b)
	run :: proc(session: ^db.Session, sql: string) -> db.Error_Kind {
		result, run_err := db.sql_execute_in(session, sql)
		defer db.sql_result_destroy(&result)
		kind := run_err.kind
		db.error_free(&run_err)
		return kind
	}
	testing.expect_value(t, run(&a.session, "ATTACH ':memory:' AS side"), db.Error_Kind.None)
	testing.expect_value(t, run(&a.session, "CREATE TABLE side.only_side (v INT)"), db.Error_Kind.None)
	testing.expect_value(t, run(&a.session, "INSERT INTO side.only_side VALUES (1)"), db.Error_Kind.None)
	testing.expect_value(t, run(&a.session, "SELECT v FROM side.only_side"), db.Error_Kind.None)
	testing.expect(t, run(&b.session, "SELECT v FROM side.only_side") != .None)
	// The same text again, after a's run kept its tree: still a's alone.
	testing.expect_value(t, run(&a.session, "SELECT v FROM side.only_side"), db.Error_Kind.None)
	testing.expect(t, run(&b.session, "SELECT v FROM side.only_side") != .None)
	// b may attach a database under the same name: it is b's.
	testing.expect_value(t, run(&b.session, "ATTACH ':memory:' AS side"), db.Error_Kind.None)
	testing.expect(t, run(&b.session, "SELECT v FROM side.only_side") != .None)
	testing.expect_value(t, len(a.session.attached), 1)
	testing.expect_value(t, len(b.session.attached), 1)
	testing.expect_value(t, run(&a.session, "DETACH side"), db.Error_Kind.None)
	testing.expect_value(t, len(a.session.attached), 0)
	testing.expect(t, run(&a.session, "SELECT v FROM side.only_side") != .None)
}

// A connection that owns its store and attached a database closes it with
// itself, leaking nothing. The session (and what it attached) goes before the
// store their catalog points at: it closed the store first, and closing the
// attachment touched the freed store, which crashed sqldiff on the SQLite face
// (CI 95). The tracking allocator does not see that write, so this test guards
// the leak and the gate "SQLite's tools on the facade" the order.
@(test)
test_a_connection_with_an_attachment_closes_before_its_store :: proc(t: ^testing.T) {
	conn, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	testing.expect(t, db.error_ok(db.embed_exec(conn, "ATTACH ':memory:' AS aux")))
	testing.expect(t, db.error_ok(db.embed_exec(conn, "CREATE TABLE aux.t (v INT)")))
	db.embed_close(conn)
}
