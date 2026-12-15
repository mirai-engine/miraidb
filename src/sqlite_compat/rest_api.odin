package sqlite_compat

import "base:runtime"
import "core:c"
import "core:slice"
import "core:strings"
import "core:sync"
import engine "../engine"

// The rest of sqlite.h.in (DE-94): every function SQLite 3.54.1 declares is
// exported. Most answer as SQLite does in the build the facade stands for: a
// rollback-journal database (no WAL, no snapshot), no shared cache, no
// SQLITE_ENABLE_* option that adds state (scan status, normalized SQL,
// unlock notification, CEROD). The deprecated ones keep their old answers.

// --- Tables of text: sqlite3_get_table ---------------------------------------

@(private = "file")
Table_Collect :: struct {
	cells:   [dynamic]cstring,
	columns: c.int,
	rows:    c.int,
	failed:  bool,
}

@(private = "file")
table_collect_row :: proc "c" (arg: rawptr, count: c.int, values: [^]cstring, names: [^]cstring) -> c.int {
	context = runtime.default_context()
	collect := (^Table_Collect)(arg)
	if collect.rows == 0 && len(collect.cells) == 0 {
		collect.columns = count
		for i in 0 ..< int(count) do append(&collect.cells, sqlite_strdup(string(names[i])))
	} else if count != collect.columns {
		collect.failed = true
		return 1
	}
	for i in 0 ..< int(count) {
		append(&collect.cells, values[i] == nil ? nil : sqlite_strdup(string(values[i])))
	}
	collect.rows += 1
	return 0
}

// sqlite3_get_table runs a text and answers its rows as text, the column names
// first: (rows + 1) * columns cells, a NULL value a NULL pointer. The array
// comes from sqlite3_malloc and goes back through sqlite3_free_table, which
// reads the cell count SQLite keeps in front of it.
@(export)
sqlite3_get_table :: proc "c" (handle: rawptr, sql: cstring, result: ^[^]cstring, rows: ^c.int, columns: ^c.int, errmsg: ^cstring) -> c.int {
	context = engine.oom_context()
	if result != nil do result^ = nil
	if rows != nil do rows^ = 0
	if columns != nil do columns^ = 0
	if result == nil do return SQLITE_MISUSE
	collect: Table_Collect
	defer delete(collect.cells)
	rc := sqlite3_exec(handle, sql, rawptr(table_collect_row), &collect, errmsg)
	if rc != SQLITE_OK || collect.failed {
		for cell in collect.cells do sqlite3_free(rawptr(cell))
		if collect.failed {
			if errmsg != nil {
				sqlite3_free(rawptr(errmsg^))
				errmsg^ = sqlite_strdup("sqlite3_get_table() called with two or more incompatible queries")
			}
			return SQLITE_ERROR
		}
		return rc
	}
	block := ([^]cstring)(sqlite_alloc(size_of(cstring) * (len(collect.cells) + 1)))
	if block == nil {
		for cell in collect.cells do sqlite3_free(rawptr(cell))
		return SQLITE_NOMEM
	}
	block[0] = cstring(rawptr(uintptr(len(collect.cells) + 1)))
	for cell, i in collect.cells do block[i + 1] = cell
	result^ = ([^]cstring)(rawptr(uintptr(rawptr(block)) + size_of(cstring)))
	if rows != nil do rows^ = collect.rows
	if columns != nil do columns^ = collect.columns
	return SQLITE_OK
}

@(export)
sqlite3_free_table :: proc "c" (result: [^]cstring) {
	context = engine.oom_context()
	if result == nil do return
	block := ([^]cstring)(rawptr(uintptr(rawptr(result)) - size_of(cstring)))
	count := int(uintptr(rawptr(block[0])))
	for i in 1 ..< count do sqlite3_free(rawptr(block[i]))
	sqlite3_free(rawptr(block))
}

// --- Statements --------------------------------------------------------------

// sqlite3_next_stmt walks the statements a connection has not finalized:
// the first after `previous`, or the first of all for NULL.
@(export)
sqlite3_next_stmt :: proc "c" (handle: rawptr, previous: rawptr) -> rawptr {
	context = engine.oom_context()
	db := db_of(handle)
	if db == nil do return nil
	keys := make([dynamic]uintptr, 0, len(db.statements), context.temp_allocator)
	for key in db.statements do append(&keys, uintptr(key))
	slice.sort(keys[:])
	for key in keys {
		if previous == nil || key > uintptr(previous) do return rawptr(key)
	}
	return nil
}

