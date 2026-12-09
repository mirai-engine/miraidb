package engine

import "core:mem"
import "core:strings"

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
	store:     ^Store,
	// identity is who the connection runs as: what the policies and grants
	// see, and what a token or SET identity changes.
	identity:  Identity,
	// owner is the connection on the server (Client.owner): LISTEN and NOTIFY
	// name it. 0 for a connection with no server.
	owner:     u64,
	// variables are its SET values, by lowercased name.
	variables: map[string]Value,
	// The counters answer changes(), last_insert_rowid() and total_changes():
	// the rows the connection's last INSERT, UPDATE or DELETE changed, the row
	// id of its last insert, and every row it changed since it opened. In
	// SQLite they are the connection's, so another connection's write leaves
	// them as they were.
	last_changes:  i64,
	last_row_id:   i64,
	total_changes: i64,
}

// session_init makes a session on a store. A front embeds it in its
// connection; session_destroy lets go of what it owns. A session made again
// on another store (a connection that reopens) keeps nothing of the first.
session_init :: proc(session: ^Session, store: ^Store) {
	session_destroy(session)
	session.store = store
}

session_destroy :: proc(session: ^Session) {
	for name, value in session.variables {
		delete(name)
		value_deep_free(value, context.allocator)
	}
	delete(session.variables)
	session^ = {}
}

// --- Identity ----------------------------------------------------------------

session_set_identity :: proc(session: ^Session, identity: Identity) {
	session.identity = identity
}

session_identity :: proc(session: ^Session) -> Identity {
	return session.identity
}

// --- Variables ---------------------------------------------------------------

// session_set_variable records a SET value. Variables are not part of the log:
// they belong to the connection, not to the database, and a connection is used
// by one thread at a time, so they take no lock.
session_set_variable :: proc(session: ^Session, name: string, value: Value) -> Error {
	if len(name) == 0 {
		return errf(.Invalid_Argument, "a variable needs a name")
	}
	if session.variables == nil do session.variables = make(map[string]Value)
	// A name set again keeps the key the map already holds.
	lookup := strings.to_lower(name, context.temp_allocator)
	if existing, found := session.variables[lookup]; found {
		value_deep_free(existing, context.allocator)
		session.variables[lookup] = value_clone(value, context.allocator)
		return ERROR_NONE
	}
	session.variables[strings.clone(lookup)] = value_clone(value, context.allocator)
	return ERROR_NONE
}

session_get_variable :: proc(session: ^Session, name: string) -> (Value, bool) {
	value, found := session.variables[strings.to_lower(name, context.temp_allocator)]
	if !found do return {}, false
	return value_clone(value, context.allocator), true
}

session_variable_names :: proc(session: ^Session, alloc: mem.Allocator) -> []string {
	names := make([dynamic]string, 0, len(session.variables), alloc)
	for name in session.variables do append(&names, name)
	slice_sort_strings(names[:])
	return names[:]
}

// tx_session is the session a transaction runs in: its own, or the store's
// for one begun without a connection.
tx_session :: #force_inline proc(tx: ^Tx) -> ^Session {
	return tx.session != nil ? tx.session : &tx.store.default_session
}
