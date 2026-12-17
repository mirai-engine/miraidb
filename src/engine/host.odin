package engine

import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// A Host adds the programmable layer on top of a Store: registered reducers
// (transactional procedures written in Odin) and live subscriptions.
//
// Reducers run inside one transaction: either every change they make commits or
// none does. Subscriptions re-evaluate their query after each commit that
// touches their table and publish a row-level delta.

Reducer_Ctx :: struct {
	tx:     ^Tx,
	host:   ^Host,
	now_us: i64,
	// result is what the reducer returns to its caller. It is recorded with the
	// request, so a retry answers with the same value instead of running again.
	// The handler sets it, and the slice must live as long as the transaction
	// does: allocate it from `ctx.tx.alloc`, never as a literal in the handler.
	result: []Value,
}

// Reducer_Def is a registered reducer: what it is called, the parameter types a
// call is coerced to, and the handler that runs inside the transaction.
Reducer_Def :: struct {
	name:    string,
	params:  []Column_Type,
	handler: proc(ctx: ^Reducer_Ctx, args: []Value) -> Error,
}

// Subscription_Update is one row-level delta. Inserts and deletes are owned by
// the host and only valid during the callback.
Subscription_Update :: struct {
	subscription_id: u64,
	// query indexes the SELECT inside a subscription set.
	query:           int,
	table:           string,
	inserts:         [][]Value,
	deletes:         [][]Value,
	// closed says the subscription ended, for `reason`: its subscriber may no
	// longer read one of its tables, or a row policy on one changed (DE-54).
	// It carries no rows, and no update for the subscription follows.
	closed:          bool,
	reason:          string,
}

Subscription_Query :: struct {
	query:       Query,
	table:       string,
	join_tables: []string,
	rows:        map[string][]Value,
	// row_keys maps the stored row id of each cached row to its output key, so a
	// commit can turn a row operation into the matching delta.
	row_keys:    map[Row_Id]string,
	// join marks a query over more than one table. Its keys live in join_arena,
	// which owns them until the subscription is dropped, so moving a tuple never
	// frees anything on its own.
	join:           bool,
	join_ready:     bool,
	join_arena:     virtual.Arena,
	join_allocator: mem.Allocator,
	// join_tuples is the tuple index: one entry per combination of source rows
	// that contributes to the cached set, keyed by the concatenation of their
	// row ids. join_by_row finds the tuples that a stored row takes part in, and
	// join_counts tracks how many tuples project to the same output row.
	join_tuples:    map[string]Join_Tuple,
	join_by_row:    map[Source_Row][dynamic]string,
	join_counts:    map[string]int,
	// join_probes holds, for every source after the first, the equality that
	// binds it to the sources before it (or column = -1 when there is none), and
	// join_index is that equality as a hash of the source's rows, so a commit
	// probes the matches instead of walking the table. join_keys remembers the
	// key of every indexed row, so an update or a delete can take it back out.
	// join_order is the order the walk visits the sources, as positions in the
	// written order, chosen once when the subscription is indexed. It is kept
	// because the tuple index is keyed by source positions: a different order later
	// would file the same tuple under a different key.
	join_order:     []int,
	join_probes:    []Join_Probe,
	join_reverse:   []Join_Probe,
	join_index:     []map[string][dynamic]Row_Id,
	join_keys:      map[Source_Row]string,
	// agg marks a grouped query over one table (or one aggregate over all of
	// it). Its state is one entry per group with the rows that feed it and the
	// row last published, so a commit recomputes only the groups it touches. A
	// query without GROUP BY has one group, "", which an empty set keeps: its
	// row is the aggregates of no rows, as a fresh evaluation answers.
	agg:         bool,
	agg_ready:   bool,
	agg_groups:  map[string]Agg_Group,
	agg_by_row:  map[Row_Id]string,
	// agg_delta marks a query whose groups keep running values of their
	// aggregates (Agg_Group.delta), so a commit adds and takes out the rows it
	// changed instead of reading the group (host_agg_delta_shape): each one of
	// agg_calls is a projection of its own, of kind agg_kinds. agg_plain marks
	// a projection that also reads a column outside an aggregate, which the
	// group's first row (by id) answers.
	agg_delta:   bool,
	agg_plain:   bool,
	agg_calls:   []Call_Expr,
	agg_kinds:   []Agg_Delta_Kind,
}

// Agg_Group is one group of an aggregate subscription: the base rows that feed
// it and the row that was last published for it. With agg_delta it also keeps
// the running value of each aggregate (`delta`), which `exact` says still is
// the one a fresh evaluation gives; `first` is its row with the lowest id,
// while `first_known`.
Agg_Group :: struct {
	rows:        map[Row_Id]struct{},
	published:   []Value,
	found:       bool,
	delta:       []Agg_Delta,
	exact:       bool,
	first:       Row_Id,
	first_known: bool,
}

// Agg_Delta_Kind is an aggregate a group keeps as a running value.
Agg_Delta_Kind :: enum u8 {
	Count,
	Sum,
	Total,
	Avg,
	Min,
	Max,
}

@(private)
AGG_DELTA_NAMES := [Agg_Delta_Kind]string {
	.Count = "count",
	.Sum   = "sum",
	.Total = "total",
	.Avg   = "avg",
	.Min   = "min",
	.Max   = "max",
}

// AGG_DELTA_EXACT bounds the integers a running sum holds: while their
// magnitudes add up to no more than 2^53, no order of adding them leaves 64
// bits and every partial sum is exact as a REAL, so the running sum is the one
// a fresh evaluation adds up (sum_int, or total's sum_float).
AGG_DELTA_EXACT :: u64(1) << 53

// Agg_Delta is the running value of one aggregate of a group: how many values
// it counted, their sum and the sum of their magnitudes, or the extreme.
Agg_Delta :: struct {
	seen:      int,
	sum:       i64,
	magnitude: u64,
	best:      Value,
}

// Source_Row names a stored row inside one source of a join query. Row ids are
// only unique inside their table, so the source index is part of the key.
Source_Row :: struct {
	source: int,
	id:     Row_Id,
}

// Join_Probe is how one source of a join subscription is found from the sources
// bound before it: `left` evaluates to a value from those sources, and `column`
// is the source column its rows are indexed by. A probe exists only when the ON
// clause compares two plain columns of the same type, because the key is a
// typed encoding of the value.
Join_Probe :: struct {
	left:   ^Expr,
	column: int,
	// other is the source `left` reads. A probe whose other source is bound --
	// the sources before this one, or the source the commit changed -- can be
	// used; any other is skipped.
	other:  int,
}

// Join_Tuple is one combination of source rows in a join subscription. `ids`
// holds one row id per source in query order and `output` is the key of the row
// it projects to.
Join_Tuple :: struct {
	ids:    []Row_Id,
	output: string,
}

HOST_MAX_CLIENTS :: 64

// Transport caps: what one connection may send. They are deliberately small and
// configurable; exceeding one is a clean rejection, never a crash.
HOST_MAX_REQUEST_BYTES :: 1 << 20
HOST_MAX_HEADER_BYTES :: 16 * 1024
HOST_MAX_FRAME_BYTES :: 1 << 20

// Client is one live connection in the host registry.
Client :: struct {
	owner:        u64,
	connected_us: i64,
	requests:     u64,
	bytes_out:    u64,
	// queue is the bytes waiting in the outbox, dropped counts the messages the
	// policy discarded, and drop asks the transport to close the connection.
	queue:   u64,
	dropped: u64,
	drop:    bool,
	// session is this connection's (A5): who it authenticated as and its SET
	// variables. Each request runs in it, so two clients never share the
	// identity the policies see. On the heap: the registry holds clients by
	// value.
	session: ^Session,
}

Subscription :: struct {
	id:      u64,
	owner:   u64,
	queries: []Subscription_Query,
}

Host :: struct {
	store:                ^Store,
	// session is the connection whose request runs now (A5): the transport
	// sets it around a request, under the statement lock it already takes, and
	// host_session answers it, or the store's own when no request runs.
	session:              ^Session,
	// writer_wait is what each connection's session waits with while another
	// connection's transaction holds the store's writer (Session.writer_wait):
	// the server's gives up after a while, so a connection idle in a
	// transaction holds up the other writers, never the server (AUDIT-14 C-4).
	writer_wait:          proc(ctx: rawptr, count: int, started: time.Tick) -> bool,
	writer_wait_ctx:      rawptr,
	reducers:             map[string]Reducer_Def,
	modules:              map[string]Module,
	// remote_modules are the modules that run in another process, keyed by name.
	remote_modules:       map[string]Remote_Module,
	// remote_conns keeps one open socket per module: a call is a write and a
	// read, not a connect. A broken socket is dropped and the call redials once.
	remote_conns:         map[string]Remote_Conn,
	remote_mutex:         sync.Mutex,
	procedures:           map[string]Procedure_Def,
	subscriptions:        [dynamic]^Subscription,
	next_subscription_id: u64,
	// max_work_units is the per-call budget: a reducer that reads or writes more
	// rows than this is rolled back instead of committed. Zero means unlimited.
	max_work_units:       u64,
	// work_units_last is what the previous call spent, so a caller can size the
	// budget from evidence instead of guessing.
	work_units_last:      u64,
	// next_request_id numbers outgoing module calls, so each one executes once.
	next_request_id:      u64,
	// incremental_updates counts the deltas applied row by row instead of by
	// re-evaluating the query.
	incremental_updates:  u64,
	// agg_group_reads counts the groups of an aggregate subscription read from
	// their rows (host_agg_recompute), where their running values could not
	// follow a commit.
	agg_group_reads:      u64,
	// join_rows_walked counts the candidate rows the incremental join path
	// visited. It is diagnostic: a test proves a commit costs the matches.
	join_rows_walked:     u64,
	now_us:               i64,
	// token_counter keeps issued tokens distinct within one process.
	token_counter:        u64,
	// procedure_logs holds the messages of the last procedure call.
	procedure_logs:       []string,
	// Counters for the metrics endpoint.
	metric_requests:      u64,
	metric_errors:        u64,
	// Live connection registry (F9). The registry is read and written by the
	// transport's threads, so every access takes clients_mutex: a connection is
	// registered by the thread that accepted it and its counters are bumped by
	// the thread that runs a statement for it.
	clients:              map[u64]Client,
	clients_mutex:        sync.Mutex,
	max_clients:          int,
	// module_memory_limit and module_row_limit bound one module call.
	module_memory_limit:  int,
	module_row_limit:     u64,
	// client_queue_budget caps the outbound bytes waiting for one client. Zero
	// means unbounded. Overflow discards the message and closes the connection.
	client_queue_budget:  u64,
	// max_request_bytes, max_header_bytes and max_frame_bytes are the transport
	// caps enforced by the HTTP and WebSocket layers. Zero disables one.
	max_request_bytes:    int,
	max_header_bytes:     int,
	max_frame_bytes:      int,
	on_update:            proc(ctx: rawptr, update: ^Subscription_Update),
	on_update_ctx:        rawptr,
}

host_init :: proc(store: ^Store) -> ^Host {
	host := new(Host)
	host.store = store
	store.host = host
	host.reducers = make(map[string]Reducer_Def)
	host.subscriptions = make([dynamic]^Subscription)
	host.procedures = make(map[string]Procedure_Def)
	host.next_subscription_id = 1
	// Outgoing calls are numbered from the clock, so a restarted host cannot reuse
	// an id that the module still remembers as an acknowledged call.
	host.next_request_id = u64(time.time_to_unix_nano(time.now()))
	if host.next_request_id == 0 do host.next_request_id = 1
	store.on_commit = host_on_commit
	store.on_commit_ctx = host
	host.modules = make(map[string]Module)
	host.remote_modules = make(map[string]Remote_Module)
	host.remote_conns = make(map[string]Remote_Conn)
	host.clients = make(map[u64]Client)
	host.max_clients = HOST_MAX_CLIENTS
	host.max_request_bytes = HOST_MAX_REQUEST_BYTES
	host.max_header_bytes = HOST_MAX_HEADER_BYTES
	host.max_frame_bytes = HOST_MAX_FRAME_BYTES
	host.module_memory_limit = MODULE_DEFAULT_MEMORY
	if meta_err := host_ensure_meta(host); meta_err.kind != .None {
		// The host can still serve, but the catalog is missing; keep the reason.
		store_note_error(host.store, meta_err)
	}
	// Extensions are processes: registering them opens nothing yet, so a database
	// with an extension that is down still starts.
	error_drop(host_replay_extensions(host))
	// Setup writes through the SQL path; those are not user changes, so the
	// counters changes()/total_changes() report start clean.
	store.default_session.last_changes = 0
	store.default_session.last_row_id = 0
	store.default_session.total_changes = 0
	return host
}

host_destroy :: proc(host: ^Host) {
	if host == nil do return
	if host.store != nil {
		host.store.host = nil
		host.store.on_commit = nil
		host.store.on_commit_ctx = nil
	}
	for _, reducer in host.reducers {
		delete(reducer.name)
		delete(reducer.params)
	}
	delete(host.reducers)
	for _, procedure in host.procedures {
		delete(procedure.name)
		delete(procedure.params)
	}
	delete(host.procedures)
	for subscription in host.subscriptions {
		free_subscription_queries(subscription.queries)
		delete(subscription.queries)
		free(subscription)
	}
	delete(host.subscriptions)
	// The module table, the connection registry and the last procedure's
	// messages are the host's too: a host that registered a module, took a
	// client or ran a procedure left each one behind.
	delete(host.modules)
	for _, client in host.clients {
		if client.session == nil do continue
		session_destroy(client.session)
		free(client.session)
	}
	delete(host.clients)
	host_clear_procedure_logs(host)
	host_remote_conns_close(host)
	host_remote_modules_destroy(host)
	free(host)
}

host_register :: proc(
	host: ^Host,
	name: string,
	params: []Column_Type,
	handler: proc(ctx: ^Reducer_Ctx, args: []Value) -> Error,
) -> Error {
	catalog_scope()
	if len(name) == 0 {
		return errf(.Invalid_Argument, "a reducer needs a name")
	}
	if _, exists := host.reducers[name]; exists {
		return errf(.Invalid_Argument, "reducer %s is already registered", name)
	}
	host.reducers[name] = Reducer_Def {
		name    = strings.clone(name),
		params  = make([]Column_Type, len(params)),
		handler = handler,
	}
	copy(host.reducers[name].params, params)
	return host_catalog_record(host, name, "reducer", params)
}

// REDUCER_TABLE is the persisted catalog: name, kind (reducer or procedure) and
// the comma-separated parameter types. Handlers stay linked in code; the catalog
// lets restarts, clients and code generation see what the module exposes.
REDUCER_TABLE :: "_reducer"
REDUCER_SCHEMA_SQL :: `
	CREATE TABLE IF NOT EXISTS _reducer (
		name TEXT PRIMARY KEY,
		kind TEXT NOT NULL,
		params TEXT NOT NULL
	)`