// sqlite3_bind_blob64 is sqlite3_bind_blob with a 64-bit length.
@(export)
sqlite3_bind_blob64 :: proc "c" (handle: rawptr, index: c.int, data: rawptr, length: u64, destructor: rawptr) -> c.int {
	context = engine.oom_context()
	if length > u64(max(c.int)) {
		release_with(data, destructor)
		return SQLITE_TOOBIG
	}
	return sqlite3_bind_blob(handle, index, data, c.int(length), destructor)
}

// sqlite3_transfer_bindings moves the values bound to one statement onto
// another with as many parameters (deprecated, kept as SQLite keeps it).
@(export)
sqlite3_transfer_bindings :: proc "c" (from_handle: rawptr, to_handle: rawptr) -> c.int {
	context = engine.oom_context()
	from := stmt_of(from_handle)
	to := stmt_of(to_handle)
	if from == nil || to == nil do return SQLITE_MISUSE
	count := engine.Embed_Parameter_Count(from.stmt)
	if count != engine.Embed_Parameter_Count(to.stmt) do return SQLITE_ERROR
	for i in 0 ..< count {
		value := i < len(from.stmt.params) ? from.stmt.params[i] : engine.value_null()
		box := Value_Box{value = value}
		if rc := sqlite3_bind_value(to_handle, c.int(i + 1), &box); rc != SQLITE_OK do return rc
		sqlite3_bind_null(from_handle, c.int(i + 1))
	}
	return SQLITE_OK
}

// sqlite3_expired is always false: a statement here is prepared again when
// the schema changes, as sqlite3_prepare_v2's are.
@(export)
sqlite3_expired :: proc "c" (handle: rawptr) -> c.int {
	context = engine.oom_context()
	return 0
}

// sqlite3_normalized_sql is NULL without SQLITE_ENABLE_NORMALIZE.
@(export)
sqlite3_normalized_sql :: proc "c" (handle: rawptr) -> cstring {
	context = engine.oom_context()
	return nil
}

// The scan status counters need SQLITE_ENABLE_STMT_SCANSTATUS: without it a
// request answers "no such loop" (non-zero) and a reset does nothing.
@(export)
sqlite3_stmt_scanstatus :: proc "c" (handle: rawptr, index: c.int, op: c.int, out: rawptr) -> c.int {
	context = engine.oom_context()
	return 1
}

@(export)
sqlite3_stmt_scanstatus_v2 :: proc "c" (handle: rawptr, index: c.int, op: c.int, flags: c.int, out: rawptr) -> c.int {
	context = engine.oom_context()
	return 1
}

@(export)
sqlite3_stmt_scanstatus_reset :: proc "c" (handle: rawptr) {}

// --- Values and errors ---------------------------------------------------------

// sqlite3_value_encoding is the text encoding a value is held in: UTF-8 for
// every value here.
@(export)
sqlite3_value_encoding :: proc "c" (handle: rawptr) -> c.int {
	context = engine.oom_context()
	if handle == nil do return 0
	return SQLITE_UTF8
}

// sqlite3_set_errmsg sets what sqlite3_errcode and sqlite3_errmsg answer
// next: the code, and the message (SQLite's words for the code when NULL).
@(export)
sqlite3_set_errmsg :: proc "c" (handle: rawptr, code: c.int, message: cstring) -> c.int {
	context = engine.oom_context()
	db := db_of(handle)
	if db == nil do return SQLITE_MISUSE
	text := message != nil ? string(message) : string(sqlite3_errstr(code))
	set_error(db, text)
	db.last_code = code & 0xff
	db.last_extended = code
	return SQLITE_OK
}

// sqlite3_system_errno is the operating system's error of the last failed
// file call; the engine's VFS reports its errors in its own words, so 0.
@(export)
sqlite3_system_errno :: proc "c" (handle: rawptr) -> c.int {
	context = engine.oom_context()
	return 0
}

// --- Logging, profiling, extensions --------------------------------------------

// sqlite3_log writes to the error log SQLITE_CONFIG_LOG installs; with none,
// nothing. The message is the format as given: the facade does not expand C's
// printf arguments, so a format with `%` reaches the log unexpanded.
@(export)
sqlite3_log :: proc "c" (code: c.int, format: cstring, #c_vararg args: ..rawptr) {
	callback := log_callback
	if callback != nil do callback(log_arg, code, format)
}

