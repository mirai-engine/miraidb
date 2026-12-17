package engine

import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"

// Session_Tuning is what a connection's tuning pragmas hold. The engine has
// no page cache, memory map, temporary file store, journal to truncate or WAL
// to checkpoint for them to steer: on a SQLite database they keep the value,
// as SQLite does, so a tool that sets one reads back what it set (DE-87,
// pragma_sqlite_tuning).
Session_Tuning :: struct {
	cache_size:         i64,
	mmap_size:          i64,
	temp_store:         i64,
	journal_size_limit: i64,
	wal_autocheckpoint: i64,
}

// SESSION_TUNING_DEFAULT are SQLite 3.54's defaults.
SESSION_TUNING_DEFAULT :: Session_Tuning {
	cache_size         = -2000,
	mmap_size          = 0,
	temp_store         = 0,
	journal_size_limit = -1,
	wal_autocheckpoint = 1000,
}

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
	// see, and what a token or SET identity changes. Read it with
	// session_identity: guard covers it.
	identity:  Identity,
	// busy_timeout_ms is how long a write waits for another connection's write
	// lock before it fails with "database is locked" (sqlite3_busy_timeout,
	// PRAGMA busy_timeout). busy_handler, when set, decides instead of the
	// timeout whether a connection kept waiting tries again
	// (sqlite3_busy_handler): it is asked with how many times it has been
	// asked for this wait.
	busy_timeout_ms: int,
	busy_handler:    Busy_Handler,
	busy_user:       rawptr,
	// tuning holds the knobs SQLite keeps per connection and a tool sets and
	// reads back (PRAGMA cache_size and the like, DE-87).
	tuning:          Session_Tuning,
	// guard covers identity and attached. A store's default session is the
	// connection of every sql_execute(store, ...), from any thread, so one
	// thread's ATTACH or store_set_identity met another's read (CON-8).
	guard:     sync.RW_Mutex,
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
	// hooks are the row-change, pre-update, commit, rollback and authorizer
	// callbacks a program installs on its connection (hooks.odin).
	hooks:         Session_Hooks,
	// registry holds the functions, aggregates and collations the program
	// registered on this connection (functions.odin): its statements reach
	// them before the store's, and another connection's do not. A session
	// with a registry of its own does not share the store's caches of parsed
	// and resolved trees, whose links would reach its functions.
	registry:      Registry,
	// attached holds the databases the connection attached (ATTACH), by
	// name: they last as long as the connection, as in SQLite, and its
	// statements alone see them. Like a registry of its own, they keep the
	// connection out of the store's caches of resolved trees: a name may
	// resolve to one of them.
	attached:      map[string]^Store,
	// cancelled asks the connection's statement to stop at its next row
	// (sqlite3_interrupt): another thread sets it, so it is atomic. The store's
	// own flag (Store.cancelled) stops every connection's.
	cancelled:      bool,
	// writer_wait decides, while another transaction holds the store's
	// writer, whether to try again: it waits as it likes and answers false to
	// give up, which refuses the write with "database is locked", as SQLite's
	// busy timeout does. nil waits as long as it takes (AUDIT-14 C-3).
	writer_wait:     proc(ctx: rawptr, count: int, started: time.Tick) -> bool,
	writer_wait_ctx: rawptr,
	// last_commit_seq is the sequence this session's last commit took, kept
	// under the store's lock: the store's own may have moved on by the time
	// the statement answers (AUDIT-14 C-5).
	last_commit_seq: u64,
	// progress is the handler session_cancelled calls every progress_every
	// rows (sqlite3_progress_handler).
	progress:       proc(ctx: rawptr) -> bool,
	progress_ctx:   rawptr,
	progress_every: int,
	progress_count: int,
	// foreign_keys_off is PRAGMA foreign_keys = OFF: the keys are declared and
	// listed but not enforced, on this connection, as in SQLite. The engine
	// enforces them unless told; the SQLite face and a SQLite file open with
	// them off, as SQLite does, and a connection starts from its store's own
	// session's.
	foreign_keys_off:   bool,
	// postgres is a connection that speaks PostgreSQL's wire: an ORDER BY
	// without NULLS FIRST or LAST puts NULL where PostgreSQL does, last
	// ascending and first descending, instead of as the smallest value.
	postgres:           bool,
	// local_saves are the values SET LOCAL replaced in the transaction
	// local_tx, given back when it ends, and the ones a plain SET replaced in
	// it, given back when it rolls back (session_locals_restore).
	local_saves:        [dynamic]Local_Save,
	local_tx:           ^Tx,
	// SQLite's per-connection switches the migrators set (DE-88), each as
	// SQLite reads it: query_only refuses every write; case_sensitive_like
	// makes LIKE tell ASCII case apart; recursive_triggers lets a trigger fire
	// again inside its own chain; defer_foreign_keys checks every key at
	// COMMIT; ignore_check_constraints skips the CHECKs; legacy_alter_table
	// leaves views and triggers as written when a table is renamed; and
	// untrusted_schema is trusted_schema = OFF, which the engine reads back
	// (no function of its own is unsafe in a schema).
	query_only:               bool,
	case_sensitive_like:      bool,
	recursive_triggers:       bool,
	defer_foreign_keys:       bool,
	ignore_check_constraints: bool,
	legacy_alter_table:       bool,
	untrusted_schema:         bool,
	// The limits. A connection starts from its store's own session's
	// (session_init), so what a server or a CLI sets on the store before its
	// connections open applies to each of them.
	// max_rows_per_query caps how many rows one SELECT may produce; zero is
	// unlimited.
	max_rows_per_query: u64,
	// max_work_per_call caps the work one statement may spend; zero is
	// unlimited.
	max_work_per_call:  u64,
	// recursion_limit, when set, lowers the steps a WITH RECURSIVE may take
	// below RECURSION_LIMIT.
	recursion_limit:    int,
	// function_arg_limit is SQLITE_LIMIT_FUNCTION_ARG when a program lowered
	// it (0: none): a call with more arguments fails to prepare.
	function_arg_limit: int,
}