@(private)
host_catalog_record :: proc(
	host: ^Host,
	name, kind: string,
	params: []Column_Type,
) -> Error {
	catalog_scope()
	result, create_err := sql_execute(host.store, REDUCER_SCHEMA_SQL)
	if create_err.kind != .None do return create_err
	sql_result_destroy(&result)
	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	for param, i in params {
		if i > 0 do strings.write_string(&builder, ",")
		strings.write_string(&builder, column_type_name(param))
	}
	encoded := strings.to_string(builder)
	existing, select_err := sql_execute_params(
		host.store,
		"SELECT 1 FROM _reducer WHERE name = ?",
		[]Value{value_string(name)},
	)
	if select_err.kind != .None do return select_err
	found := len(existing.rows) > 0
	sql_result_destroy(&existing)
	values := []Value{value_string(kind), value_string(encoded), value_string(name)}
	if found {
		discarded_7, update_err := sql_execute_params(
			host.store,
			"UPDATE _reducer SET kind = ?, params = ? WHERE name = ?",
			values,
		)
		sql_result_destroy(&discarded_7)
		return update_err
	}
	insert := []Value{value_string(name), value_string(kind), value_string(encoded)}
	discarded_8, insert_err := sql_execute_params(
		host.store,
		"INSERT INTO _reducer (name, kind, params) VALUES (?, ?, ?)",
		insert,
	)
	sql_result_destroy(&discarded_8)
	return insert_err
}

// host_call runs a reducer in a new transaction and commits it. The commit also
// publishes subscription deltas.
host_call :: proc(host: ^Host, name: string, args: []Value) -> Error {
	reducer, found := host.reducers[name]
	if !found {
		return errf(.Invalid_Argument, "no reducer named %s", name)
	}
	if len(args) != len(reducer.params) {
		return errf(
			.Invalid_Argument,
			"reducer %s takes %d arguments but %d were given",
			name,
			len(reducer.params),
			len(args),
		)
	}
	coerced := make([]Value, len(args))
	defer delete(coerced)
	for param, i in reducer.params {
		value, coerce_err := value_coerce(args[i], param)
		if coerce_err.kind != .None do return coerce_err
		coerced[i] = value
	}
	// A connection of the server waits for another one's transaction as long
	// as its session says, and then the call fails (AUDIT-14 C-4).
	tx, locked := tx_begin_write_checked(host_session(host))
	if locked.kind != .None do return locked
	ctx := Reducer_Ctx {
		tx     = tx,
		host   = host,
		now_us = host_now(host),
	}
	if call_err := reducer.handler(&ctx, coerced); call_err.kind != .None {
		tx_rollback(tx)
		return call_err
	}
	return tx_commit(tx)
}

// host_now returns the clock the host uses for reducers. Tests can replace it.
host_now :: proc(host: ^Host) -> i64 {
	if host.now_us != 0 do return host.now_us
	return time.now()._nsec / 1000
}

// --- Subscriptions ---------------------------------------------------------

// host_snapshot_destroy frees what host_subscribe_many hands back: each
// query's rows, cloned for the caller, and the lists that hold them.
host_snapshot_destroy :: proc(snapshot: [][][]Value) {
	for rows in snapshot {
		for row in rows do free_values(row)
		delete(rows)
	}
	delete(snapshot)
}

// host_rows_destroy frees the snapshot host_subscribe hands back.
host_rows_destroy :: proc(rows: [][]Value) {
	for row in rows do free_values(row)
	delete(rows)
}

// host_subscribe registers one SELECT and returns its first snapshot, which
// the caller frees with host_rows_destroy. The query must read exactly one
// table (plus optional joins).
host_subscribe :: proc(host: ^Host, sql: string) -> (id: u64, snapshot: [][]Value, err: Error) {
	snapshots: [][][]Value
	id, snapshots, err = host_subscribe_many(host, []string{sql})
	if err.kind != .None do return 0, nil, err
	snapshot = snapshots[0]
	delete(snapshots)
	return id, snapshot, ERROR_NONE
}

// host_subscribe_many registers several SELECTs under one id (the caller frees
// the snapshots with host_snapshot_destroy). Each query keeps
// its own row set and publishes its own delta, tagged with its index.
host_subscribe_many :: proc(
	host: ^Host,
	sqls: []string,
) -> (id: u64, snapshot: [][][]Value, err: Error) {
	return host_subscribe_many_owned(host, sqls, 0)
}

// host_subscribe_many_owned ties the subscription set to a connection. Owner 0
// means unowned: the caller must unsubscribe explicitly.
host_subscribe_many_owned :: proc(
	host: ^Host,
	sqls: []string,
	owner: u64,
) -> (id: u64, snapshot: [][][]Value, err: Error) {
	if len(sqls) == 0 {
		return 0, nil, errf(.Invalid_Argument, "a subscription needs at least one query")
	}
	subscription := new(Subscription)
	subscription.id = host.next_subscription_id
	subscription.owner = owner
	subscription.queries = make([]Subscription_Query, len(sqls))
	for sql, i in sqls {
		query, parse_err := sql_parse(sql)
		if parse_err.kind != .None {
			free_subscription_queries(subscription.queries[:i])
			delete(subscription.queries)
			free(subscription)
			return 0, nil, parse_err
		}
		select_stmt, is_select := query.statement.(Select_Stmt)
		if !is_select {
			query_destroy(&query)
			free_subscription_queries(subscription.queries[:i])
			delete(subscription.queries)
			free(subscription)
			return 0, nil, errf(.Sql_Not_A_Query, "a subscription needs a SELECT")
		}
		subscription.queries[i].query = query
		subscription.queries[i].table = strings.clone(select_stmt.from.name)
		if len(select_stmt.joins) > 0 {
			subscription.queries[i].join_tables = make([]string, len(select_stmt.joins))
			for join, j in select_stmt.joins {
				subscription.queries[i].join_tables[j] = strings.clone(join.table.name)
			}
		}
		entry := &subscription.queries[i]
		entry.rows = make(map[string][]Value)
		entry.row_keys = make(map[Row_Id]string)
		entry.agg = host_agg_shaped(entry)
		if len(entry.join_tables) > 0 {
			entry.join = true
			if arena_err := virtual.arena_init_growing(&entry.join_arena); arena_err != .None {
				free_subscription_queries(subscription.queries[:i + 1])
				delete(subscription.queries)
				free(subscription)
				return 0, nil, errf(.Out_Of_Memory, "cannot set up a join subscription")
			}
			entry.join_allocator = arena_allocator_guarded(&entry.join_arena)
			entry.join_tuples = make(map[string]Join_Tuple)
			entry.join_by_row = make(map[Source_Row][dynamic]string)
			entry.join_counts = make(map[string]int)
		}
	}
	host.next_subscription_id += 1
	append(&host.subscriptions, subscription)

	snapshot = make([][][]Value, len(subscription.queries))
	for _, i in subscription.queries {
		rows, ids, eval_err := host_evaluate(host, subscription, i)
		if eval_err.kind != .None {
			// A query refused (a SELECT not granted, say) takes the snapshot
			// built so far with it.
			host_snapshot_destroy(snapshot)
			host_unsubscribe(host, subscription.id)
			return 0, nil, eval_err
		}
		rows_out := make([][]Value, len(rows))
		for row, r in rows {
			rows_out[r] = value_row_clone(row)
			entry := &subscription.queries[i]
			key := encode_output_key_alloc(row, entry_key_alloc(entry))
			if r < len(ids) && ids[r] != NO_ROW_ID {
				entry.row_keys[ids[r]] = strings.clone(key)
			}
			if cached, exists := entry.rows[key]; exists {
				// Two equal rows are one entry: the second replaced the first,
				// which was lost with its key.
				free_values(cached)
				entry.rows[key] = row
				if !entry.join do delete(key)
			} else {
				entry.rows[key] = row
			}
		}
		// The rows went to the entry; the array that held them is the query's.
		delete(rows)
		delete(ids)
		snapshot[i] = rows_out
		if subscription.queries[i].join {
			if !host_join_prepare(host, &subscription.queries[i]) {
				host_unsubscribe(host, subscription.id)
				return 0, nil, errf(.Internal, "cannot index a join subscription")
			}
		} else if subscription.queries[i].agg {
			if !host_agg_prepare(host, &subscription.queries[i]) {
				host_unsubscribe(host, subscription.id)
				return 0, nil, errf(.Internal, "cannot index an aggregate subscription")
			}
		}
	}
	return subscription.id, snapshot, ERROR_NONE
}

// host_drop_owned removes every subscription created by one connection and
// reports how many it dropped. Owner 0 (unowned) is never touched.
host_drop_owned :: proc(host: ^Host, owner: u64) -> int {
	if owner == 0 do return 0
	dropped := 0
	for i := len(host.subscriptions) - 1; i >= 0; i -= 1 {
		subscription := host.subscriptions[i]
		if subscription.owner != owner do continue
		free_subscription_queries(subscription.queries)
		delete(subscription.queries)
		free(subscription)
		ordered_remove_slice(&host.subscriptions, i)
		dropped += 1
	}
	return dropped
}

host_unsubscribe :: proc(host: ^Host, id: u64) -> bool {
	for subscription in host.subscriptions {
		if subscription.id != id do continue
		return host_unsubscribe_owned(host, id, subscription.owner)
	}
	return false
}

// host_unsubscribe_owned drops a subscription only when `owner` made it, and
// says whether it did.
host_unsubscribe_owned :: proc(host: ^Host, id: u64, owner: u64) -> bool {
	for subscription, i in host.subscriptions {
		if subscription.id != id do continue
		if subscription.owner != owner do return false
		free_subscription_queries(subscription.queries)
		delete(subscription.queries)
		free(subscription)
		ordered_remove_slice(&host.subscriptions, i)
		return true
	}
	return false
}

@(private)
free_subscription_queries :: proc(queries: []Subscription_Query) {
	for &entry in queries {
		for key, row in entry.rows {
			free_values(row)
			// A join keeps its row keys in its arena, destroyed below.
			if !entry.join do delete(key)
		}
		delete(entry.rows)
		if entry.join {
			// The row keys and the tuple index are arena allocations: they go away
			// together, and freeing them one by one would be a double free. The walk
			// order is not, because it is chosen before the arena is reset.
			virtual.arena_destroy(&entry.join_arena)
			delete(entry.join_order)
			delete(entry.join_tuples)
			delete(entry.join_by_row)
			delete(entry.join_counts)
			delete(entry.join_keys)
		}
		if entry.agg do host_agg_state_free(&entry)
		for _, key in entry.row_keys do delete(key)
		delete(entry.row_keys)
		query_destroy(&entry.query)
		delete(entry.table)
		for name in entry.join_tables do delete(name)
		delete(entry.join_tables)
	}
}

// host_agg_state_free frees a grouped subscription's state: each group's key,
// published row and row set, and the key each row was filed under. Resetting
// it kept the keys and the row sets of every group.
@(private)
host_agg_state_free :: proc(entry: ^Subscription_Query) {
	for key, &group in entry.agg_groups {
		free_values(group.published)
		delete(group.rows)
		host_agg_delta_free(&group)
		delete(key)
	}
	delete(entry.agg_groups)
	for _, key in entry.agg_by_row do delete(key)
	delete(entry.agg_by_row)
	delete(entry.agg_calls)
	delete(entry.agg_kinds)
	entry.agg_calls = nil
	entry.agg_kinds = nil
	entry.agg_delta = false
	entry.agg_plain = false
}

// entry_key_alloc is the allocator that owns the keys of a query's row cache.
@(private)
entry_key_alloc :: proc(entry: ^Subscription_Query) -> mem.Allocator {
	if entry.join do return entry.join_allocator
	return context.allocator
}

// --- Incremental joins ------------------------------------------------------

// host_join_key concatenates the row ids of a tuple into one map key.
@(private)
host_join_key :: proc(ids: []Row_Id, alloc: mem.Allocator) -> string {
	bytes := make([]u8, len(ids) * 8, alloc)
	for id, index in ids {
		value := u64(id)
		for shift in 0 ..< 8 {
			bytes[index * 8 + shift] = u8(value >> u64(56 - shift * 8))
		}
	}
	return string(bytes)
}

// host_join_columns resolves an expression to the source and column it names. It
// accepts only a plain column reference, qualified by alias or table name, or
// unqualified when exactly one source has that column.
@(private)
host_join_columns :: proc(
	expr: ^Expr,
	tables: []^Table,
	aliases: []string,
) -> (
	source: int,
	column: int,
	ok: bool,
) {
	if expr == nil do return 0, 0, false
	reference, is_column := expr^.(Column_Expr)
	if !is_column do return 0, 0, false
	if len(reference.table) > 0 {
		for table, i in tables {
			alias := aliases[i]
			if !strings.equal_fold(alias, reference.table) &&
			   !strings.equal_fold(table.schema.name, reference.table) {
				continue
			}
			index, found := schema_column_index(&table.schema, reference.name)
			if !found do return 0, 0, false
			return i, index, true
		}
		return 0, 0, false
	}
	seen := -1
	seen_column := 0
	for table, i in tables {
		index, found := schema_column_index(&table.schema, reference.name)
		if !found do continue
		// An unqualified name that two sources have cannot be resolved here.
		if seen >= 0 do return 0, 0, false
		seen = i
		seen_column = index
	}
	if seen < 0 do return 0, 0, false
	return seen, seen_column, true
}

// host_join_keyed reports whether a column type can index a join equality. The
// key is the typed encoding of a value, so the two sides must agree on the type,
// and floats are left out because a key distinguishes -0.0 from 0.0 while `=`
// does not.
@(private)
host_join_keyed :: proc(t: Column_Type) -> bool {
	switch t.kind {
	case .Bool, .Int, .Uint, .String, .Bytes, .Timestamp, .Uuid, .Duration, .Identity, .Connection, .Decimal:
		return true
	case .Float, .Unit, .Option, .Result, .Array, .Product, .Any:
		return false
	}
	return false
}

