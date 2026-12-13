package sqlite_compat

import "core:c"
import "core:sync"

import engine "../engine"

// SQLite's memory counters and heap limits over the engine's counted heap
// (A6). The count is the process's, as SQLite's is: what the engine holds on
// its heap now, and the most it held. The limits act as SQLite's do: past the
// soft one what the stores keep and nothing holds is released, and past the
// hard one an allocation is refused and the statement answers SQLITE_NOMEM.

@(export)
sqlite3_memory_used :: proc "c" () -> i64 {
	return engine.memory_used()
}

// sqlite3_memory_highwater answers the most held since the last reset, and
// resets it to what is held now when asked.
@(export)
sqlite3_memory_highwater :: proc "c" (reset: c.int) -> i64 {
	return engine.memory_highwater(reset != 0)
}

// sqlite3_soft_heap_limit64 sets the soft limit and answers the one before:
// zero removes it, a negative argument only asks. A hard limit keeps it from
// being removed or raised past it, and what is held past it is released.
@(export)
sqlite3_soft_heap_limit64 :: proc "c" (limit: i64) -> i64 {
	context = engine.oom_context()
	return engine.memory_set_soft_limit(limit)
}

// sqlite3_soft_heap_limit is the old spelling: a negative argument is zero.
@(export)
sqlite3_soft_heap_limit :: proc "c" (limit: c.int) {
	context = engine.oom_context()
	engine.memory_set_soft_limit(i64(max(limit, 0)))
}

// sqlite3_hard_heap_limit64 sets the hard limit and answers the one before:
// zero removes it, a negative argument only asks. The soft limit comes down to
// it.
@(export)
sqlite3_hard_heap_limit64 :: proc "c" (limit: i64) -> i64 {
	return engine.memory_set_hard_limit(limit)
}

// sqlite3_release_memory lets go of what the open databases keep and nothing
// holds, and answers how many bytes that gave back. SQLite built without
// SQLITE_ENABLE_MEMORY_MANAGEMENT answers zero and frees nothing; the engine
// always has something it can let go of.
@(export)
sqlite3_release_memory :: proc "c" (wanted: c.int) -> c.int {
	context = engine.oom_context()
	return c.int(engine.memory_release(int(max(wanted, 0))))
}

// sqlite3_db_release_memory lets go of what one connection's database keeps.
@(export)
sqlite3_db_release_memory :: proc "c" (handle: rawptr) -> c.int {
	context = engine.oom_context()
	db := db_of(handle)
	if db == nil do return SQLITE_MISUSE
	engine.store_release_memory(db.conn.store)
	return SQLITE_OK
}

// sqlite3_memory_alarm is deprecated in SQLite, which keeps it as a no-op
// answering SQLITE_OK.
@(export)
sqlite3_memory_alarm :: proc "c" (callback: proc "c" (arg: rawptr, used: i64, size: c.int), arg: rawptr, threshold: i64) -> c.int {
	return SQLITE_OK
}

// sqlite3_is_interrupted reports an interrupt asked of the connection
// (sqlite3_interrupt) that its next statement has not cleared yet, which is
// its session's (A5).
@(export)
sqlite3_is_interrupted :: proc "c" (handle: rawptr) -> c.int {
	context = engine.oom_context()
	db := db_of_unlocked(handle)
	if db == nil do return 0
	return sync.atomic_load(&db.conn.session.cancelled) ? 1 : 0
}