Profile_Callback :: #type proc "c" (arg: rawptr, sql: cstring, nanoseconds: u64)

@(private = "file")
Profile_Trace :: struct {
	callback: Profile_Callback,
	arg:      rawptr,
}

@(private = "file")
profile_traces: map[rawptr]Profile_Trace

@(private = "file")
profile_mutex: sync.Mutex

@(private = "file")
profile_relay :: proc "c" (event: c.uint, ctx: rawptr, p: rawptr, x: rawptr) -> c.int {
	context = engine.oom_context()
	if event != SQLITE_TRACE_PROFILE do return 0
	stmt := stmt_of(p)
	if stmt == nil do return 0
	sync.mutex_lock(&profile_mutex)
	trace, found := profile_traces[rawptr(stmt.db)]
	sync.mutex_unlock(&profile_mutex)
	if found && trace.callback != nil do trace.callback(trace.arg, stmt.sql_text, u64((^i64)(x)^))
	return 0
}

// sqlite3_profile is the older profile: `callback` gets each statement's text
// and the nanoseconds it ran when it ends. Like SQLite's, it shares the
// connection's trace with sqlite3_trace_v2, and answers the previous argument.
@(export)
sqlite3_profile :: proc "c" (handle: rawptr, callback: Profile_Callback, arg: rawptr) -> rawptr {
	context = engine.oom_context()
	db := db_of(handle)
	if db == nil do return nil
	sync.mutex_lock(&profile_mutex)
	previous := profile_traces[handle].arg
	if callback == nil {
		delete_key(&profile_traces, handle)
	} else {
		if profile_traces == nil {
			context.allocator = runtime.heap_allocator()
			profile_traces = make(map[rawptr]Profile_Trace)
		}
		profile_traces[handle] = Profile_Trace{callback = callback, arg = arg}
	}
	sync.mutex_unlock(&profile_mutex)
	if callback == nil {
		if db.trace_hook == Trace_Callback(profile_relay) do sqlite3_trace_v2(handle, 0, nil, nil)
	} else {
		sqlite3_trace_v2(handle, SQLITE_TRACE_PROFILE, Trace_Callback(profile_relay), nil)
	}
	return previous
}

Auto_Extension :: #type proc "c" (db: rawptr, errmsg: ^cstring, api: rawptr) -> c.int

@(private = "file")
auto_extensions: [dynamic]Auto_Extension

@(private = "file")
auto_mutex: sync.Mutex

// sqlite3_auto_extension registers an entry point every connection opened
// from now on runs; one already registered is not added twice.
@(export)
sqlite3_auto_extension :: proc "c" (entry: rawptr) -> c.int {
	context = engine.oom_context()
	if entry == nil do return SQLITE_MISUSE
	sync.mutex_lock(&auto_mutex)
	defer sync.mutex_unlock(&auto_mutex)
	for known in auto_extensions do if rawptr(known) == entry do return SQLITE_OK
	context.allocator = runtime.heap_allocator()
	append(&auto_extensions, Auto_Extension(entry))
	return SQLITE_OK
}

// sqlite3_cancel_auto_extension takes one back: 1 when it was registered.
@(export)
sqlite3_cancel_auto_extension :: proc "c" (entry: rawptr) -> c.int {
	context = engine.oom_context()
	sync.mutex_lock(&auto_mutex)
	defer sync.mutex_unlock(&auto_mutex)
	for known, i in auto_extensions {
		if rawptr(known) == entry {
			ordered_remove(&auto_extensions, i)
			return 1
		}
	}
	return 0
}

// auto_extensions_run runs the registered entry points on a connection
// that just opened: the first that fails fails the open, as in SQLite.
@(private)
auto_extensions_run :: proc(handle: rawptr) -> (c.int, string) {
	sync.mutex_lock(&auto_mutex)
	entries := slice.clone(auto_extensions[:], context.temp_allocator)
	sync.mutex_unlock(&auto_mutex)
	for entry in entries {
		message: cstring
		rc := entry(handle, &message, nil)
		if rc != SQLITE_OK {
			text := message != nil ? strings.clone(string(message), context.temp_allocator) : "automatic extension loading failed"
			if message != nil do sqlite3_free(rawptr(message))
			return rc, text
		}
	}
	return SQLITE_OK, ""
}