// host_join_plan_on reads the equality terms of one ON clause and records, for
// both sources it names, how the other one finds them.
@(private)
host_join_plan_on :: proc(
	entry: ^Subscription_Query,
	on: ^Expr,
	tables: []^Table,
	aliases: []string,
	level: int,
) {
	if on == nil do return
	binary, is_binary := on^.(Binary_Expr)
	if !is_binary do return
	if binary.op == .And {
		host_join_plan_on(entry, binary.left, tables, aliases, level)
		host_join_plan_on(entry, binary.right, tables, aliases, level)
		return
	}
	if binary.op != .Eq do return
	left_source, left_column, left_ok := host_join_columns(binary.left, tables, aliases)
	right_source, right_column, right_ok := host_join_columns(binary.right, tables, aliases)
	if !left_ok || !right_ok || left_source == right_source do return
	left_type := tables[left_source].schema.columns[left_column].type
	right_type := tables[right_source].schema.columns[right_column].type
	if !host_join_keyed(left_type) do return
	if left_type.kind != right_type.kind || left_type.width != right_type.width do return
	// The later source is the one the walk reaches second, so it is probed from
	// the values of the earlier ones; the earlier source is probed from the
	// changed row when the commit touched the later one.
	later := max(left_source, right_source)
	earlier := min(left_source, right_source)
	later_column := left_source == later ? left_column : right_column
	earlier_column := left_source == earlier ? left_column : right_column
	later_expr := left_source == later ? binary.left : binary.right
	earlier_expr := left_source == earlier ? binary.left : binary.right
	if entry.join_probes[later].column < 0 {
		entry.join_probes[later] = Join_Probe{left = earlier_expr, column = later_column, other = earlier}
	}
	// The reverse probe only helps when it indexes the same column, because a
	// source keeps one index.
	if entry.join_reverse[earlier].column < 0 {
		indexed := host_join_index_column(entry, earlier)
		if indexed < 0 || indexed == earlier_column {
			entry.join_reverse[earlier] = Join_Probe{
				left   = later_expr,
				column = earlier_column,
				other  = later,
			}
		}
	}
	_ = level
}

// host_join_index_column is the column a source is indexed by, or -1 when no
// equality names one.
@(private)
host_join_index_column :: proc(entry: ^Subscription_Query, level: int) -> int {
	if level < 0 || level >= len(entry.join_probes) do return -1
	if entry.join_probes[level].column >= 0 do return entry.join_probes[level].column
	if level < len(entry.join_reverse) do return entry.join_reverse[level].column
	return -1
}

// host_join_plan_probes decides how each source is found and allocates the index
// that holds its rows.
@(private)
host_join_plan_probes :: proc(
	entry: ^Subscription_Query,
	stmt: Select_Stmt,
	tables: []^Table,
	aliases: []string,
) {
	count := len(tables)
	entry.join_probes = make([]Join_Probe, count, entry.join_allocator)
	entry.join_reverse = make([]Join_Probe, count, entry.join_allocator)
	entry.join_index = make([]map[string][dynamic]Row_Id, count, entry.join_allocator)
	for level in 0 ..< count {
		entry.join_probes[level] = Join_Probe{column = -1, other = -1}
		entry.join_reverse[level] = Join_Probe{column = -1, other = -1}
	}
	// Every ON is read, not only the one written for a position: the sources may
	// run in another order than the one they were written in.
	for join in stmt.joins {
		host_join_plan_on(entry, join.on, tables, aliases, 0)
	}
	for level in 0 ..< count {
		if host_join_index_column(entry, level) < 0 do continue
		// In the arena with its buckets: in the heap each rebuild lost the map.
		entry.join_index[level] = make(map[string][dynamic]Row_Id, entry.join_allocator)
	}
}

// host_join_index_add files one row under its key. The bucket lives in the
// subscription's arena, so it is released with the subscription.
@(private)
host_join_index_add :: proc(
	entry: ^Subscription_Query,
	source: int,
	id: Row_Id,
	values: []Value,
) {
	column := host_join_index_column(entry, source)
	if column < 0 || column >= len(values) do return
	value := values[column]
	if value.kind == .Null do return
	previous := context.allocator
	context.allocator = entry.join_allocator
	defer context.allocator = previous
	key := encode_output_key_alloc([]Value{value}, entry.join_allocator)
	bucket := entry.join_index[source][key]
	append(&bucket, id)
	entry.join_index[source][key] = bucket
	entry.join_keys[Source_Row{source = source, id = id}] = key
}

// host_join_index_remove takes a row back out of the index, using the key it was
// filed under. The bucket is rebuilt in the arena; the old one is released with
// the subscription.
@(private)
host_join_index_remove :: proc(entry: ^Subscription_Query, source: int, id: Row_Id) {
	row := Source_Row{source = source, id = id}
	key, had := entry.join_keys[row]
	if !had do return
	delete_key(&entry.join_keys, row)
	if source < 0 || source >= len(entry.join_index) do return
	bucket, found := entry.join_index[source][key]
	if !found do return
	kept := make([dynamic]Row_Id, 0, len(bucket), entry.join_allocator)
	for other in bucket {
		if other != id do append(&kept, other)
	}
	if len(kept) == 0 {
		delete_key(&entry.join_index[source], key)
		return
	}
	entry.join_index[source][key] = kept
}

// host_join_index_build files every live row of every probed source.
@(private)
host_join_index_build :: proc(entry: ^Subscription_Query, tables: []^Table) {
	for level in 0 ..< len(tables) {
		// A source with no equality of its own keeps no index.
		if host_join_index_column(entry, level) < 0 do continue
		row_rows := rows_iter(&tables[level].rows)
		for row in rows_next(&row_rows) {
			if row.deleted_seq != 0 do continue
			host_join_index_add(entry, level, row.id, row.values)
		}
	}
}

// host_join_index_row records that a row takes part in a tuple.
@(private)
host_join_index_row :: proc(
	entry: ^Subscription_Query,
	source: int,
	id: Row_Id,
	key: string,
) {
	// The per-row list grows inside the arena, so it is released with the
	// subscription instead of element by element.
	previous := context.allocator
	context.allocator = entry.join_allocator
	row := Source_Row{source = source, id = id}
	list := entry.join_by_row[row]
	append(&list, key)
	entry.join_by_row[row] = list
	context.allocator = previous
}

// host_join_remove_row drops every tuple a stored row takes part in. It is the
// whole delete path: the cached row goes away only when the last tuple that
// projected to it is gone, so two combinations with the same output keep one
// row in the cache.
@(private)
host_join_remove_row :: proc(
	entry: ^Subscription_Query,
	source: int,
	id: Row_Id,
	deletes: ^[dynamic][]Value,
) {
	row := Source_Row{source = source, id = id}
	keys, had := entry.join_by_row[row]
	if !had do return
	for key in keys {
		tuple, exists := entry.join_tuples[key]
		if !exists do continue
		count := entry.join_counts[tuple.output]
		if count <= 1 {
			delete_key(&entry.join_counts, tuple.output)
			if cached, present := entry.rows[tuple.output]; present {
				if deletes != nil do append(deletes, value_row_clone(cached))
				free_values(cached)
				delete_key(&entry.rows, tuple.output)
			}
		} else {
			entry.join_counts[tuple.output] = count - 1
		}
		delete_key(&entry.join_tuples, key)
	}
	delete_key(&entry.join_by_row, row)
}

// host_join_add records one tuple and, when it is the first to project to its
// output row, publishes the insert.
@(private)
host_join_add :: proc(
	entry: ^Subscription_Query,
	sources: []Source,
	projected: []Value,
	inserts: ^[dynamic][]Value,
) {
	ids := make([]Row_Id, len(sources), entry.join_allocator)
	for source, i in sources do ids[i] = source.row.id
	key := host_join_key(ids, entry.join_allocator)
	if _, seen := entry.join_tuples[key]; seen {
		// The same tuple cannot be recorded twice; drop the fresh copy.
		free_values(projected)
		return
	}
	output := encode_output_key_alloc(projected, entry.join_allocator)
	entry.join_tuples[key] = Join_Tuple{ids = ids, output = output}
	for id, source in ids do host_join_index_row(entry, source, id, key)
	count := entry.join_counts[output]
	entry.join_counts[output] = count + 1
	if count > 0 {
		free_values(projected)
		return
	}
	entry.rows[output] = projected
	if inserts != nil do append(inserts, value_row_clone(projected))
}

// host_project_sources evaluates the WHERE and the projection of a query over an
// already bound combination of sources. The result is owned by the caller.
@(private)
host_project_sources :: proc(
	tx: ^Tx,
	stmt: Select_Stmt,
	expanded: []^Expr,
	sources: []Source,
) -> (values: []Value, matched: bool, err: Error) {
	ctx := eval_context(Eval_Ctx {
		tx     = tx,
	})
	ctx.sources = sources
	if stmt.where_clause != nil {
		value, eval_err := eval_expr(&ctx, stmt.where_clause)
		if eval_err.kind != .None do return nil, false, eval_err
		if !value_is_truthy(value) do return nil, false, ERROR_NONE
	}
	out := make([]Value, len(expanded))
	for expr, i in expanded {
		value, eval_err := eval_expr(&ctx, expr)
		if eval_err.kind != .None {
			free_values(out[:i])
			return nil, false, eval_err
		}
		out[i] = value_clone(value, context.allocator)
	}
	return out, true, ERROR_NONE
}

// Join_Walk carries the state of one enumeration of joined rows.
@(private)
Join_Walk :: struct {
	entry:    ^Subscription_Query,
	tx:       ^Tx,
	stmt:     Select_Stmt,
	expanded: []^Expr,
	tables:   []^Table,
	aliases:  []string,
	sources:  []Source,
	// walked counts the candidate rows this walk visited. The engine keeps it so
	// a test can prove a commit costs the matches and not the table.
	walked:   ^u64,
	// fixed is the source that holds the row the commit changed, or -1 when the
	// enumeration walks every table (the rebuild).
	fixed:    int,
	fixed_id: Row_Id,
	inserts:  ^[dynamic][]Value,
}

// host_join_walk enumerates one combination of source rows at a time, fixing the
// changed row when the commit asked for it.
@(private)
host_join_walk :: proc(walk: ^Join_Walk, level: int) -> bool {
	if level == len(walk.tables) {
		return host_join_emit(walk)
	}
	table := walk.tables[level]
	alias := walk.aliases[level]
	if level == walk.fixed {
		row, exists := table_memory_row(table, walk.fixed_id)
		if !exists || row.deleted_seq != 0 do return true
		walk.sources[level] = Source{table = table, row = row, alias = alias}
		return host_join_walk(walk, level + 1)
	}
	if probe, has := host_join_level_probe(walk, level); has {
		return host_join_walk_probe(walk, level, probe)
	}
	// The table cannot move under this transaction: a commit that has to change
	// a table a reader holds copies it first, so walking the live rows is stable
	// and costs no copy of its own.
	row_rows := rows_iter(&table.rows)
	for row in rows_next(&row_rows) {
		if row.deleted_seq != 0 do continue
		if session_cancelled(tx_session(walk.tx)) do return false
		walk.sources[level] = Source{table = table, row = row^, alias = alias}
		if walk.walked != nil do walk.walked^ += 1
		if !host_join_walk(walk, level + 1) do return false
	}
	return true
}

// host_join_level_probe returns a probe for one source when the source its left
// side reads is already bound: the sources before it, or the row the commit
// changed. Otherwise the rows have to be walked.
@(private)
host_join_level_probe :: proc(walk: ^Join_Walk, level: int) -> (Join_Probe, bool) {
	entry := walk.entry
	if level < len(entry.join_probes) {
		probe := entry.join_probes[level]
		if probe.column >= 0 && probe.other >= 0 && walk.sources[probe.other].table != nil {
			return probe, true
		}
	}
	if level < len(entry.join_reverse) {
		probe := entry.join_reverse[level]
		if probe.column >= 0 && probe.other >= 0 && walk.sources[probe.other].table != nil {
			return probe, true
		}
	}
	return {}, false
}

// host_join_walk_probe finds the rows of one source that match the sources bound
// before it. It evaluates the left side against the bound rows, so an ON clause
// like `a.id = b.author_id` costs the rows the key names, not the table.
@(private)
host_join_walk_probe :: proc(walk: ^Join_Walk, level: int, probe: Join_Probe) -> bool {
	table := walk.tables[level]
	ctx := eval_context(Eval_Ctx {
		tx     = walk.tx,
	})
	ctx.sources = walk.sources
	value, eval_err := eval_expr(&ctx, probe.left)
	if eval_err.kind != .None {
		error_free(&eval_err)
		return false
	}
	// NULL never equals anything, so it matches no row.
	if value.kind == .Null do return true
	key := encode_output_key_alloc([]Value{value}, context.allocator)
	defer delete(key)
	bucket, found := walk.entry.join_index[level][key]
	if !found do return true
	for id in bucket {
		row, exists := table_memory_row(table, id)
		if !exists || row.deleted_seq != 0 do continue
		if session_cancelled(tx_session(walk.tx)) do return false
		walk.sources[level] = Source{table = table, row = row, alias = walk.aliases[level]}
		if walk.walked != nil do walk.walked^ += 1
		if !host_join_walk(walk, level + 1) do return false
	}
	return true
}

// host_join_emit tests the join conditions over a bound combination and records
// it when it matches the WHERE and the projection.
@(private)
host_join_emit :: proc(walk: ^Join_Walk) -> bool {
	ctx := eval_context(Eval_Ctx {
		tx     = walk.tx,
	})
	ctx.sources = walk.sources
	for join in walk.stmt.joins {
		if join.on == nil do continue
		value, eval_err := eval_expr(&ctx, join.on)
		if eval_err.kind != .None {
			error_free(&eval_err)
			return false
		}
		if !value_is_truthy(value) do return true
	}
	projected, matched, eval_err := host_project_sources(
		walk.tx,
		walk.stmt,
		walk.expanded,
		walk.sources,
	)
	if eval_err.kind != .None do return false
	if !matched do return true
	host_join_add(walk.entry, walk.sources, projected, walk.inserts)
	return true
}

// --- Incremental aggregates -------------------------------------------------

// host_agg_shaped reports whether a query has the aggregate shape the group
// table handles: one table, optional grouping, no HAVING, ordering or limits.
@(private)
host_agg_shaped :: proc(entry: ^Subscription_Query) -> bool {
	stmt, ok := entry.query.statement.(Select_Stmt)
	if !ok || len(entry.join_tables) > 0 || len(stmt.joins) > 0 do return false
	if stmt.having != nil || (stmt.is_distinct || len(stmt.distinct_on) > 0) do return false
	if len(stmt.order_by) > 0 || stmt.limit != nil || stmt.offset != nil do return false
	if len(stmt.compound) > 0 do return false
	for item in stmt.projections {
		if item.expr == nil do continue
		if _, is_window := item.expr^.(Window_Expr); is_window do return false
	}
	if len(stmt.group_by) == 0 {
		// Without GROUP BY it is only an aggregate if some projection is one.
		for item in stmt.projections {
			if item.expr != nil && expr_is_aggregate(item.expr) do return true
		}
		return false
	}
	return true
}

