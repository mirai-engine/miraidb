package engine

import "core:fmt"
import "core:strings"

// Host functions are functions a program registers on a database, so SQL written
// by a caller can call code the caller linked: scalar functions, which answer
// once per call, and aggregates, which see every row of a group and answer once
// for it. Nothing about the registry is persisted - it belongs to the process,
// not to the log - and opening the database again starts with no functions.
//
// A function is registered under its name and its number of arguments, as in
// SQLite: `f/1` and `f/2` are two functions, and an arity of -1 takes any count
// that has no function of its own. Registering a name and arity again replaces
// what was there, scalar or aggregate.
//
// The engine's own functions answer first, so a host cannot quietly replace
// `upper()`, unless the registration says it overrides them (`overrides`): the
// sqlite3_* facade registers that way because SQLite lets an application
// redefine a builtin. Only scalar builtins can be overridden; an aggregate
// builtin keeps its name.

// Scalar_Function is one host function: the evaluated arguments, the user pointer
// it was registered with, and the answer. Text the handler allocates must come
// from context.allocator, because the engine keeps the value until it is copied
// into a row or a result. An error kind travels to the caller as the statement's
// error, with the message the handler wrote.
Scalar_Function :: #type proc(args: []Value, user: rawptr) -> (Value, Error)

Scalar_Function_Def :: struct {
	handler:   Scalar_Function,
	// arity is the exact number of arguments the function takes, or -1 for any.
	arity:     int,
	user:      rawptr,
	// overrides makes the function answer before a builtin of the same name.
	overrides: bool,
	// nondeterministic is a function that may answer differently for the same
	// arguments (registered without SQLITE_DETERMINISTIC): an index cannot
	// hold it.
	nondeterministic: bool,
}

// store_mark_nondeterministic records that a registered function may answer
// differently for the same arguments.
store_mark_nondeterministic :: proc(store: ^Store, name: string, arity: int) {
	registry_mark_nondeterministic(&store.registry, store, name, arity)
}

// session_mark_nondeterministic is store_mark_nondeterministic for a function
// the connection registered.
session_mark_nondeterministic :: proc(session: ^Session, name: string, arity: int) {
	registry_mark_nondeterministic(&session.registry, session.store, name, arity)
}

@(private)
registry_mark_nondeterministic :: proc(registry: ^Registry, store: ^Store, name: string, arity: int) {
	key := function_key(name, arity)
	defer delete(key)
	if def, found := registry.functions[key]; found {
		def.nondeterministic = true
		registry.functions[key] = def
		store_catalog_changed(store)
	}
}

// expr_nondeterministic names a call in `expr` that may answer differently
// for the same arguments: a program's function registered so, or one of
// SQLite's own (random, randomblob, changes and the like).
expr_nondeterministic :: proc(store: ^Store, expr: ^Expr) -> (string, bool) {
	if expr == nil do return "", false
	State :: struct {
		registries: [2]^Registry,
		name:       string,
	}
	state := State{registries = registries_of(lookup_session(store), store)}
	expr_walk(expr, proc(node: ^Expr, user: rawptr) -> bool {
		state := (^State)(user)
		call, is_call := node^.(Call_Expr)
		if !is_call do return true
		for builtin in ([]string{"random", "randomblob", "changes", "total_changes", "last_insert_rowid", "date", "time", "datetime", "julianday", "unixepoch", "strftime", "current_timestamp", "current_date", "current_time"}) {
			if strings.equal_fold(call.name, builtin) && (len(call.args) == 0 || builtin == "random" || builtin == "randomblob" || builtin == "changes" || builtin == "total_changes" || builtin == "last_insert_rowid") {
				state.name = call.name
				return false
			}
		}
		for arity in ([]int{len(call.args), -1}) {
			key := function_key(call.name, arity)
			defer delete(key)
			for registry in state.registries {
				if registry == nil do continue
				if def, found := registry.functions[key]; found {
					if def.nondeterministic {
						state.name = call.name
						return false
					}
					break
				}
			}
		}
		return true
	}, &state)
	return state.name, len(state.name) > 0
}