// session_init makes a session on a store. A front embeds it in its
// connection; session_destroy lets go of what it owns. A session made again
// on another store (a connection that reopens) keeps nothing of the first.
session_init :: proc(session: ^Session, store: ^Store) {
	session_destroy(session)
	session.store = store
	session.tuning = SESSION_TUNING_DEFAULT
	if store != nil && session != &store.default_session {
		base := &store.default_session
		session.max_rows_per_query = base.max_rows_per_query
		session.max_work_per_call = base.max_work_per_call
		session.recursion_limit = base.recursion_limit
		session.function_arg_limit = base.function_arg_limit
		session.foreign_keys_off = base.foreign_keys_off
	}
}

// Local_Save is a variable's value before a SET LOCAL (`local`) or a plain
// SET in a transaction, and whether it had one.
Local_Save :: struct {
	name:  string,
	value: Value,
	had:   bool,
	local: bool,
}

// session_local_save keeps a variable's value before the transaction's first
// SET LOCAL of it, or its first plain SET: PostgreSQL gives a SET back when
// its transaction rolls back (DE-113).
session_local_save :: proc(session: ^Session, tx: ^Tx, name: string, local := true) {
	context.allocator = session.store.alloc
	if session.local_tx != tx {
		session_locals_drop(session)
		session.local_tx = tx
	}
	lower := strings.to_lower(name, context.temp_allocator)
	for kept in session.local_saves do if kept.name == lower && kept.local == local do return
	value, had := session_get_variable(session, name)
	append(&session.local_saves, Local_Save{name = strings.clone(lower), value = value, had = had, local = local})
}

// session_locals_restore gives back what SET LOCAL replaced, and on a
// rollback what a plain SET replaced too: the transaction local_tx ended.
session_locals_restore :: proc(session: ^Session, rolled_back := false) {
	context.allocator = session.store.alloc
	for i := len(session.local_saves) - 1; i >= 0; i -= 1 {
		kept := session.local_saves[i]
		if !kept.local && !rolled_back do continue
		if kept.had {
			error_drop(session_set_variable(session, kept.name, kept.value))
		} else {
			session_unset_variable(session, kept.name)
		}
	}
	session_locals_drop(session)
}

@(private)
session_locals_drop :: proc(session: ^Session) {
	if session.store != nil do context.allocator = session.store.alloc
	for kept in session.local_saves {
		delete(kept.name)
		value_deep_free(kept.value, context.allocator)
	}
	delete(session.local_saves)
	session.local_saves = nil
	session.local_tx = nil
}

session_destroy :: proc(session: ^Session) {
	// A closing connection lets its advisory locks go.
	pg_advisory_end_session(session.store, session)
	for name, value in session.variables {
		delete(name)
		value_deep_free(value, context.allocator)
	}
	delete(session.variables)
	session_locals_drop(session)
	registry_destroy(&session.registry)
	session_detach_all(session)
	session^ = {}
}

// --- Identity ----------------------------------------------------------------

session_set_identity :: proc(session: ^Session, identity: Identity) {
	sync.rw_mutex_lock(&session.guard)
	session.identity = identity
	sync.rw_mutex_unlock(&session.guard)
}

session_identity :: proc(session: ^Session) -> Identity {
	sync.rw_mutex_shared_lock(&session.guard)
	defer sync.rw_mutex_shared_unlock(&session.guard)
	return session.identity
}