// host_agg_key evaluates the GROUP BY expressions over one bound row. An empty
// grouping (the whole table) has the empty key.
@(private)
host_agg_key :: proc(tx: ^Tx, stmt: Select_Stmt, source: Source) -> (key: string, ok: bool) {
	if len(stmt.group_by) == 0 do return "", true
	ctx := eval_context(Eval_Ctx {
		tx     = tx,
	})
	ctx.sources = []Source{source}
	w: Byte_Writer
	bw_init(&w)
	defer bw_destroy(&w)
	for expr in stmt.group_by {
		value, eval_err := eval_expr(&ctx, expr)
		if eval_err.kind != .None {
			error_free(&eval_err)
			return "", false
		}
		value_encode_key(&w, value)
	}
	return strings.clone(string(bw_bytes(&w))), true
}

// host_agg_matches applies the WHERE of the query to one bound row.
@(private)
host_agg_matches :: proc(tx: ^Tx, stmt: Select_Stmt, source: Source) -> bool {
	if stmt.where_clause == nil do return true
	ctx := eval_context(Eval_Ctx {
		tx     = tx,
	})
	ctx.sources = []Source{source}
	value, eval_err := eval_expr(&ctx, stmt.where_clause)
	if eval_err.kind != .None {
		error_free(&eval_err)
		return false
	}
	return value_is_truthy(value)
}

// host_agg_values evaluates the projection of a group. `group` holds one source
// slice per row, exactly like the executor builds it.
@(private)
host_agg_values :: proc(
	tx: ^Tx,
	stmt: Select_Stmt,
	expanded: []^Expr,
	group: [][]Source,
) -> (values: []Value, ok: bool) {
	ctx := eval_context(Eval_Ctx {
		tx     = tx,
	})
	ctx.group = group
	ctx.grouped = true
	if len(group) > 0 do ctx.sources = group[0]
	out := make([]Value, len(expanded))
	for expr, i in expanded {
		value, eval_err := eval_expr(&ctx, expr)
		if eval_err.kind != .None {
			free_values(out[:i])
			for item in group do delete(item)
			return nil, false
		}
		out[i] = value_clone(value, context.allocator)
	}
	for item in group do delete(item)
	return out, true
}

// host_agg_group_sources binds the rows a group names, skipping the ones the
// read transaction cannot see (a row a commit just deleted). A table that uses
// the page store is read through the transaction (host_agg_row): a memory row
// lookup found none of its rows, and its groups emptied.
@(private)
host_agg_group_sources :: proc(
	tx: ^Tx,
	stmt: Select_Stmt,
	base: ^Table,
	ids: []Row_Id,
) -> [][]Source {
	group := make([dynamic][]Source, 0, len(ids))
	for id in ids {
		row, exists := host_agg_row(tx, stmt, base, id)
		if !exists do continue
		one := make([]Source, 1)
		one[0] = Source{table = base, row = row, alias = stmt.from.alias}
		append(&group, one)
	}
	return group[:]
}

// host_agg_row is row `id` of a group's table as the read sees it: a memory
// row in place, a paged one decoded through the transaction.
@(private)
host_agg_row :: proc(tx: ^Tx, stmt: Select_Stmt, base: ^Table, id: Row_Id) -> (Row, bool) {
	if base.paged != nil do return tx_get(tx, stmt.from.name, id)
	row, exists := table_memory_row(base, id)
	if !exists do return {}, false
	if _, visible := row_values_at(row, tx.read_seq); !visible do return {}, false
	return row, true
}

// host_agg_publish compares a fresh group row with the one the subscriber has
// and publishes the difference.
@(private)
host_agg_publish :: proc(
	entry: ^Subscription_Query,
	group: ^Agg_Group,
	values: []Value,
	found: bool,
	inserts: ^[dynamic][]Value,
	deletes: ^[dynamic][]Value,
) {
	present := found && values != nil
	unchanged := group.found == present
	if unchanged && present {
		unchanged = len(group.published) == len(values)
		if unchanged {
			for value, i in values {
				if !value_equal(group.published[i], value) {
					unchanged = false
					break
				}
			}
		}
	}
	if unchanged {
		if values != nil do free_values(values)
		return
	}
	if group.found {
		if deletes != nil do append(deletes, value_row_clone(group.published))
		// The row cache a fallback diffs against has to follow the deltas.
		cached_key := encode_output_key(group.published)
		if cached, exists := entry.rows[cached_key]; exists {
			free_values(cached)
			// The map holds its own copy of the key.
			stored, _ := delete_key(&entry.rows, cached_key)
			delete(stored)
		}
		delete(cached_key)
		free_values(group.published)
		group.published = nil
		group.found = false
	}
	if present {
		group.published = value_row_clone(values)
		group.found = true
		key := encode_output_key(values)
		if cached, exists := entry.rows[key]; exists {
			// Another group published the same row: the map keeps its key.
			free_values(cached)
			entry.rows[key] = value_row_clone(values)
			delete(key)
		} else {
			entry.rows[key] = value_row_clone(values)
		}
		if inserts != nil do append(inserts, value_row_clone(values))
	}
	if values != nil do free_values(values)
}

// agg_delta_kind is the running aggregate a call can be kept as: count, sum,
// total, avg, min or max of at most one argument, with no DISTINCT, FILTER or
// ORDER BY.
@(private)
agg_delta_kind :: proc(call: Call_Expr) -> (Agg_Delta_Kind, bool) {
	if call.is_distinct || call.filter != nil || len(call.order_by) > 0 do return {}, false
	for name, kind in AGG_DELTA_NAMES {
		if !strings.equal_fold(call.name, name) do continue
		if kind == .Count do return kind, call.star || len(call.args) <= 1
		return kind, !call.star && len(call.args) == 1
	}
	return {}, false
}

// host_agg_delta_shape decides whether a query's groups keep running values:
// every aggregate of the projection is a projection item of its own and a
// running one (agg_delta_kind). Anything else, an aggregate inside an
// expression included, reads the group on each change (host_agg_recompute).
@(private)
host_agg_delta_shape :: proc(entry: ^Subscription_Query, expanded: []^Expr) {
	calls := make([dynamic]Call_Expr)
	kinds := make([dynamic]Agg_Delta_Kind)
	plain := false
	for expr in expanded {
		if !expr_is_aggregate(expr) {
			plain = true
			continue
		}
		call, direct := expr^.(Call_Expr)
		kind, running := agg_delta_kind(call)
		if !direct || !running {
			delete(calls)
			delete(kinds)
			return
		}
		append(&calls, call)
		append(&kinds, kind)
	}
	entry.agg_calls = calls[:]
	entry.agg_kinds = kinds[:]
	entry.agg_delta = true
	entry.agg_plain = plain
}

@(private)
host_agg_delta_free :: proc(group: ^Agg_Group) {
	for d in group.delta do value_deep_free(d.best, context.allocator)
	delete(group.delta)
	group.delta = nil
}

// host_agg_fold adds one row to a group's running values (sign 1) or takes it
// out (sign -1). It answers false when they can no longer be the ones a fresh
// evaluation gives: a sum meets a value that is not a 64-bit integer or passes
// AGG_DELTA_EXACT, the extreme of min or max leaves or is tied by a value that
// is not the same, an argument fails. The group then reads its rows again.
// `reading` folds the rows of such a read, in id order, where a tie keeps the
// value it has, as the evaluator does.
@(private)
host_agg_fold :: proc(
	tx: ^Tx,
	entry: ^Subscription_Query,
	group: ^Agg_Group,
	source: Source,
	sign: int,
	reading := false,
) -> bool {
	heap := context.allocator
	context.allocator = tx.alloc
	ctx := eval_context(Eval_Ctx {
		tx     = tx,
	})
	sources := [1]Source{source}
	ctx.sources = sources[:]
	for call, c in entry.agg_calls {
		kind := entry.agg_kinds[c]
		d := &group.delta[c]
		if call.star || len(call.args) == 0 {
			d.seen += sign
			continue
		}
		value, eval_err := eval_expr(&ctx, call.args[0])
		if eval_err.kind != .None {
			error_free(&eval_err)
			return false
		}
		if value.kind == .Null do continue
		switch kind {
		case .Count:
			d.seen += sign
		case .Sum, .Total, .Avg:
			operand := sqlite_sum_operand(value)
			if operand.kind != .Int do return false
			n, _ := value_to_i64(operand)
			magnitude := n < 0 ? u64(-(n + 1)) + 1 : u64(n)
			if sign > 0 {
				if magnitude > AGG_DELTA_EXACT - d.magnitude do return false
				d.magnitude += magnitude
				d.sum += n
			} else {
				if magnitude > d.magnitude do return false
				d.magnitude -= magnitude
				d.sum -= n
			}
			d.seen += sign
		case .Min, .Max:
			if sign < 0 {
				// Only a value that is not the extreme leaves without a read.
				if d.best.kind == .Null do return false
				order, comparable := value_compare(value, d.best)
				if !comparable || order == .Equal do return false
				continue
			}
			if d.best.kind == .Null {
				d.best = value_clone(value, heap)
				continue
			}
			order, comparable := value_compare(value, d.best)
			if !comparable do return false
			if (kind == .Min && order == .Less) || (kind == .Max && order == .Greater) {
				value_deep_free(d.best, heap)
				d.best = value_clone(value, heap)
			} else if order == .Equal && !reading && (value.kind != d.best.kind || !value_equal(value, d.best)) {
				return false
			}
		}
	}
	return true
}

// host_agg_delta_values evaluates a group's projection from its running
// values, the way a streaming scan evaluates its final row (Agg_Stream): an
// aggregate answers from its accumulator, a plain column from the group's first
// row.
@(private)
host_agg_delta_values :: proc(
	entry: ^Subscription_Query,
	tx: ^Tx,
	stmt: Select_Stmt,
	expanded: []^Expr,
	base: ^Table,
	group: ^Agg_Group,
) -> (values: []Value, ok: bool) {
	if entry.agg_plain && len(group.rows) > 0 && !group.first_known {
		for id, _ in group.rows {
			if !group.first_known || id < group.first {
				group.first = id
				group.first_known = true
			}
		}
	}
	heap := context.allocator
	context.allocator = tx.alloc
	stream := Agg_Stream {
		accs = make([dynamic]Agg_Acc, 0, len(entry.agg_calls)),
	}
	for call, c in entry.agg_calls {
		d := group.delta[c]
		kind := entry.agg_kinds[c]
		acc := Agg_Acc {
			call    = call,
			name    = AGG_DELTA_NAMES[kind],
			seen    = d.seen,
			sum     = Sum_State{int = d.sum},
			best    = d.best,
		}
		if kind == .Total {
			acc.sum.uses_float = true
			acc.sum.float = f64(d.sum)
		}
		append(&stream.accs, acc)
	}
	final := eval_context(Eval_Ctx {
		tx     = tx,
		stream = &stream,
	})
	if entry.agg_plain && len(group.rows) > 0 {
		row, exists := host_agg_row(tx, stmt, base, group.first)
		if !exists do return nil, false
		sources := make([]Source, 1)
		sources[0] = Source{table = base, row = row, alias = stmt.from.alias}
		final.sources = sources
	}
	values = make([]Value, len(expanded), heap)
	for expr, i in expanded {
		value, eval_err := eval_expr(&final, expr)
		if eval_err.kind != .None {
			error_free(&eval_err)
			for v in values[:i] do value_deep_free(v, heap)
			delete(values, heap)
			return nil, false
		}
		values[i] = value_clone(value, heap)
	}
	return values, true
}

// host_agg_recompute reads the rows of one group, in id order, and publishes
// its row. A query whose groups keep running values folds them again from
// these rows, and publishes from them when they are exact.
@(private)
host_agg_recompute :: proc(
	host: ^Host,
	entry: ^Subscription_Query,
	tx: ^Tx,
	stmt: Select_Stmt,
	expanded: []^Expr,
	base: ^Table,
	group: ^Agg_Group,
	inserts, deletes: ^[dynamic][]Value,
) {
	host.agg_group_reads += 1
	ids := make([dynamic]Row_Id, 0, len(group.rows), tx.alloc)
	defer delete(ids)
	for id, _ in group.rows do append(&ids, id)
	slice.sort(ids[:])
	sources := host_agg_group_sources(tx, stmt, base, ids[:])
	group.first_known = len(sources) > 0
	if group.first_known do group.first = sources[0][0].row.id
	if entry.agg_delta {
		host_agg_delta_free(group)
		group.delta = make([]Agg_Delta, len(entry.agg_calls))
		group.exact = true
		for source in sources {
			if !host_agg_fold(tx, entry, group, source[0], 1, true) {
				group.exact = false
				break
			}
		}
		if group.exact {
			if values, ok := host_agg_delta_values(entry, tx, stmt, expanded, base, group); ok {
				for item in sources do delete(item)
				delete(sources)
				host_agg_publish(entry, group, values, true, inserts, deletes)
				return
			}
			group.exact = false
		}
	}
	if len(sources) == 0 && len(stmt.group_by) > 0 {
		delete(sources)
		host_agg_publish(entry, group, nil, false, inserts, deletes)
		return
	}
	values, ok := host_agg_values(tx, stmt, expanded, sources)
	delete(sources)
	host_agg_publish(entry, group, values, ok, inserts, deletes)
}

// host_agg_refresh publishes a group a commit touched: from its running values
// while they are exact, else from its rows.
@(private)
host_agg_refresh :: proc(
	host: ^Host,
	entry: ^Subscription_Query,
	tx: ^Tx,
	stmt: Select_Stmt,
	expanded: []^Expr,
	base: ^Table,
	group: ^Agg_Group,
	inserts, deletes: ^[dynamic][]Value,
) {
	if entry.agg_delta && group.exact {
		if values, ok := host_agg_delta_values(entry, tx, stmt, expanded, base, group); ok {
			host_agg_publish(entry, group, values, true, inserts, deletes)
			return
		}
	}
	host_agg_recompute(host, entry, tx, stmt, expanded, base, group, inserts, deletes)
}