// Aggregate_Group is the state of one aggregate over one group: `state` is the
// host's to use (the facade keeps sqlite3_aggregate_context memory there), and
// it is the same pointer for every step of the group and for its final.
Aggregate_Group :: struct {
	state: rawptr,
	user:  rawptr,
	// failed says a step reported an error: the final then only frees.
	failed: bool,
	// window says the group feeds a window function, whose final only ends
	// the context (window_host_frames).
	window: bool,
}

// Aggregate_Step sees one row's arguments. Aggregate_Final answers for the group,
// and is called exactly once per group even when the group has no row or a step
// failed (its answer is then dropped), so the host can always free its state.
Aggregate_Step :: #type proc(group: ^Aggregate_Group, args: []Value) -> Error
Aggregate_Final :: #type proc(group: ^Aggregate_Group) -> (Value, Error)

Aggregate_Function_Def :: struct {
	step:  Aggregate_Step,
	final: Aggregate_Final,
	arity: int,
	user:  rawptr,
	// value and inverse make the aggregate a window function SQLite's way:
	// one group per partition, stepped as rows enter its frame, inverted as
	// they leave, asked its value for each row (window_host_frames).
	value:   Aggregate_Final,
	inverse: Aggregate_Step,
}

// --- The registries ----------------------------------------------------------
//
// A registry is what a program registered: its functions, aggregates and
// collations, and the hook that registers a collation when a statement first
// names it. A store has one every connection sees (Store.registry); a session
// has its own on top (Session.registry, A5), as SQLite registers them per
// connection, and a lookup asks the session's first. The store_* procedures
// register on the store's; the session_* ones on a connection's.

Registry :: struct {
	functions:            map[string]Scalar_Function_Def,
	aggregates:           map[string]Aggregate_Function_Def,
	collations:           map[string]Collation_Def,
	collation_needed:     Collation_Needed_Hook,
	collation_needed_ctx: rawptr,
}

registry_destroy :: proc(registry: ^Registry) {
	for name, _ in registry.functions do delete(name)
	delete(registry.functions)
	for name, _ in registry.aggregates do delete(name)
	delete(registry.aggregates)
	for name, _ in registry.collations do delete(name)
	delete(registry.collations)
	registry^ = {}
}

// registry_empty reports a registry that holds no function, aggregate or
// collation.
registry_empty :: #force_inline proc(registry: ^Registry) -> bool {
	return len(registry.functions) == 0 && len(registry.aggregates) == 0 && len(registry.collations) == 0
}

// registries_of is what a lookup on `store` asks, in order: the session's own
// registry (when the session is on that store and has one) and the store's.
@(private)
registries_of :: #force_inline proc(session: ^Session, store: ^Store) -> [2]^Registry {
	out: [2]^Registry
	if session != nil && session.store == store && !registry_empty(&session.registry) do out[0] = &session.registry
	if store != nil do out[1] = &store.registry
	return out
}

// lookup_session is the session whose registry a lookup that only knows the
// store asks: the running statement's (aggregate_scope), when it runs on that
// store.
lookup_session :: #force_inline proc(store: ^Store) -> ^Session {
	if aggregate_scope != nil && aggregate_scope.store == store do return aggregate_scope
	return nil
}

// store_set_aggregate_window gives a registered aggregate its window
// callbacks.
store_set_aggregate_window :: proc(store: ^Store, name: string, arity: int, value: Aggregate_Final, inverse: Aggregate_Step) {
	registry_set_aggregate_window(&store.registry, store, name, arity, value, inverse)
}

session_set_aggregate_window :: proc(session: ^Session, name: string, arity: int, value: Aggregate_Final, inverse: Aggregate_Step) {
	registry_set_aggregate_window(&session.registry, session.store, name, arity, value, inverse)
}