// --- Attached databases ------------------------------------------------------

// session_attached_get answers the database attached as `name` (the exact
// name ATTACH gave), under the session's guard.
session_attached_get :: proc(session: ^Session, name: string) -> ^Store {
	sync.rw_mutex_shared_lock(&session.guard)
	defer sync.rw_mutex_shared_unlock(&session.guard)
	return session.attached[name]
}

// session_attached_find answers the database attached under `schema`,
// compared without case, as SQLite names a schema.
session_attached_find :: proc(session: ^Session, schema: string) -> (^Store, bool) {
	sync.rw_mutex_shared_lock(&session.guard)
	defer sync.rw_mutex_shared_unlock(&session.guard)
	for name, attached in session.attached {
		if strings.equal_fold(name, schema) do return attached, true
	}
	return nil, false
}

// Session_Attached is one database a session attached, as
// session_attached_list copies it.
Session_Attached :: struct {
	name:  string,
	store: ^Store,
}

// session_attached_list copies the session's attached databases, with their
// names, into `alloc`.
session_attached_list :: proc(session: ^Session, alloc := context.temp_allocator) -> []Session_Attached {
	sync.rw_mutex_shared_lock(&session.guard)
	defer sync.rw_mutex_shared_unlock(&session.guard)
	out := make([]Session_Attached, len(session.attached), alloc)
	i := 0
	for name, attached in session.attached {
		out[i] = Session_Attached{strings.clone(name, alloc), attached}
		i += 1
	}
	return out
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

// session_unset_variable forgets a SET value: RESET, or SET ... TO DEFAULT.
session_unset_variable :: proc(session: ^Session, name: string) {
	lookup := strings.to_lower(name, context.temp_allocator)
	key, value, found := map_entry_of(&session.variables, lookup)
	if !found do return
	delete_key(&session.variables, lookup)
	value_deep_free(value, context.allocator)
	delete(key)
}

@(private = "file")
map_entry_of :: proc(m: ^map[string]Value, lookup: string) -> (string, Value, bool) {
	for key, value in m {
		if key == lookup do return key, value, true
	}
	return "", {}, false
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

// --- Cancellation and progress -----------------------------------------------

// session_cancel stops the connection's statement at its next row. It may be
// called from any thread.
session_cancel :: proc(session: ^Session) {
	sync.atomic_store(&session.cancelled, true)
}

session_clear_cancel :: proc(session: ^Session) {
	sync.atomic_store(&session.cancelled, false)
}

// session_cancelled is asked once per row by the loops that read and write
// rows, which makes it the place a progress handler is called: every
// `progress_every` questions, and a true answer cancels the statement, which is
// what sqlite3_progress_handler promises. The store's flag stops every
// connection's statement.
session_cancelled :: proc(session: ^Session) -> bool {
	if session.progress != nil {
		session.progress_count += 1
		if session.progress_count >= session.progress_every {
			session.progress_count = 0
			if session.progress(session.progress_ctx) do session_cancel(session)
		}
	}
	return sync.atomic_load(&session.cancelled) || sync.atomic_load(&session.store.cancelled)
}

// session_set_progress installs a handler called every `every` rows a
// statement visits; a nil handler or a count under 1 removes it.
session_set_progress :: proc(session: ^Session, every: int, handler: proc(ctx: rawptr) -> bool, ctx: rawptr) {
	if handler == nil || every < 1 {
		session.progress = nil
		session.progress_ctx = nil
		session.progress_every = 0
		return
	}
	session.progress = handler
	session.progress_ctx = ctx
	session.progress_every = every
	session.progress_count = 0
}

// --- Limits ------------------------------------------------------------------

// session_set_row_quota caps the rows one SELECT may produce (zero disables it).
session_set_row_quota :: proc(session: ^Session, max_rows: u64) {
	session.max_rows_per_query = max_rows
}

// session_set_work_budget caps the work one statement may spend (zero is
// unlimited). Energy counts rows plus returned bytes, so a caller pays roughly
// for the work a statement does rather than for wall-clock time.
session_set_work_budget :: proc(session: ^Session, units: u64) {
	session.max_work_per_call = units
}

// session_shares_caches reports a connection whose statements resolve as any
// other's on its store: one with no function, collation or attached database
// of its own, which may take and keep the store's resolved trees.
session_shares_caches :: #force_inline proc(session: ^Session) -> bool {
	return registry_empty(&session.registry) && len(session.attached) == 0
}

// tx_session is the session a transaction runs in: its own, or the store's
// for one begun without a connection.
tx_session :: #force_inline proc(tx: ^Tx) -> ^Session {
	return tx.session != nil ? tx.session : &tx.store.default_session
}