// host_agg_prepare builds the group table from the current state. Like the join
// index it never runs in the middle of a commit, so it cannot swallow a delta.
@(private)
host_agg_prepare :: proc(host: ^Host, entry: ^Subscription_Query) -> bool {
	stmt, is_select := entry.query.statement.(Select_Stmt)
	if !is_select do return false
	host_agg_state_free(entry)
	entry.agg_groups = make(map[string]Agg_Group)
	entry.agg_by_row = make(map[Row_Id]string)

	tx := tx_begin_read_in(host_session(host))
	defer tx_end(tx)
	base, table_err := tx_table(tx, stmt.from.name)
	if table_err.kind != .None {
		error_free(&table_err)
		return false
	}
	star := make([]Source, 1, tx.alloc)
	defer delete(star, tx.alloc)
	star[0] = Source{table = base, alias = stmt.from.alias}
	columns := make([dynamic]string, 0, len(stmt.projections), tx.alloc)
	expanded := expand_projections(star, stmt.joins, stmt.projections, &columns, tx.alloc)
	defer {
		for column in columns do delete(column) // projection names are cloned in the heap
		delete(columns)
	}
	host_agg_delta_shape(entry, expanded)
	live := make([dynamic]Row)
	if collect_err := tx_collect(tx, stmt.from.name, &live); collect_err.kind != .None {
		delete(live)
		return false
	}
	defer delete(live)

	for row in live {
		source := Source{table = base, row = row, alias = stmt.from.alias}
		if !host_agg_matches(tx, stmt, source) do continue
		key, key_ok := host_agg_key(tx, stmt, source)
		if !key_ok do return false
		group, exists := entry.agg_groups[key]
		if exists {
			delete(key)
		} else {
			group.rows = make(map[Row_Id]struct{})
		}
		group.rows[row.id] = {}
		entry.agg_groups[key] = group
		entry.agg_by_row[row.id] = strings.clone(key)
	}
	// Without GROUP BY the one group is there with no row too.
	if len(stmt.group_by) == 0 {
		if _, exists := entry.agg_groups[""]; !exists {
			entry.agg_groups[""] = Agg_Group {
				rows = make(map[Row_Id]struct{}),
			}
		}
	}
	for _, &group in entry.agg_groups {
		host_agg_recompute(host, entry, tx, stmt, expanded, base, &group, nil, nil)
	}
	entry.agg_ready = true
	return true
}

// host_agg_drop_group publishes the disappearance of a group and removes it.
@(private)
host_agg_drop_group :: proc(
	entry: ^Subscription_Query,
	key: string,
	deletes: ^[dynamic][]Value,
) {
	group, exists := entry.agg_groups[key]
	if !exists do return
	if group.found && deletes != nil do append(deletes, value_row_clone(group.published))
	free_values(group.published)
	host_agg_delta_free(&group)
	// The map's key and each row's copy of it are the entry's to free.
	stored, _ := delete_key(&entry.agg_groups, key)
	delete(stored)
	for id, _ in group.rows {
		if row_key, filed := entry.agg_by_row[id]; filed {
			delete_key(&entry.agg_by_row, id)
			delete(row_key)
		}
	}
	delete(group.rows)

}

// host_apply_incremental_aggregate publishes aggregate deltas from the groups a
// commit touches. Each change moves its row between groups by its values (the
// new ones in the change, the old ones in Commit_Changes.old), and a group with
// running values adds and takes out the row; a group without them, or whose
// values cannot follow, is read once (host_agg_refresh).
@(private)
host_apply_incremental_aggregate :: proc(
	host: ^Host,
	subscription: ^Subscription,
	entry: ^Subscription_Query,
	index: int,
	changes: Table_Changes,
) -> bool {
	stmt, is_select := entry.query.statement.(Select_Stmt)
	if !is_select || !entry.agg || !host_agg_shaped(entry) do return false
	ops := changes.ops
	if !entry.agg_ready do return false
	// A change of the table's shape or a truncate rebuilds the groups, from
	// the full evaluation.
	for op in ops {
		#partial switch op.kind {
		case .Create_Table, .Truncate, .Drop_Table, .Create_Index, .Drop_Index, .Alter_Table:
			return false
		}
	}
	tx := tx_begin_read_in(host_session(host))
	defer tx_end(tx)
	base, table_err := tx_table(tx, stmt.from.name)
	if table_err.kind != .None {
		error_free(&table_err)
		return false
	}
	policies, policy_err := policy_load(tx, stmt.from.name)
	if policy_err.kind != .None {
		error_free(&policy_err)
		return false
	}
	active := len(policies.using_exprs) > 0
	policy_set_destroy(&policies)
	if active do return false
	star := make([]Source, 1, tx.alloc)
	defer delete(star, tx.alloc)
	star[0] = Source{table = base, alias = stmt.from.alias}
	columns := make([dynamic]string, 0, len(stmt.projections), tx.alloc)
	expanded := expand_projections(star, stmt.joins, stmt.projections, &columns, tx.alloc)
	defer {
		for column in columns do delete(column) // projection names are cloned in the heap
		delete(columns)
	}

	inserts := make([dynamic][]Value)
	deletes := make([dynamic][]Value)
	defer {
		for row in inserts do free_values(row)
		for row in deletes do free_values(row)
		delete(inserts)
		delete(deletes)
	}
	touched := make([dynamic]string)
	defer {
		for key in touched do delete(key)
		delete(touched)
	}
	touch :: proc(touched: ^[dynamic]string, key: string) {
		for existing in touched^ {
			if text_compare(existing, key) == 0 do return
		}
		append(touched, strings.clone(key))
	}
	any_op := false
	for op, i in ops {
		if op.kind != .Insert && op.kind != .Update && op.kind != .Delete do continue
		any_op = true
		old_key, had_old := entry.agg_by_row[op.row_id]
		matched := false
		new_key := ""
		row := Row{id = op.row_id, values = op.values}
		if op.kind != .Delete {
			source := Source{table = base, row = row, alias = stmt.from.alias}
			if host_agg_matches(tx, stmt, source) {
				key, key_ok := host_agg_key(tx, stmt, source)
				if !key_ok do return false
				matched = true
				new_key = key
			}
		}
		if had_old {
			touch(&touched, old_key)
			if group, exists := entry.agg_groups[old_key]; exists {
				if entry.agg_delta && group.exact {
					old: []Value = i < len(changes.old) ? changes.old[i] : nil
					replaced := Row{id = op.row_id, values = old}
					if old == nil || !host_agg_fold(tx, entry, &group, Source{table = base, row = replaced, alias = stmt.from.alias}, -1) {
						group.exact = false
					}
				}
				delete_key(&group.rows, op.row_id)
				if group.first_known && group.first == op.row_id do group.first_known = false
				entry.agg_groups[old_key] = group
			}
			// The row's entry held its own copy of the key.
			delete_key(&entry.agg_by_row, op.row_id)
			delete(old_key)
		}
		if !matched {
			delete(new_key)
			continue
		}
		touch(&touched, new_key)
		group, exists := entry.agg_groups[new_key]
		if !exists {
			group.rows = make(map[Row_Id]struct{})
			group.exact = true
			if entry.agg_delta do group.delta = make([]Agg_Delta, len(entry.agg_calls))
		}
		if len(group.rows) == 0 {
			group.first = op.row_id
			group.first_known = true
		} else if group.first_known && op.row_id < group.first {
			group.first = op.row_id
		}
		if entry.agg_delta && group.exact {
			if !host_agg_fold(tx, entry, &group, Source{table = base, row = row, alias = stmt.from.alias}, 1) {
				group.exact = false
			}
		}
		group.rows[op.row_id] = {}
		entry.agg_by_row[op.row_id] = strings.clone(new_key)
		// A group already there keeps the key its map holds.
		entry.agg_groups[new_key] = group
		if exists do delete(new_key)
	}
	if !any_op do return true
	for key in touched {
		group, exists := entry.agg_groups[key]
		if !exists do continue
		if len(group.rows) == 0 && len(stmt.group_by) > 0 {
			host_agg_drop_group(entry, key, &deletes)
			continue
		}
		host_agg_refresh(host, entry, tx, stmt, expanded, base, &group, &inserts, &deletes)
		entry.agg_groups[key] = group
	}
	if len(inserts) == 0 && len(deletes) == 0 do return true
	host.incremental_updates += 1
	if host.on_update != nil {
		update := Subscription_Update {
			subscription_id = subscription.id,
			query           = index,
			table           = entry.table,
			inserts         = inserts[:],
			deletes         = deletes[:],
		}
		host.on_update(host.on_update_ctx, &update)
	}
	return true
}
// host_join_prepare indexes a join query from the current state. It runs when
// the subscription is created and after a fallback re-evaluation, never in the
// middle of a row operation: a rebuild already contains the rows a commit just
// wrote, so doing it there would swallow that commit's deltas.
@(private)
host_join_prepare :: proc(host: ^Host, entry: ^Subscription_Query) -> bool {
	stmt, is_select := entry.query.statement.(Select_Stmt)
	if !is_select do return false
	source_count := 1 + len(stmt.joins)
	tables := make([]^Table, source_count)
	aliases := make([]string, source_count)
	defer {
		delete(tables)
		delete(aliases)
	}
	tx := tx_begin_read_in(host_session(host))
	defer tx_end(tx)
	if !host_join_tables(tx, stmt, tables, aliases) do return false
	star := make([]Source, source_count, tx.alloc)
	defer delete(star, tx.alloc)
	for table, i in tables do star[i] = Source{table = table, alias = aliases[i]}
	columns := make([dynamic]string, 0, len(stmt.projections), tx.alloc)
	expanded := expand_projections(star[:], stmt.joins, stmt.projections, &columns, tx.alloc)
	defer {
		for column in columns do delete(column) // projection names are cloned in the heap
		delete(columns)
	}
	// `SELECT *` keeps the column order it was written in; the walk may visit the
	// sources in another order, because the tuple index only needs them visited.
	host_join_planned_order(host, tx, entry, stmt, tables, aliases)
	host_join_apply_order(entry, tables, aliases)
	return host_join_rebuild(host, tx, entry, stmt, tables, aliases, expanded)
}

// host_join_rebuild derives the tuple index and the row cache from scratch. It
// runs on the first commit that touches a join subscription and again after any
// fallback re-evaluation.
@(private)
host_join_rebuild :: proc(
	host: ^Host,
	tx: ^Tx,
	entry: ^Subscription_Query,
	stmt: Select_Stmt,
	tables: []^Table,
	aliases: []string,
	expanded: []^Expr,
) -> bool {
	for _, row in entry.rows do free_values(row)
	delete(entry.rows)
	entry.rows = make(map[string][]Value)
	delete(entry.join_tuples)
	entry.join_tuples = make(map[string]Join_Tuple)
	delete(entry.join_by_row)
	entry.join_by_row = make(map[Source_Row][dynamic]string)
	delete(entry.join_counts)
	entry.join_counts = make(map[string]int)
	delete(entry.join_keys)
	entry.join_keys = make(map[Source_Row]string)
	// The probes and their buckets live in the arena, so they go with it.
	entry.join_probes = nil
	entry.join_reverse = nil
	entry.join_index = nil
	virtual.arena_free_all(&entry.join_arena)
	host_join_plan_probes(entry, stmt, tables, aliases)
	host_join_index_build(entry, tables)

	sources := make([]Source, len(tables), tx.alloc)
	defer delete(sources, tx.alloc)
	walk := Join_Walk {
		entry    = entry,
		tx       = tx,
		stmt     = stmt,
		expanded = expanded,
		tables   = tables,
		aliases  = aliases,
		sources  = sources,
		walked   = &host.join_rows_walked,
		fixed    = -1,
		inserts  = nil,
	}
	if !host_join_walk(&walk, 0) do return false
	entry.join_ready = true
	return true
}

// host_query_is_incremental_join reports whether a join query can be moved from
// the tuple index: plain projection and WHERE, no grouping, ordering or limit.
@(private)
host_query_is_incremental_join :: proc(entry: ^Subscription_Query) -> bool {
	stmt, ok := entry.query.statement.(Select_Stmt)
	if !ok || len(stmt.joins) == 0 do return false
	if len(stmt.group_by) > 0 || stmt.having != nil || (stmt.is_distinct || len(stmt.distinct_on) > 0) do return false
	if len(stmt.order_by) > 0 || stmt.limit != nil || stmt.offset != nil do return false
	if len(stmt.compound) > 0 do return false
	for item in stmt.projections {
		if item.star do continue
		if item.expr != nil && expr_is_aggregate(item.expr) do return false
	}
	return true
}

// host_join_planned_order chooses the order the walk visits the sources and keeps
// it on the entry. A nested loop start with the relation that matches the fewest
// rows per outer row, which is what the planner already decides for the same query;
// a subscription that walked the written order could start with the big table and
// probe the small one fifty thousand times.
@(private)
host_join_planned_order :: proc(
	host: ^Host,
	tx: ^Tx,
	entry: ^Subscription_Query,
	stmt: Select_Stmt,
	tables: []^Table,
	aliases: []string,
) {
	// The order outlives the arena reset that a rebuild does, so it lives on the
	// heap and is freed with the subscription.
	if entry.join_order != nil do delete(entry.join_order)
	entry.join_order = nil
	if len(tables) < 2 do return
	order := plan_join_order(host.store, tx, stmt, nil)
	if !order.reordered do return
	planned := make([]int, len(tables))
	used := make([]bool, len(tables))
	defer delete(used)
	for step, position in order.steps {
		name := len(step.alias) > 0 ? step.alias : step.name
		found := -1
		for alias, i in aliases {
			if used[i] do continue
			if strings.equal_fold(alias, name) {
				found = i
				break
			}
		}
		if found < 0 do return
		used[found] = true
		planned[position] = found
	}
	entry.join_order = planned
}

// host_join_apply_order puts the sources in the order the entry was indexed with.
@(private)
host_join_apply_order :: proc(
	entry: ^Subscription_Query,
	tables: []^Table,
	aliases: []string,
) {
	if len(entry.join_order) != len(tables) do return
	planned_tables := make([]^Table, len(tables))
	planned_aliases := make([]string, len(aliases))
	defer delete(planned_tables)
	defer delete(planned_aliases)
	for source, position in entry.join_order {
		planned_tables[position] = tables[source]
		planned_aliases[position] = aliases[source]
	}
	copy(tables, planned_tables)
	copy(aliases, planned_aliases)
}

// host_join_tables resolves the sources of a join query. It reports false when a
// source is not a plain in-memory table: the incremental path walks `table.rows`,
// which a paged table does not keep.
@(private)
host_join_tables :: proc(
	tx: ^Tx,
	stmt: Select_Stmt,
	tables: []^Table,
	aliases: []string,
) -> bool {
	for join in stmt.joins {
		if len(join.table.args) > 0 do return false
	}
	for index in 0 ..< len(tables) {
		name := index == 0 ? stmt.from.name : stmt.joins[index - 1].table.name
		alias := index == 0 ? stmt.from.alias : stmt.joins[index - 1].table.alias
		table, table_err := tx_table(tx, name)
		if table_err.kind != .None {
			error_free(&table_err)
			return false
		}
		if table.paged != nil do return false
		tables[index] = table
		alias_text := alias
		if len(alias_text) == 0 do alias_text = name
		aliases[index] = alias_text
	}
	return true
}