// --- The build's other entry points --------------------------------------------

// sqlite3_aggregate_count is deprecated: the number of rows the aggregate
// has seen, which the engine does not hand a step; 0.
@(export)
sqlite3_aggregate_count :: proc "c" (ctx: rawptr) -> c.int {
	context = engine.oom_context()
	return 0
}

@(export)
sqlite3_global_recover :: proc "c" () -> c.int {
	context = engine.oom_context()
	return SQLITE_OK
}

@(export)
sqlite3_thread_cleanup :: proc "c" () {}

@(export)
sqlite3_os_init :: proc "c" () -> c.int {
	context = engine.oom_context()
	return SQLITE_OK
}

@(export)
sqlite3_os_end :: proc "c" () -> c.int {
	context = engine.oom_context()
	return SQLITE_OK
}

// sqlite3_activate_cerod is a no-op outside a CEROD build.
@(export)
sqlite3_activate_cerod :: proc "c" (pass_phrase: cstring) {}

// sqlite3_db_cacheflush writes the dirty pages of the page cache: the engine
// writes each commit when it commits, so there is nothing left.
@(export)
sqlite3_db_cacheflush :: proc "c" (handle: rawptr) -> c.int {
	context = engine.oom_context()
	if db_of(handle) == nil do return SQLITE_MISUSE
	return SQLITE_OK
}

// sqlite3_setlk_timeout needs SQLITE_ENABLE_SETLK_TIMEOUT; without it the
// call is accepted and changes nothing, as SQLite's.
@(export)
sqlite3_setlk_timeout :: proc "c" (handle: rawptr, ms: c.int, flags: c.int) -> c.int {
	context = engine.oom_context()
	if db_of(handle) == nil do return SQLITE_MISUSE
	if ms < -1 do return SQLITE_RANGE
	return SQLITE_OK
}

// sqlite3_autovacuum_pages installs a callback that decides how many pages
// an auto_vacuum commit frees; the engine frees them all, so the callback is
// released and the call answers OK.
@(export)
sqlite3_autovacuum_pages :: proc "c" (handle: rawptr, callback: rawptr, arg: rawptr, destructor: Destroy_Callback) -> c.int {
	context = engine.oom_context()
	if db_of(handle) == nil {
		if destructor != nil do destructor(arg)
		return SQLITE_MISUSE
	}
	if destructor != nil do destructor(arg)
	return SQLITE_OK
}

// sqlite3_unlock_notify needs SQLITE_ENABLE_UNLOCK_NOTIFY and a shared
// cache; without one nothing blocks a connection on another's lock, so the
// callback runs at once, as SQLite runs it when nothing is blocking.
Unlock_Callback :: #type proc "c" (args: [^]rawptr, count: c.int)

@(export)
sqlite3_unlock_notify :: proc "c" (handle: rawptr, callback: Unlock_Callback, arg: rawptr) -> c.int {
	context = engine.oom_context()
	if db_of(handle) == nil do return SQLITE_MISUSE
	if callback != nil {
		args := [1]rawptr{arg}
		callback(raw_data(args[:]), 1)
	}
	return SQLITE_OK
}

// --- WAL and snapshots ----------------------------------------------------------
//
// A database here is in rollback-journal mode, where SQLite's WAL calls do
// nothing and its snapshot calls fail (DE-85 brings WAL).

@(export)
sqlite3_wal_autocheckpoint :: proc "c" (handle: rawptr, frames: c.int) -> c.int {
	context = engine.oom_context()
	db := db_of(handle)
	if db == nil do return SQLITE_MISUSE
	db.conn.session.tuning.wal_autocheckpoint = i64(max(frames, 0))
	return SQLITE_OK
}

Wal_Hook :: #type proc "c" (arg: rawptr, db: rawptr, name: cstring, frames: c.int) -> c.int

// sqlite3_wal_hook keeps a callback that never runs: no commit writes a WAL.
@(export)
sqlite3_wal_hook :: proc "c" (handle: rawptr, callback: Wal_Hook, arg: rawptr) -> rawptr {
	context = engine.oom_context()
	return nil
}

@(export)
sqlite3_wal_checkpoint :: proc "c" (handle: rawptr, name: cstring) -> c.int {
	context = engine.oom_context()
	return sqlite3_wal_checkpoint_v2(handle, name, 0, nil, nil)
}

