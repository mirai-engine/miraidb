package tests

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