// host_apply_incremental_join publishes deltas for a join subscription from the
// rows a commit touched, without re-running the query.
@(private)
host_apply_incremental_join :: proc(
	host: ^Host,
	subscription: ^Subscription,
	entry: ^Subscription_Query,
	index: int,
	ops: []Store_Op,
) -> bool {
	stmt, is_select := entry.query.statement.(Select_Stmt)
	if !is_select || !entry.join || !host_query_is_incremental_join(entry) do return false
	source_count := 1 + len(stmt.joins)
	tables := make([]^Table, source_count)
	aliases := make([]string, source_count)
	defer {
		delete(tables)
		delete(aliases)
	}
	tx := tx_begin_read_in(host_session(host))
	defer tx_end(tx)
	if !host_join_tables(tx, stmt, tables, aliases) do return false
	// Row policies and views need the full evaluation.
	for name_index in 0 ..< source_count {
		name := name_index == 0 ? stmt.from.name : stmt.joins[name_index - 1].table.name
		policies, policy_err := policy_load(tx, name)
		if policy_err.kind != .None {
			error_free(&policy_err)
			return false
		}
		active := len(policies.using_exprs) > 0
		policy_set_destroy(&policies)
		if active do return false
	}

	star := make([]Source, source_count, tx.alloc)
	defer delete(star, tx.alloc)
	for table, i in tables do star[i] = Source{table = table, alias = aliases[i]}
	columns := make([dynamic]string, 0, len(stmt.projections), tx.alloc)
	expanded := expand_projections(star[:], stmt.joins, stmt.projections, &columns, tx.alloc)
	defer {
		for column in columns do delete(column) // projection names are cloned in the heap
		delete(columns)
	}
	if len(expanded) == 0 do return false
	host_join_apply_order(entry, tables, aliases)

	if !entry.join_ready do return false

	inserts := make([dynamic][]Value)
	deletes := make([dynamic][]Value)
	defer {
		for row in inserts do free_values(row)
		for row in deletes do free_values(row)
		delete(inserts)
		delete(deletes)
	}
	sources := make([]Source, source_count, tx.alloc)
	defer delete(sources, tx.alloc)
	for op in ops {
		changed := -1
		for index_name, i in aliases {
			if strings.equal_fold(index_name, op.name) {
				changed = i
				break
			}
		}
		if changed < 0 do continue
		// Keep the probe index of the changed source current: the walk finds
		// its candidates there, so it must not see the row under its old key.
		if op.kind == .Update || op.kind == .Delete {
			host_join_index_remove(entry, changed, op.row_id)
		}
		if op.kind == .Insert || op.kind == .Update {
			host_join_index_add(entry, changed, op.row_id, op.values)
		}
		// The changed row is bound before the enumeration starts: that is what
		// lets a probe read its values from an earlier level.
		if row, exists := table_memory_row(tables[changed], op.row_id); exists && row.deleted_seq == 0 {
			sources[changed] = Source{table = tables[changed], row = row, alias = aliases[changed]}
		}
		switch op.kind {
		case .Insert, .Update:
			host_join_remove_row(entry, changed, op.row_id, &deletes)
			walk := Join_Walk {
				entry    = entry,
				tx       = tx,
				stmt     = stmt,
				expanded = expanded,
				tables   = tables,
				aliases  = aliases,
				sources  = sources,
				walked   = &host.join_rows_walked,
				fixed    = changed,
				fixed_id = op.row_id,
				inserts  = &inserts,
			}
			if !host_join_walk(&walk, 0) do return false
		case .Delete:
			host_join_remove_row(entry, changed, op.row_id, &deletes)
		case .Create_Table, .Truncate, .Drop_Table, .Create_Index, .Drop_Index, .Alter_Table:
			return false
		}
	}
	if len(inserts) == 0 && len(deletes) == 0 do return true
	host.incremental_updates += 1
	if host.on_update != nil {
		update := Subscription_Update {
			subscription_id = subscription.id,
			query           = index,
			table           = entry.table,
			inserts         = inserts[:],
			deletes         = deletes[:],
		}
		host.on_update(host.on_update_ctx, &update)
	}
	return true
}

@(private)
ordered_remove_slice :: proc(items: ^[dynamic]^Subscription, index: int) {
	for i in index ..< len(items) - 1 {
		items[i] = items[i + 1]
	}
	pop(items)
}

// host_evaluate runs one query of a subscription set and returns its fresh rows.
@(private)
host_evaluate :: proc(
	host: ^Host,
	subscription: ^Subscription,
	index: int,
) -> (rows: [][]Value, ids: []Row_Id, err: Error) {
	select_stmt, is_select := subscription.queries[index].query.statement.(Select_Stmt)
	if !is_select {
		return nil, nil, errf(.Internal, "a subscription lost its statement")
	}
	tx := tx_begin_read_in(host_session(host))
	result, eval_err := sql_exec_select(tx, select_stmt, nil)
	tx_end(tx)
	if eval_err.kind != .None do return nil, nil, eval_err
	rows = result.rows
	ids = result.row_ids
	result.rows = nil
	result.row_ids = nil
	sql_result_destroy(&result)
	return rows, ids, ERROR_NONE
}

// host_query_is_incremental reports whether a query can be updated from row
// operations alone: one table, plain projection, optional WHERE.
@(private)
host_query_is_incremental :: proc(entry: ^Subscription_Query) -> bool {
	stmt, ok := entry.query.statement.(Select_Stmt)
	if !ok do return false
	if len(entry.join_tables) > 0 do return false
	if len(stmt.joins) > 0 || len(stmt.group_by) > 0 || stmt.having != nil do return false
	if (stmt.is_distinct || len(stmt.distinct_on) > 0) || len(stmt.order_by) > 0 || stmt.limit != nil || stmt.offset != nil do return false
	for item in stmt.projections {
		if item.expr != nil && expr_is_aggregate(item.expr) do return false
	}
	return true
}

// host_project_row runs one stored row through the filter and projection of a
// single-table query. It returns false when the row does not match.
@(private)
host_project_row :: proc(
	host: ^Host,
	tx: ^Tx,
	stmt: Select_Stmt,
	row: Row,
) -> (values: []Value, matched: bool, err: Error) {
	table, table_err := tx_table(tx, stmt.from.name)
	if table_err.kind != .None do return nil, false, table_err
	ctx := eval_context(Eval_Ctx {
		tx     = tx,
	})
	source := Source{table = table, row = row, alias = stmt.from.alias}
	ctx.sources = []Source{source}
	if stmt.where_clause != nil {
		value, eval_err := eval_expr(&ctx, stmt.where_clause)
		if eval_err.kind != .None do return nil, false, eval_err
		if !value_is_truthy(value) do return nil, false, ERROR_NONE
	}
	columns := make([dynamic]string, 0, len(stmt.projections), tx.alloc)
	expanded := expand_projections([]Source{source}, stmt.joins, stmt.projections, &columns, tx.alloc)
	for column in columns do delete(column) // projection names are cloned in the heap
	delete(columns)
	out := make([]Value, len(expanded))
	for expr, i in expanded {
		value, eval_err := eval_expr(&ctx, expr)
		if eval_err.kind != .None {
			free_values(out[:i])
			return nil, false, eval_err
		}
		out[i] = value_clone(value, context.allocator)
	}
	return out, true, ERROR_NONE
}

// host_apply_incremental turns the operations of one commit into deltas for a
// query that only projects one table. It returns false when the query needs a
// full re-evaluation, in which case it has not touched the cached rows.
@(private)
host_apply_incremental :: proc(
	host: ^Host,
	subscription: ^Subscription,
	entry: ^Subscription_Query,
	index: int,
	ops: []Store_Op,
) -> bool {
	stmt, is_select := entry.query.statement.(Select_Stmt)
	if !is_select || !host_query_is_incremental(entry) do return false
	tx := tx_begin_read_in(host_session(host))
	defer tx_end(tx)
	policies, policy_err := policy_load(tx, entry.table)
	if policy_err.kind != .None {
		error_free(&policy_err)
		return false
	}
	defer policy_set_destroy(&policies)
	if len(policies.using_exprs) > 0 do return false

	deletes := make([dynamic][]Value)
	inserts := make([dynamic][]Value)
	defer {
		for row in inserts do free_values(row)
		for row in deletes do free_values(row)
		delete(deletes)
		delete(inserts)
	}

	touched := false
	for op in ops {
		if !strings.equal_fold(op.name, entry.table) do continue
		touched = true
		switch op.kind {
		case .Insert, .Update:
			projected, matched, eval_err := host_project_row(
				host,
				tx,
				stmt,
				Row{id = op.row_id, values = op.values},
			)
			if eval_err.kind != .None {
				free_values(projected)
				return false
			}
			// The previous projection of this row, if any, becomes a delete.
			if old_key, had := entry.row_keys[op.row_id]; had {
				if cached, exists := entry.rows[old_key]; exists {
					append(&deletes, value_row_clone(cached))
					free_values(cached)
					// The cache holds its own copy of the key.
					stored, _ := delete_key(&entry.rows, old_key)
					delete(stored)
				}
				delete_key(&entry.row_keys, op.row_id)
				delete(old_key)
			}
			if matched {
				key := encode_output_key(projected)
				entry.row_keys[op.row_id] = strings.clone(key)
				if cached, exists := entry.rows[key]; exists {
					// The same row again: the cache keeps the key it has.
					free_values(cached)
					entry.rows[key] = projected
					delete(key)
				} else {
					entry.rows[key] = projected
				}
				append(&inserts, value_row_clone(projected))
			} else {
				free_values(projected)
			}
		case .Delete:
			if old_key, had := entry.row_keys[op.row_id]; had {
				if cached, exists := entry.rows[old_key]; exists {
					append(&deletes, value_row_clone(cached))
					free_values(cached)
					// The cache holds its own copy of the key.
					stored, _ := delete_key(&entry.rows, old_key)
					delete(stored)
				}
				delete_key(&entry.row_keys, op.row_id)
				delete(old_key)
			}
		case .Create_Table, .Truncate, .Drop_Table, .Create_Index, .Drop_Index, .Alter_Table:
			// Table or index DDL: the query needs a full re-evaluation.
			return false
		}
	}
	if !touched do return true
	if len(deletes) == 0 && len(inserts) == 0 do return true
	host.incremental_updates += 1
	if host.on_update != nil {
		update := Subscription_Update {
			subscription_id = subscription.id,
			query           = index,
			table           = entry.table,
			inserts         = inserts[:],
			deletes         = deletes[:],
		}
		host.on_update(host.on_update_ctx, &update)
	}
	return true
}

// Table_Changes are the changes of one table in a commit, in the commit's
// order, with the row each update and delete replaced (Commit_Changes.old).
@(private)
Table_Changes :: struct {
	name: string,
	ops:  []Store_Op,
	old:  [][]Value,
}

// host_commit_tables splits a commit's changes by table, once per commit: a
// query over one table reads its table's changes, not every change of the
// commit. A commit of one table (the usual one) is its own split.
@(private)
host_commit_tables :: proc(changes: ^Commit_Changes) -> []Table_Changes {
	ops := changes.ops
	if len(ops) == 0 do return nil
	single := true
	for op in ops[1:] {
		if !strings.equal_fold(op.name, ops[0].name) {
			single = false
			break
		}
	}
	if single {
		out := make([]Table_Changes, 1)
		out[0] = Table_Changes{name = ops[0].name, ops = ops, old = changes.old}
		return out
	}
	names := make([dynamic]string)
	defer delete(names)
	counts := make([dynamic]int)
	defer delete(counts)
	at := make([]int, len(ops))
	defer delete(at)
	for op, i in ops {
		found := -1
		for name, j in names {
			if strings.equal_fold(name, op.name) {
				found = j
				break
			}
		}
		if found < 0 {
			append(&names, op.name)
			append(&counts, 0)
			found = len(names) - 1
		}
		at[i] = found
		counts[found] += 1
	}
	out := make([]Table_Changes, len(names))
	for name, j in names {
		out[j] = Table_Changes{name = name, ops = make([]Store_Op, counts[j]), old = make([][]Value, counts[j])}
		counts[j] = 0
	}
	for op, i in ops {
		j := at[i]
		out[j].ops[counts[j]] = op
		if changes.old != nil do out[j].old[counts[j]] = changes.old[i]
		counts[j] += 1
	}
	return out
}

@(private)
host_commit_tables_free :: proc(tables: []Table_Changes, changes: ^Commit_Changes) {
	for table in tables {
		if raw_data(table.ops) == raw_data(changes.ops) do continue
		delete(table.ops)
		delete(table.old)
	}
	delete(tables)
}

@(private)
host_table_changes :: proc(tables: []Table_Changes, name: string) -> (Table_Changes, bool) {
	for table in tables {
		if strings.equal_fold(table.name, name) do return table, true
	}
	return {}, false
}

// Host_Closing is a subscription a commit closes, and why.
@(private)
Host_Closing :: struct {
	id:     u64,
	reason: string,
}

// host_access_changes says whether a commit changed the grants, the roles or
// the owners, and lists the tables whose row policies it changed (a policy's
// table before and after the change).
@(private)
host_access_changes :: proc(tables: []Table_Changes) -> (grants: bool, policy_tables: [dynamic]string) {
	policy_tables = make([dynamic]string)
	for table in tables {
		if strings.equal_fold(table.name, GRANT_TABLE) || strings.equal_fold(table.name, ROLE_TABLE) || strings.equal_fold(table.name, OWNER_TABLE) {
			grants = true
			continue
		}
		if !strings.equal_fold(table.name, POLICY_TABLE) do continue
		for op, k in table.ops {
			// _policy is (name, table_name, using_sql, check_sql).
			if len(op.values) > 1 && op.values[1].kind == .String do append(&policy_tables, op.values[1].s)
			if k < len(table.old) && len(table.old[k]) > 1 && table.old[k][1].kind == .String do append(&policy_tables, table.old[k][1].s)
		}
	}
	return
}

// host_subscription_lost says whether a subscription may no longer be served
// as it was: its subscriber (the session host_session answers, a client when
// the subscription has an owner) may not select
// one of the tables it reads, or a row policy on one of them changed. The
// reason is the caller's to delete.
@(private)
host_subscription_lost :: proc(host: ^Host, subscription: ^Subscription, grants_changed: bool, policy_tables: []string) -> (reason: string, lost: bool) {
	check :: proc(host: ^Host, client: bool, name: string, grants_changed: bool, policy_tables: []string) -> (string, bool) {
		for changed in policy_tables {
			if strings.equal_fold(changed, name) do return strings.concatenate({"the row policy of ", name, " changed"}), true
		}
		if !grants_changed do return "", false
		tx := tx_begin_read_in(host_session(host))
		defer tx_rollback(tx)
		allowed, err := permission_allows_as(tx, name, "select", client)
		if err.kind != .None {
			error_free(&err)
			allowed = false
		}
		if allowed do return "", false
		return strings.concatenate({"the current identity may not select ", name}), true
	}
	for entry in subscription.queries {
		if why, gone := check(host, subscription.owner != 0, entry.table, grants_changed, policy_tables); gone do return why, true
		for joined in entry.join_tables {
			if why, gone := check(host, subscription.owner != 0, joined, grants_changed, policy_tables); gone do return why, true
		}
	}
	return "", false
}