// sqlite3_wal_checkpoint_v2 on a database that is not in WAL mode answers OK
// with -1 frames in the log and -1 checkpointed, as SQLite does; a name no
// database has is SQLITE_ERROR.
@(export)
sqlite3_wal_checkpoint_v2 :: proc "c" (handle: rawptr, name: cstring, mode: c.int, log: ^c.int, checkpointed: ^c.int) -> c.int {
	context = engine.oom_context()
	if log != nil do log^ = -1
	if checkpointed != nil do checkpointed^ = -1
	db := db_of(handle)
	if db == nil do return SQLITE_MISUSE
	if mode < 0 || mode > 3 do return SQLITE_MISUSE
	if name != nil && len(string(name)) > 0 {
		schema := string(name)
		known := strings.equal_fold(schema, "main") || strings.equal_fold(schema, "temp")
		if !known do known = engine.session_attached_get(&db.conn.session, schema) != nil
		if !known {
			set_error(db, strings.concatenate({"unknown database: ", schema}, context.temp_allocator))
			db.last_code, db.last_extended = SQLITE_ERROR, SQLITE_ERROR
			return SQLITE_ERROR
		}
	}
	return SQLITE_OK
}

@(export)
sqlite3_snapshot_get :: proc "c" (handle: rawptr, schema: cstring, snapshot: ^rawptr) -> c.int {
	context = engine.oom_context()
	if snapshot != nil do snapshot^ = nil
	if db_of(handle) == nil do return SQLITE_MISUSE
	return SQLITE_ERROR
}

@(export)
sqlite3_snapshot_open :: proc "c" (handle: rawptr, schema: cstring, snapshot: rawptr) -> c.int {
	context = engine.oom_context()
	if db_of(handle) == nil do return SQLITE_MISUSE
	return SQLITE_ERROR
}

@(export)
sqlite3_snapshot_recover :: proc "c" (handle: rawptr, schema: cstring) -> c.int {
	context = engine.oom_context()
	if db_of(handle) == nil do return SQLITE_MISUSE
	return SQLITE_ERROR
}

@(export)
sqlite3_snapshot_free :: proc "c" (snapshot: rawptr) {}

@(export)
sqlite3_snapshot_cmp :: proc "c" (a: rawptr, b: rawptr) -> c.int {
	context = engine.oom_context()
	return 0
}

// --- Windows directories ---------------------------------------------------------

// sqlite3_win32_set_directory sets the data (1) or temp (2) directory SQLite
// reads relative names against; the engine keeps the names as given, so the
// call is accepted for a known type.
@(export)
sqlite3_win32_set_directory :: proc "c" (kind: c.ulong, path: rawptr) -> c.int {
	context = engine.oom_context()
	if kind != 1 && kind != 2 do return SQLITE_ERROR
	return SQLITE_OK
}

@(export)
sqlite3_win32_set_directory8 :: proc "c" (kind: c.ulong, path: cstring) -> c.int {
	context = engine.oom_context()
	return sqlite3_win32_set_directory(kind, rawptr(path))
}

@(export)
sqlite3_win32_set_directory16 :: proc "c" (kind: c.ulong, path: rawptr) -> c.int {
	context = engine.oom_context()
	return sqlite3_win32_set_directory(kind, path)
}

// --- carray --------------------------------------------------------------------

// sqlite3_carray_bind binds a C array to a parameter for the carray()
// table-valued function. The engine has no carray(), so the binding is
// refused, as SQLite refuses it in a build without SQLITE_ENABLE_CARRAY; the
// destructor still runs.
@(export)
sqlite3_carray_bind :: proc "c" (handle: rawptr, index: c.int, array: rawptr, count: c.int, flags: c.int, destructor: rawptr) -> c.int {
	context = engine.oom_context()
	release_with(array, destructor)
	if stmt_of(handle) == nil do return SQLITE_MISUSE
	return SQLITE_ERROR
}

@(export)
sqlite3_carray_bind_v2 :: proc "c" (handle: rawptr, index: c.int, array: rawptr, count: c.int, flags: c.int, destructor: rawptr, destructor_arg: rawptr) -> c.int {
	context = engine.oom_context()
	if destructor != nil && uintptr(destructor) != ~uintptr(0) do (Destroy_Callback(destructor))(destructor_arg != nil ? destructor_arg : array)
	if stmt_of(handle) == nil do return SQLITE_MISUSE
	return SQLITE_ERROR
}
