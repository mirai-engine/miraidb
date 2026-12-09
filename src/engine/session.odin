package engine

// A session is one connection's state, which the engine owns for every front
// (A5): the embedded API, the C API, the SQLite facade, PostgreSQL's wire and
// the server's clients each hold one per connection and only translate their
// protocol. A transaction runs in a session (Tx.session) and reads what is the
// connection's from it, not from the Store every connection to the database
// shares: who is calling, its counters, its hooks, its cancellation, its
// limits. `scripts/session_state.py` counts what still lives outside one.
//
// A Store keeps a session of its own (Store.default_session) for the calls
// that come with no connection: the engine's own reads, and the tests and
// tools that run SQL on a store.
//
// The fields move here one step at a time (PLAN-ARQUITECTURA.md, A5 en
// detalle); each step lowers the count.
Session :: struct {
	store: ^Store,
}

// session_init makes a session on a store. A front embeds it in its
// connection; session_destroy lets go of what it owns.
session_init :: proc(session: ^Session, store: ^Store) {
	session.store = store
}

session_destroy :: proc(session: ^Session) {
	session.store = nil
}

// tx_session is the session a transaction runs in: its own, or the store's
// for one begun without a connection.
tx_session :: #force_inline proc(tx: ^Tx) -> ^Session {
	return tx.session != nil ? tx.session : &tx.store.default_session
}