// host_on_commit refreshes every query whose tables changed and publishes one
// delta per query.
host_on_commit :: proc(ctx: rawptr, store: ^Store, changes: ^Commit_Changes) {
	host := (^Host)(ctx)
	if host == nil do return
	ops := changes.ops
	tables := host_commit_tables(changes)
	defer host_commit_tables_free(tables, changes)
	// A subscription is read as the identity that made it, whoever committed:
	// run in the committer's session, a row policy let a subscriber's delta
	// carry the rows it hides from that subscriber (AUDIT-14 Z-1). The read
	// gets a session of its own with the subscriber's identity: the
	// subscriber's connection may hold a transaction of its own.
	committer := host.session
	defer host.session = committer
	// A commit that changed who may read what is checked against every
	// subscription first: one whose subscriber lost a table, or whose table's
	// row policy changed, is closed instead of updated. It kept receiving the
	// rows its grant no longer allowed (AUDIT-16 DE-54).
	grants_changed, policy_tables := host_access_changes(tables)
	defer delete(policy_tables)
	closing := make([dynamic]Host_Closing)
	defer delete(closing)
	for subscription in host.subscriptions {
		reader: Session
		session_init(&reader, store)
		defer session_destroy(&reader)
		subscriber := &store.default_session
		if subscription.owner != 0 {
			if connected := host_client_session(host, subscription.owner); connected != nil {
				subscriber = connected
			} else {
				continue
			}
		}
		reader.identity = session_identity(subscriber)
		reader.owner = subscriber.owner
		host.session = &reader
		if grants_changed || len(policy_tables) > 0 {
			if reason, lost := host_subscription_lost(host, subscription, grants_changed, policy_tables[:]); lost {
				append(&closing, Host_Closing{id = subscription.id, reason = reason})
				continue
			}
		}
		for &entry, i in subscription.queries {
			own, changed := host_table_changes(tables, entry.table)
			for joined in entry.join_tables {
				if changed do break
				_, changed = host_table_changes(tables, joined)
			}
			if !changed do continue
			if host_apply_incremental(host, subscription, &entry, i, own.ops) {
				continue
			}
			if host_apply_incremental_join(host, subscription, &entry, i, ops) {
				continue
			}
			if host_apply_incremental_aggregate(host, subscription, &entry, i, own) {
				continue
			}
			rows, ids, eval_err := host_evaluate(host, subscription, i)
			if eval_err.kind != .None do continue

			// Diff the new row set against the previous one. Rows are identified
			// by the full projected row: a changed row shows up as a delete plus
			// an insert, which is what a client needs to update its cache.
			// The full evaluation is the fallback, so the tuple index of a join
			// is stale from here on: it is rebuilt from the fresh rows.
			entry.join_ready = false
			old := entry.rows
			next := make(map[string][]Value, len(rows))
			next_keys := make(map[Row_Id]string)
			for row, r in rows {
				key := encode_output_key_alloc(row, entry_key_alloc(&entry))
				if r < len(ids) && ids[r] != NO_ROW_ID do next_keys[ids[r]] = strings.clone(key)
				if cached, exists := next[key]; exists {
					// Two equal rows are one entry, as above.
					free_values(cached)
					next[key] = row
					if !entry.join do delete(key)
				} else {
					next[key] = row
				}
			}
			delete(rows)
			delete(ids)
			inserts := make([dynamic][]Value)
			for key, row in next {
				if _, existed := old[key]; !existed {
					append(&inserts, value_row_clone(row))
				}
			}
			deletes := make([dynamic][]Value)
			for key, row in old {
				if _, kept := next[key]; kept {
					free_values(row)
				} else {
					append(&deletes, value_row_clone(row))
					free_values(row)
				}
				// A join query keeps its row keys in the arena.
				if !entry.join do delete(key)
			}
			delete(old)
			entry.rows = next
			for _, key in entry.row_keys do delete(key)
			delete(entry.row_keys)
			entry.row_keys = next_keys
			if entry.join && !host_join_prepare(host, &entry) {
				entry.join_ready = false
			}
			if entry.agg {
				entry.agg_ready = false
				if !host_agg_prepare(host, &entry) {
					entry.agg_ready = false
				}
			}

			if host.on_update != nil && (len(inserts) > 0 || len(deletes) > 0) {
				update := Subscription_Update {
					subscription_id = subscription.id,
					query           = i,
					table           = entry.table,
					inserts         = inserts[:],
					deletes         = deletes[:],
				}
				host.on_update(host.on_update_ctx, &update)
			}
			for row in inserts do free_values(row)
			for row in deletes do free_values(row)
			delete(inserts)
			delete(deletes)
		}
	}
	host.session = committer
	for closed in closing {
		if host.on_update != nil {
			update := Subscription_Update{subscription_id = closed.id, closed = true, reason = closed.reason}
			host.on_update(host.on_update_ctx, &update)
		}
		host_unsubscribe(host, closed.id)
		delete(closed.reason)
	}
}

// Value_Row_Clone clones one result row with its own allocator.
Value_Row_Clone :: proc(row: []Value, alloc: mem.Allocator) -> []Value {
	out := make([]Value, len(row), alloc)
	for value, i in row do out[i] = value_clone(value, alloc)
	return out
}

value_row_clone :: proc(row: []Value) -> []Value {
	return clone_values(row)
}

// --- Reducer helpers -------------------------------------------------------

// reducer_sql runs a statement inside the reducer's transaction.
reducer_sql :: proc(ctx: ^Reducer_Ctx, sql: string) -> Error {
	discarded_9, exec_err := sql_execute_in_tx(ctx.tx, sql)
	sql_result_destroy(&discarded_9)
	return exec_err
}

// reducer_sql_params runs a statement with positional bind parameters.
reducer_sql_params :: proc(ctx: ^Reducer_Ctx, sql: string, params: []Value) -> Error {
	discarded_10, exec_err := sql_execute_in_tx_params(ctx.tx, sql, params)
	sql_result_destroy(&discarded_10)
	return exec_err
}

// reducer_query runs a SELECT inside the reducer's transaction.
reducer_query :: proc(ctx: ^Reducer_Ctx, sql: string) -> (Sql_Result, Error) {
	return sql_execute_in_tx(ctx.tx, sql)
}

// --- Utilities -------------------------------------------------------------

host_reducer_names :: proc(host: ^Host, alloc: mem.Allocator) -> []string {
	names := make([dynamic]string, 0, len(host.reducers), alloc)
	for name in host.reducers do append(&names, name)
	return names[:]
}

// --- Scheduler -------------------------------------------------------------

// SCHEDULE_TABLE holds reducers waiting for their time. The engine creates it
// lazily, so a database that never schedules anything pays nothing.
SCHEDULE_TABLE :: "_schedule"

host_ensure_schedule :: proc(host: ^Host) -> Error {
	catalog_scope()
	exists := false
	has_interval := false
	tx := tx_begin_read_in(host_session(host))
	if table, table_err := tx_table(tx, SCHEDULE_TABLE); table_err.kind == .None {
		exists = true
		_, has_interval = schema_column_index(&table.schema, "interval_us")
	} else {
		error_free(&table_err)
	}
	tx_end(tx)
	if exists && !has_interval {
		// Internal table from before intervals existed: recreate it. Pending
		// schedules are lost, which is acceptable for a table the host owns.
		if _, drop_err := sql_execute(host.store, "DROP TABLE _schedule"); drop_err.kind != .None {
			return drop_err
		}
		exists = false
	}
	if exists do return ERROR_NONE
	discarded_11, create_err := sql_execute(host.store, `
		CREATE TABLE IF NOT EXISTS _schedule (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			reducer TEXT NOT NULL,
			at_us INTEGER NOT NULL,
			interval_us INTEGER NOT NULL DEFAULT 0,
			args BLOB NOT NULL
		)`)
	sql_result_destroy(&discarded_11)
	return create_err
}

// host_schedule runs `reducer` with `args` at the given host time
// (microseconds since the Unix epoch). It returns the schedule row id.
host_schedule :: proc(host: ^Host, reducer: string, at_us: i64, args: []Value) -> (Row_Id, Error) {
	return host_schedule_at(host, reducer, at_us, 0, args)
}

// host_schedule_in is host_schedule relative to now.
host_schedule_in :: proc(host: ^Host, reducer: string, delay_us: i64, args: []Value) -> (Row_Id, Error) {
	return host_schedule(host, reducer, host_now(host) + delay_us, args)
}

// host_schedule_now is an immediate schedule: the next host_tick runs it.
host_schedule_now :: proc(host: ^Host, reducer: string, args: []Value) -> (Row_Id, Error) {
	return host_schedule_at(host, reducer, host_now(host), 0, args)
}

// host_schedule_every runs `reducer` every `interval_us` microseconds, starting
// one interval from now. The row stays in `_schedule` and its time advances.
host_schedule_every :: proc(
	host: ^Host,
	reducer: string,
	interval_us: i64,
	args: []Value,
) -> (Row_Id, Error) {
	if interval_us <= 0 {
		return 0, errf(.Invalid_Argument, "a schedule interval must be positive")
	}
	return host_schedule_at(host, reducer, host_now(host) + interval_us, interval_us, args)
}

@(private)
host_schedule_at :: proc(
	host: ^Host,
	reducer: string,
	at_us: i64,
	interval_us: i64,
	args: []Value,
) -> (Row_Id, Error) {
	catalog_scope()
	if _, registered := host.reducers[reducer]; !registered {
		return 0, errf(.Invalid_Argument, "no reducer named %s", reducer)
	}
	if ensure_err := host_ensure_schedule(host); ensure_err.kind != .None {
		return 0, ensure_err
	}
	w: Byte_Writer
	bw_init(&w)
	defer bw_destroy(&w)
	value_encode(&w, value_product(args))
	payload := make([]u8, len(w.data))
	copy(payload, w.data[:])
	defer delete(payload)

	insert := make([]Value, 4)
	defer delete(insert)
	insert[0] = value_string(reducer)
	insert[1] = value_int(at_us)
	insert[2] = value_int(interval_us)
	insert[3] = value_bytes(payload)
	discarded_12, exec_err := sql_execute_params(
		host.store,
		"INSERT INTO _schedule (reducer, at_us, interval_us, args) VALUES (?, ?, ?, ?)",
		insert,
	)
	sql_result_destroy(&discarded_12)
	if exec_err.kind != .None do return 0, exec_err
	result, select_err := sql_execute_params(
		host.store,
		"SELECT id FROM _schedule WHERE reducer = ? AND at_us = ? AND interval_us = ? ORDER BY id DESC LIMIT 1",
		[]Value{value_string(reducer), value_int(at_us), value_int(interval_us)},
	)
	if select_err.kind != .None do return 0, select_err
	defer sql_result_destroy(&result)
	if len(result.rows) == 0 do return 0, ERROR_NONE
	return Row_Id(result.rows[0][0].i), ERROR_NONE
}

// host_tick runs every scheduled reducer whose time has come, earliest first.
// Each call runs in its own transaction. A one-shot row is removed after it
// runs; a repeating row moves to its next time. A broken reducer skips its
// occurrence (or loses its one-shot row) and is reported, so the loop always
// makes progress.
host_tick :: proc(host: ^Host, now_us: i64) -> (ran: int, first_error: Error) {
	if ensure_err := host_ensure_schedule(host); ensure_err.kind != .None {
		return 0, ensure_err
	}
	due, query_err := sql_execute_params(
		host.store,
		"SELECT id, reducer, args, at_us, interval_us FROM _schedule WHERE at_us <= ? ORDER BY at_us, id",
		[]Value{value_int(now_us)},
	)
	if query_err.kind != .None do return 0, query_err
	defer sql_result_destroy(&due)

	for row in due.rows {
		if session_cancelled(host_session(host)) {
			first_error = errf(.Cancelled, "scheduler cancelled")
			break
		}
		id := row[0].i
		reducer_name := row[1].s
		payload := row[2].bytes
		at_us := row[3].i
		interval_us := row[4].i

		r: Byte_Reader
		br_init(&r, payload)
		encoded := value_decode(&r, context.temp_allocator)
		if r.bad {
			first_error = errf(.Corrupt_Log, "scheduled call of %s has corrupt arguments", reducer_name)
			host_reschedule_or_drop(host, id, at_us, interval_us, now_us)
			continue
		}
		args := encoded.kind == .Product ? encoded.list : []Value{encoded}

		reducer, registered := host.reducers[reducer_name]
		if !registered {
			first_error = errf(.Invalid_Argument, "scheduled reducer %s is not registered", reducer_name)
			host_reschedule_or_drop(host, id, at_us, interval_us, now_us)
			ran += 1
			continue
		}

		tx, locked := tx_begin_write_checked(host_session(host))
		if locked.kind != .None {
			// The rows stay due: the next round runs them.
			first_error = locked
			break
		}
		move_err: Error
		if interval_us > 0 {
			// Move the row before calling: the reducer must not see its own call
			// as due, and the next occurrence commits with its changes.
			move_err = reschedule_schedule_row(tx, id, next_schedule_time(at_us, interval_us, now_us))
		} else {
			move_err = delete_schedule_row(tx, id)
		}
		if move_err.kind != .None {
			tx_rollback(tx)
			first_error = move_err
			continue
		}
		ctx := Reducer_Ctx{tx = tx, host = host, now_us = now_us}
		call_err := reducer.handler(&ctx, args)
		if call_err.kind != .None {
			tx_rollback(tx)
			first_error = call_err
			// The row survived the rollback; skip this occurrence so a broken
			// reducer cannot wedge the scheduler.
			host_reschedule_or_drop(host, id, at_us, interval_us, now_us)
			ran += 1
			continue
		}
		if commit_err := tx_commit(tx); commit_err.kind != .None {
			tx_rollback(tx)
			first_error = commit_err
			continue
		}
		ran += 1
	}
	return ran, first_error
}

// next_schedule_time advances `at_us` by whole intervals until it is past now,
// so a delayed tick runs once instead of bursting every missed occurrence.
@(private)
next_schedule_time :: proc(at_us, interval_us, now_us: i64) -> i64 {
	if interval_us <= 0 do return at_us
	next := at_us
	if next <= now_us {
		missed := (now_us - next) / interval_us + 1
		next += missed * interval_us
	}
	return next
}

@(private)
delete_schedule_row :: proc(tx: ^Tx, id: i64) -> Error {
	catalog_scope()
	discarded_13, err := sql_execute_in_tx_params(tx, "DELETE FROM _schedule WHERE id = ?", []Value{value_int(id)})
	sql_result_destroy(&discarded_13)
	return err
}