@(private)
registry_set_aggregate_window :: proc(registry: ^Registry, store: ^Store, name: string, arity: int, value: Aggregate_Final, inverse: Aggregate_Step) {
	key := function_key(name, arity)
	defer delete(key)
	if def, found := registry.aggregates[key]; found {
		def.value = value
		def.inverse = inverse
		registry.aggregates[key] = def
		store_catalog_changed(store)
	}
}

// function_key is the registry key of a name and an arity: the name folded to
// lower case, then the arity. The caller frees it.
@(private)
function_key :: proc(name: string, arity: int, alloc := context.allocator) -> string {
	lowered := strings.to_lower(name, context.temp_allocator)
	return fmt.aprintf("%s/%d", lowered, arity, allocator = alloc)
}

@(private)
function_check :: proc(store: ^Store, name: string, arity: int) -> Error {
	if store == nil do return errf(.Invalid_Argument, "no database")
	if len(name) == 0 do return errf(.Invalid_Argument, "a function needs a name")
	if arity < -1 do return errf(.Invalid_Argument, "function %s has a negative arity", name)
	return ERROR_NONE
}

// function_forget drops whatever is registered under `key`, scalar or
// aggregate, and frees the key the map held.
@(private)
function_forget :: proc(registry: ^Registry, store: ^Store, key: string) -> bool {
	found := false
	if stored, _, ok := map_entry_key(&registry.functions, key); ok {
		map_erase(&registry.functions, key)
		delete(stored)
		found = true
	}
	if stored, _, ok := map_entry_key(&registry.aggregates, key); ok {
		map_erase(&registry.aggregates, key)
		delete(stored)
		found = true
	}
	// A statement resolved before links the calls it makes (Call_Link): a
	// function gone is a catalog change, as a function registered is.
	if found do store_catalog_changed(store)
	return found
}

// map_entry_key returns the key the map stores for `key`, so it can be freed.
@(private)
map_entry_key :: proc(m: ^map[string]$T, key: string) -> (string, T, bool) {
	for stored, value in m {
		if stored == key do return stored, value, true
	}
	return "", {}, false
}

// store_register_function adds or replaces one scalar function by name and
// arity, case-insensitively. `arity` of -1 accepts any number of arguments.
store_register_function :: proc(
	store: ^Store,
	name: string,
	arity: int,
	handler: Scalar_Function,
	user: rawptr = nil,
	overrides := false,
) -> Error {
	if store == nil do return errf(.Invalid_Argument, "no database")
	return registry_register_function(&store.registry, store, name, arity, handler, user, overrides)
}

// session_register_function registers a function on one connection: its
// statements reach it, before the store's of the same name and arity, and
// another connection's do not.
session_register_function :: proc(
	session: ^Session,
	name: string,
	arity: int,
	handler: Scalar_Function,
	user: rawptr = nil,
	overrides := false,
) -> Error {
	if session == nil do return errf(.Invalid_Argument, "no database")
	return registry_register_function(&session.registry, session.store, name, arity, handler, user, overrides)
}

@(private)
registry_register_function :: proc(
	registry: ^Registry,
	store: ^Store,
	name: string,
	arity: int,
	handler: Scalar_Function,
	user: rawptr,
	overrides: bool,
) -> Error {
	if err := function_check(store, name, arity); err.kind != .None do return err
	if handler == nil do return errf(.Invalid_Argument, "function %s has no handler", name)
	key := function_key(name, arity)
	function_forget(registry, store, key)
	registry.functions[key] = Scalar_Function_Def {
		handler   = handler,
		arity     = arity,
		user      = user,
		overrides = overrides,
	}
	store_catalog_changed(store)
	return ERROR_NONE
}

// store_register_aggregate adds or replaces one aggregate by name and arity.
store_register_aggregate :: proc(
	store: ^Store,
	name: string,
	arity: int,
	step: Aggregate_Step,
	final: Aggregate_Final,
	user: rawptr = nil,
) -> Error {
	if store == nil do return errf(.Invalid_Argument, "no database")
	return registry_register_aggregate(&store.registry, store, name, arity, step, final, user)
}

