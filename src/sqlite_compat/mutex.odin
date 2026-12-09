package sqlite_compat

import "core:c"
import "core:sync"

import engine "../engine"

// SQLite's mutexes (S8), as a serialized build hands them out: a dynamic one
// of either kind (SQLITE_MUTEX_FAST, SQLITE_MUTEX_RECURSIVE), and the twelve
// static ones by id (SQLITE_MUTEX_STATIC_MAIN through _VFS3), the same mutex
// for the same id every time. Every one is recursive, which a fast mutex may
// be, and remembers its holder, so sqlite3_mutex_held answers as SQLite's
// debugging build does. sqlite3_db_mutex is the connection's: the engine's
// statements run under their session (A5) and do not take it; it is the
// program's to serialize its own use of the connection.

SQLITE_MUTEX_FAST :: 0
SQLITE_MUTEX_RECURSIVE :: 1
SQLITE_MUTEX_STATIC_MAIN :: 2
SQLITE_MUTEX_STATIC_VFS3 :: 13

Sqlite3_Mutex :: struct {
	lock:   sync.Recursive_Mutex,
	kind:   c.int,
	holder: int,
	depth:  int,
}

@(private = "file")
static_mutexes: [SQLITE_MUTEX_STATIC_VFS3 - SQLITE_MUTEX_STATIC_MAIN + 1]Sqlite3_Mutex

@(export)
sqlite3_mutex_alloc :: proc "c" (kind: c.int) -> ^Sqlite3_Mutex {
	context = engine.oom_context()
	switch kind {
	case SQLITE_MUTEX_FAST, SQLITE_MUTEX_RECURSIVE:
		mutex := new(Sqlite3_Mutex)
		mutex.kind = kind
		return mutex
	case SQLITE_MUTEX_STATIC_MAIN ..= SQLITE_MUTEX_STATIC_VFS3:
		mutex := &static_mutexes[kind - SQLITE_MUTEX_STATIC_MAIN]
		mutex.kind = kind
		return mutex
	}
	return nil
}

// sqlite3_mutex_free frees a dynamic mutex; a static one stays.
@(export)
sqlite3_mutex_free :: proc "c" (mutex: ^Sqlite3_Mutex) {
	context = engine.oom_context()
	if mutex == nil || mutex.kind >= SQLITE_MUTEX_STATIC_MAIN do return
	free(mutex)
}

@(export)
sqlite3_mutex_enter :: proc "c" (mutex: ^Sqlite3_Mutex) {
	if mutex == nil do return
	sync.recursive_mutex_lock(&mutex.lock)
	mutex.holder = sync.current_thread_id()
	mutex.depth += 1
}

@(export)
sqlite3_mutex_try :: proc "c" (mutex: ^Sqlite3_Mutex) -> c.int {
	if mutex == nil do return SQLITE_OK
	if !sync.recursive_mutex_try_lock(&mutex.lock) do return SQLITE_BUSY
	mutex.holder = sync.current_thread_id()
	mutex.depth += 1
	return SQLITE_OK
}

@(export)
sqlite3_mutex_leave :: proc "c" (mutex: ^Sqlite3_Mutex) {
	if mutex == nil do return
	mutex.depth -= 1
	if mutex.depth == 0 do mutex.holder = 0
	sync.recursive_mutex_unlock(&mutex.lock)
}

// sqlite3_mutex_held and sqlite3_mutex_notheld answer whether this thread
// holds the mutex; a NULL mutex is both, as in SQLite.
@(export)
sqlite3_mutex_held :: proc "c" (mutex: ^Sqlite3_Mutex) -> c.int {
	if mutex == nil do return 1
	return mutex.depth > 0 && mutex.holder == sync.current_thread_id() ? 1 : 0
}

@(export)
sqlite3_mutex_notheld :: proc "c" (mutex: ^Sqlite3_Mutex) -> c.int {
	if mutex == nil do return 1
	return mutex.depth > 0 && mutex.holder == sync.current_thread_id() ? 0 : 1
}

// sqlite3_db_mutex is the connection's mutex.
@(export)
sqlite3_db_mutex :: proc "c" (handle: rawptr) -> ^Sqlite3_Mutex {
	context = engine.oom_context()
	db := db_of(handle)
	if db == nil do return nil
	return &db.mutex
}