@(private)
reschedule_schedule_row :: proc(tx: ^Tx, id, at_us: i64) -> Error {
	catalog_scope()
	discarded_14, err := sql_execute_in_tx_params(
		tx,
		"UPDATE _schedule SET at_us = ? WHERE id = ?",
		[]Value{value_int(at_us), value_int(id)},
	)
	sql_result_destroy(&discarded_14)
	return err
}

@(private)
host_drop_schedule_row :: proc(host: ^Host, id: i64) {
	tx, locked := tx_begin_write_checked(host_session(host))
	if locked.kind != .None {
		error_free(&locked)
		return
	}
	if err := delete_schedule_row(tx, id); err.kind != .None {
		tx_rollback(tx)
		return
	}
	if commit_err := tx_commit(tx); commit_err.kind != .None {
		store_note_error(host.store, commit_err)
	}
}

// host_reschedule_or_drop keeps a repeating row alive after a failure and drops
// a one-shot row, mirroring what host_tick does on its happy path.
@(private)
host_reschedule_or_drop :: proc(host: ^Host, id: i64, at_us, interval_us, now_us: i64) {
	if interval_us <= 0 {
		host_drop_schedule_row(host, id)
		return
	}
	tx, locked := tx_begin_write_checked(host_session(host))
	if locked.kind != .None {
		error_free(&locked)
		return
	}
	if err := reschedule_schedule_row(tx, id, next_schedule_time(at_us, interval_us, now_us)); err.kind != .None {
		tx_rollback(tx)
		return
	}
	if commit_err := tx_commit(tx); commit_err.kind != .None {
		store_note_error(host.store, commit_err)
	}
}

// host_set_work_budget puts a ceiling on the rows a single call may read or
// write. Zero removes it. The counter is charged per row read and per row
// written, which is the work that a runaway reducer actually does.
host_set_work_budget :: proc(host: ^Host, units: u64) {
	host.max_work_units = units
}

// host_work_units_last reports what the previous call spent.
host_work_units_last :: proc(host: ^Host) -> u64 {
	return host.work_units_last
}

// --- Idempotent calls ------------------------------------------------------

// REQUEST_TABLE remembers the request ids that already ran, so a client can
// retry after a lost response without applying the call twice.
REQUEST_TABLE :: "_request"

host_ensure_request_table :: proc(host: ^Host) -> Error {
	catalog_scope()
	if _, exists := host.store.tables[REQUEST_TABLE]; exists do return ERROR_NONE
	discarded_15, create_err := sql_execute(host.store, `
		CREATE TABLE IF NOT EXISTS _request (
			id BLOB PRIMARY KEY,
			response BLOB NOT NULL
		)`)
	sql_result_destroy(&discarded_15)
	return create_err
}

// host_call_once runs a reducer at most once per request id. The id is recorded
// in the same transaction as the reducer's changes, so either both commit or
// neither does.
host_call_once :: proc(host: ^Host, request_id: []u8, name: string, args: []Value) -> Error {
	_, err := host_call_at(host, request_id, name, args, host_now(host), false)
	return err
}

// host_call_once_at runs an idempotent call at a given time. A remote caller
// passes its own clock, so the same call replayed produces the same result.
host_call_once_at :: proc(
	host: ^Host,
	request_id: []u8,
	name: string,
	args: []Value,
	now_us: i64,
) -> Error {
	_, err := host_call_at(host, request_id, name, args, now_us, false)
	return err
}

// host_call_once_result is the idempotent call that also returns the reducer's
// result: the stored one when the request already ran, the fresh one otherwise.
// The caller owns the values and frees them with values_destroy.
host_call_once_result :: proc(
	host: ^Host,
	request_id: []u8,
	name: string,
	args: []Value,
) -> ([]Value, Error) {
	return host_call_at(host, request_id, name, args, host_now(host), true)
}

// host_call_once_result_at is the same call with the caller's clock.
host_call_once_result_at :: proc(
	host: ^Host,
	request_id: []u8,
	name: string,
	args: []Value,
	now_us: i64,
) -> ([]Value, Error) {
	return host_call_at(host, request_id, name, args, now_us, true)
}

// host_call_at is the one implementation behind the four names above. The
// request and the response are written in the reducer's transaction, so a lost
// reply is answered from the log rather than by running the call again.
host_call_at :: proc(
	host: ^Host,
	request_id: []u8,
	name: string,
	args: []Value,
	now_us: i64,
	want_result: bool,
) -> ([]Value, Error) {
	if len(request_id) == 0 {
		return nil, errf(.Invalid_Argument, "an idempotent call needs a request id")
	}
	reducer, registered := host.reducers[name]
	if !registered {
		return nil, errf(.Invalid_Argument, "no reducer named %s", name)
	}
	if len(args) != len(reducer.params) {
		return nil, errf(
			.Invalid_Argument,
			"reducer %s takes %d arguments but %d were given",
			name,
			len(reducer.params),
			len(args),
		)
	}
	if ensure_err := host_ensure_request_table(host); ensure_err.kind != .None {
		return nil, ensure_err
	}
	coerced := make([]Value, len(args))
	defer delete(coerced)
	for param, i in reducer.params {
		value, coerce_err := value_coerce(args[i], param)
		if coerce_err.kind != .None do return nil, coerce_err
		coerced[i] = value
	}

	tx, locked := tx_begin_write_checked(host_session(host))
	if locked.kind != .None do return nil, locked
	seen, seen_err := sql_execute_in_tx_params(
		tx,
		"SELECT response FROM _request WHERE id = ?",
		[]Value{value_bytes(request_id)},
	)
	if seen_err.kind != .None {
		tx_rollback(tx)
		return nil, seen_err
	}
	if len(seen.rows) > 0 {
		stored := seen.rows[0][0]
		decoded: []Value
		if stored.kind == .Bytes && len(stored.bytes) > 0 {
			decoded = decode_values(stored.bytes, context.allocator)
		}
		sql_result_destroy(&seen)
		tx_rollback(tx)
		if !want_result {
			values_destroy(decoded)
			return nil, ERROR_NONE
		}
		return decoded, ERROR_NONE
	}
	sql_result_destroy(&seen)

	call_now := now_us
	if call_now == 0 do call_now = host_now(host)
	ctx := Reducer_Ctx{tx = tx, host = host, now_us = call_now}
	if call_err := reducer.handler(&ctx, coerced); call_err.kind != .None {
		tx_rollback(tx)
		return nil, call_err
	}
	// The transaction priced every statement it ran: one unit of work per row
	// touched, which is what a runaway reducer is measured in.
	spent := tx.work_units
	host.work_units_last = spent
	if host.max_work_units > 0 && spent > host.max_work_units {
		tx_rollback(tx)
		return nil, errf(
			.Quota_Exceeded,
			"reducer %s spent %d work units, over the %d budget",
			name,
			spent,
			host.max_work_units,
		)
	}

	// The values are copied before the response is encoded. A slice that lived in
	// the handler's own frame is already gone here, which is why `result` must
	// live as long as the transaction (`ctx.tx.alloc`).
	result_values := make([]Value, len(ctx.result))
	defer delete(result_values)
	copy(result_values, ctx.result)
	response := value_product(result_values)
	w: Byte_Writer
	bw_init(&w)
	defer bw_destroy(&w)
	value_encode(&w, response)
	payload := make([]u8, len(w.data))
	copy(payload, w.data[:])
	defer delete(payload)
	insert := []Value{value_bytes(request_id), value_bytes(payload)}
	if _, insert_err := catalog_sql(
		tx,
		"INSERT INTO _request (id, response) VALUES (?, ?)",
		insert,
	); insert_err.kind != .None {
		tx_rollback(tx)
		return nil, insert_err
	}
	if commit_err := tx_commit(tx); commit_err.kind != .None do return nil, commit_err
	if !want_result do return nil, ERROR_NONE
	return decode_values(payload, context.allocator), ERROR_NONE
}

// decode_values reads a response payload the way the wire reads values.
@(private)
decode_values :: proc(payload: []u8, alloc: mem.Allocator) -> []Value {
	r: Byte_Reader
	br_init(&r, payload)
	value := value_decode(&r, alloc)
	if r.bad || value.kind != .Product do return nil
	return value.list
}

// host_session_init prepares a session for one of the host's connections or
// requests: it waits for another connection's transaction as the host says
// (Host.writer_wait). A session without that wait blocks on the writer for as
// long as the transaction stays open, and a server that holds its statement
// lock meanwhile never lets that transaction's COMMIT in.
host_session_init :: proc(host: ^Host, session: ^Session) {
	session_init(session, host.store)
	session.writer_wait, session.writer_wait_ctx = host.writer_wait, host.writer_wait_ctx
}

// host_client_connect registers a connection. It returns false when the
// registry is full, which the transport reports as a rejection.
host_client_connect :: proc(host: ^Host, owner: u64) -> bool {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	if _, exists := host.clients[owner]; exists do return true
	if host.max_clients > 0 && len(host.clients) >= host.max_clients do return false
	session := new(Session)
	host_session_init(host, session)
	session.owner = owner
	host.clients[owner] = Client{owner = owner, connected_us = host.now_us, session = session}
	return true
}

// host_client_disconnect forgets the connection and drops its subscriptions.
//
// The subscription list belongs to the host, not to the registry, and a commit
// walks it. A caller with more than one thread (the server) therefore calls this
// while no statement is running: it holds its own statement lock, so the drop
// cannot race the walk. The registry itself is always locked here.
host_client_disconnect :: proc(host: ^Host, owner: u64) {
	sync.mutex_lock(&host.clients_mutex)
	if client, exists := host.clients[owner]; exists && client.session != nil {
		session_destroy(client.session)
		free(client.session)
	}
	delete_key(&host.clients, owner)
	sync.mutex_unlock(&host.clients_mutex)
	host_drop_owned(host, owner)
	// What it listened on goes with it: the channels a closed connection had
	// asked for stayed registered, and each NOTIFY looked for it again.
	store_unlisten(host.store, owner, "", true)
}

// host_client_get copies one registry entry under the lock, so a caller outside
// the transport (a wire request) reads a consistent identity and counters.
host_client_get :: proc(host: ^Host, owner: u64) -> (Client, bool) {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	client, exists := host.clients[owner]
	return client, exists
}

// host_client_session is a connection's session, or nil for one the registry
// does not know.
host_client_session :: proc(host: ^Host, owner: u64) -> ^Session {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	client, exists := host.clients[owner]
	return exists ? client.session : nil
}

// host_session is the session the running request belongs to: its
// connection's, or the store's own for a call with no connection (A5).
host_session :: proc(host: ^Host) -> ^Session {
	return host.session != nil ? host.session : &host.store.default_session
}

// host_client_add_bytes counts a response against the connection's outbox.
host_client_add_bytes :: proc(host: ^Host, owner: u64, bytes: u64) {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	client, exists := host.clients[owner]
	if !exists do return
	client.bytes_out += bytes
	host.clients[owner] = client
}

// host_subscription_owner reports which connection created a subscription, or 0
// when the id is unknown. The transport routes a delta with it.
host_subscription_owner :: proc(host: ^Host, id: u64) -> u64 {
	for subscription in host.subscriptions {
		if subscription.id == id do return subscription.owner
	}
	return 0
}

// host_client_over_budget reports whether a connection has been sent more
// than `limit` bytes. The transport uses it to drop slow consumers instead of
// letting one of them hold the writer.
host_client_over_budget :: proc(host: ^Host, owner: u64, limit: u64) -> bool {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	client, exists := host.clients[owner]
	return exists && client.bytes_out > limit
}

host_client_bytes :: proc(host: ^Host, owner: u64) -> u64 {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	client, exists := host.clients[owner]
	if !exists do return 0
	return client.bytes_out
}

// host_set_request_limits configures the HTTP caps; zero disables one.
host_set_request_limits :: proc(host: ^Host, max_request: int, max_header: int) {
	if host == nil do return
	host.max_request_bytes = max_request
	host.max_header_bytes = max_header
}

// host_set_frame_limit caps one WebSocket frame; zero disables the cap.
host_set_frame_limit :: proc(host: ^Host, max_frame: int) {
	if host == nil do return
	host.max_frame_bytes = max_frame
}

// host_set_client_queue_budget caps the outbox of every client (zero is
// unbounded). A client that cannot drain it is dropped rather than buffered.
host_set_client_queue_budget :: proc(host: ^Host, bytes: u64) {
	host.client_queue_budget = bytes
}

host_client_queue_budget :: proc(host: ^Host) -> u64 {
	return host.client_queue_budget
}

// host_client_enqueue reserves `bytes` in the outbox. It returns false when the
// message does not fit: the policy counts the drop and asks for the connection
// to be closed on the next write.
host_client_enqueue :: proc(host: ^Host, owner: u64, bytes: u64) -> bool {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	client, exists := host.clients[owner]
	if !exists do return false
	if budget := host.client_queue_budget; budget > 0 && client.queue + bytes > budget {
		client.dropped += 1
		client.drop = true
		host.clients[owner] = client
		return false
	}
	client.queue += bytes
	client.bytes_out += bytes
	host.clients[owner] = client
	return true
}

// host_client_dequeue releases bytes once the transport wrote them.
host_client_dequeue :: proc(host: ^Host, owner: u64, bytes: u64) {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	client, exists := host.clients[owner]
	if !exists do return
	client.queue = client.queue >= bytes ? client.queue - bytes : 0
	host.clients[owner] = client
}

host_client_queue :: proc(host: ^Host, owner: u64) -> u64 {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	client, exists := host.clients[owner]
	if !exists do return 0
	return client.queue
}

host_client_dropped :: proc(host: ^Host, owner: u64) -> u64 {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	client, exists := host.clients[owner]
	if !exists do return 0
	return client.dropped
}

// host_client_should_drop tells the transport to close the connection.
host_client_should_drop :: proc(host: ^Host, owner: u64) -> bool {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	client, exists := host.clients[owner]
	return exists && client.drop
}

// host_incremental_updates reports how many deltas were applied row by row.
host_incremental_updates :: proc(host: ^Host) -> u64 {
	return host.incremental_updates
}

// host_agg_group_reads reports how many groups of aggregate subscriptions were
// read from their rows (Host.agg_group_reads).
host_agg_group_reads :: proc(host: ^Host) -> u64 {
	return host.agg_group_reads
}

// host_join_rows_walked reports how many candidate rows the incremental join path
// has visited. A commit over an equi-join should visit the matches, not the table.
host_join_rows_walked :: proc(host: ^Host) -> u64 {
	return host.join_rows_walked
}

host_client_count :: proc(host: ^Host) -> int {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	return len(host.clients)
}

host_client_connected :: proc(host: ^Host, owner: u64) -> bool {
	sync.mutex_lock(&host.clients_mutex)
	defer sync.mutex_unlock(&host.clients_mutex)
	_, exists := host.clients[owner]
	return exists
}