// session_register_aggregate registers an aggregate on one connection.
session_register_aggregate :: proc(
	session: ^Session,
	name: string,
	arity: int,
	step: Aggregate_Step,
	final: Aggregate_Final,
	user: rawptr = nil,
) -> Error {
	if session == nil do return errf(.Invalid_Argument, "no database")
	return registry_register_aggregate(&session.registry, session.store, name, arity, step, final, user)
}

@(private)
registry_register_aggregate :: proc(
	registry: ^Registry,
	store: ^Store,
	name: string,
	arity: int,
	step: Aggregate_Step,
	final: Aggregate_Final,
	user: rawptr,
) -> Error {
	if err := function_check(store, name, arity); err.kind != .None do return err
	if step == nil || final == nil do return errf(.Invalid_Argument, "aggregate %s needs a step and a final", name)
	if builtin_aggregate_name(name) {
		return errf(.Invalid_Argument, "%s is a built-in aggregate and keeps its name", name)
	}
	key := function_key(name, arity)
	function_forget(registry, store, key)
	registry.aggregates[key] = Aggregate_Function_Def {
		step  = step,
		final = final,
		arity = arity,
		user  = user,
	}
	store_catalog_changed(store)
	return ERROR_NONE
}

// store_unregister_function drops a function, scalar or aggregate: the one with
// `arity`, or every arity of the name when `arity` is FUNCTION_ANY_ARITY. It
// reports whether one was there.
FUNCTION_ANY_ARITY :: -2

store_unregister_function :: proc(store: ^Store, name: string, arity := FUNCTION_ANY_ARITY) -> bool {
	if store == nil do return false
	return registry_unregister_function(&store.registry, store, name, arity)
}

session_unregister_function :: proc(session: ^Session, name: string, arity := FUNCTION_ANY_ARITY) -> bool {
	if session == nil do return false
	return registry_unregister_function(&session.registry, session.store, name, arity)
}

@(private)
registry_unregister_function :: proc(registry: ^Registry, store: ^Store, name: string, arity: int) -> bool {
	if arity != FUNCTION_ANY_ARITY {
		key := function_key(name, arity, context.temp_allocator)
		return function_forget(registry, store, key)
	}
	prefix := fmt.tprintf("%s/", strings.to_lower(name, context.temp_allocator))
	keys := make([dynamic]string, 0, 4, context.temp_allocator)
	for stored, _ in registry.functions do if strings.has_prefix(stored, prefix) do append(&keys, strings.clone(stored, context.temp_allocator))
	for stored, _ in registry.aggregates do if strings.has_prefix(stored, prefix) do append(&keys, strings.clone(stored, context.temp_allocator))
	found := false
	for key in keys do if function_forget(registry, store, key) do found = true
	return found
}

// store_function finds the scalar function a call with `argc` arguments
// reaches: the one registered for that count, else the one for any count, the
// running statement's connection's first. The second answer says whether the
// name is registered at all, with any arity, so a call with the wrong count can
// say so.
store_function :: proc(store: ^Store, name: string, argc: int) -> (def: Scalar_Function_Def, found: bool, named: bool) {
	return session_function(lookup_session(store), store, name, argc)
}

// session_function is store_function for a statement of `session` on `store`.
session_function :: proc(session: ^Session, store: ^Store, name: string, argc: int) -> (def: Scalar_Function_Def, found: bool, named: bool) {
	registries := registries_of(session, store)
	any_function := false
	for registry in registries do if registry != nil && len(registry.functions) > 0 do any_function = true
	if !any_function do return {}, false, function_named(registries, name)
	exact := function_key(name, argc, context.temp_allocator)
	any_count := function_key(name, -1, context.temp_allocator)
	for registry in registries {
		if registry == nil do continue
		if d, ok := registry.functions[exact]; ok do return d, true, true
		if d, ok := registry.functions[any_count]; ok do return d, true, true
	}
	return {}, false, function_named(registries, name)
}

// store_aggregate is store_function for aggregates.
store_aggregate :: proc(store: ^Store, name: string, argc: int) -> (Aggregate_Function_Def, bool) {
	return session_aggregate(lookup_session(store), store, name, argc)
}

session_aggregate :: proc(session: ^Session, store: ^Store, name: string, argc: int) -> (Aggregate_Function_Def, bool) {
	registries := registries_of(session, store)
	exact, any_count: string
	for registry in registries {
		if registry == nil || len(registry.aggregates) == 0 do continue
		if len(exact) == 0 {
			exact = function_key(name, argc, context.temp_allocator)
			any_count = function_key(name, -1, context.temp_allocator)
		}
		if d, ok := registry.aggregates[exact]; ok do return d, true
		if d, ok := registry.aggregates[any_count]; ok do return d, true
	}
	return {}, false
}

// session_has_functions reports whether a statement of `session` on `store`
// may reach a program's function or aggregate at all.
session_has_functions :: proc(session: ^Session, store: ^Store) -> bool {
	for registry in registries_of(session, store) {
		if registry != nil && (len(registry.functions) > 0 || len(registry.aggregates) > 0) do return true
	}
	return false
}

// function_named reports whether any function, scalar or aggregate, is
// registered under `name`.
@(private)
function_named :: proc(registries: [2]^Registry, name: string) -> bool {
	prefix := fmt.tprintf("%s/", strings.to_lower(name, context.temp_allocator))
	for registry in registries {
		if registry == nil do continue
		for stored, _ in registry.functions do if strings.has_prefix(stored, prefix) do return true
		for stored, _ in registry.aggregates do if strings.has_prefix(stored, prefix) do return true
	}
	return false
}

// store_has_aggregate reports whether `name` is a host aggregate with any
// arity: what decides that a call is an aggregate before its arguments are
// counted.
store_has_aggregate :: proc(store: ^Store, name: string) -> bool {
	return session_has_aggregate(lookup_session(store), store, name)
}

session_has_aggregate :: proc(session: ^Session, store: ^Store, name: string) -> bool {
	prefix: string
	for registry in registries_of(session, store) {
		if registry == nil || len(registry.aggregates) == 0 do continue
		if len(prefix) == 0 do prefix = fmt.tprintf("%s/", strings.to_lower(name, context.temp_allocator))
		for stored, _ in registry.aggregates do if strings.has_prefix(stored, prefix) do return true
	}
	return false
}

// --- Which calls are aggregates --------------------------------------------
//
// Whether a call is an aggregate decides how a whole query runs, and the
// question is asked in many places that only see an expression. A host
// aggregate is the store's or the connection's, so the executor publishes the
// running statement's session for its duration (aggregate_scope_enter) and
// is_aggregate_name reads its registries. With no host aggregate registered it
// costs nothing.

@(thread_local, private)
aggregate_scope: ^Session

// aggregate_scope_enter makes `session`'s host aggregates, and its store's,
// visible to the statement this thread runs, and returns what was visible
// before.
aggregate_scope_enter :: proc(session: ^Session) -> ^Session {
	previous := aggregate_scope
	aggregate_scope = session
	return previous
}

aggregate_scope_leave :: proc(previous: ^Session) {
	aggregate_scope = previous
}

// sqlite_rules_on reports a statement running under SQLite's rules
// (docs/sqlite-semantics.md).
sqlite_rules_on :: proc() -> bool {
	return aggregate_scope != nil && aggregate_scope.store != nil && aggregate_scope.store.sqlite_rules
}

// postgres_on reports a statement of a PostgreSQL connection: its literals
// with a point are numeric (Literal_Expr.decimal).
postgres_on :: proc() -> bool {
	return aggregate_scope != nil && aggregate_scope.postgres
}

// statement_store is the store whose statement this thread is running, or nil.
statement_store :: proc() -> ^Store {
	return aggregate_scope != nil ? aggregate_scope.store : nil
}

// host_aggregate_name reports a call name that is a host aggregate of the
// statement's connection or its store.
host_aggregate_name :: proc(name: string) -> bool {
	return aggregate_scope != nil && session_has_aggregate(aggregate_scope, aggregate_scope.store, name)
}
