package engine

import "base:runtime"
import "core:mem/virtual"
import "core:sync"

// What the engine keeps and can let go of (A6). Each cache a store keeps has
// its bound, and answers a release by dropping what nothing holds:
//
//   statement_cache  STATEMENT_CACHE_SIZE parses, by text (sql_exec.odin)
//   tree_cache       TREE_CACHE_SIZE trees of views, policies, trigger bodies
//   trigger_lists    TRIGGER_LISTS_SIZE lists, by table, event and timing
//   expr_cache       one expression per CHECK, DEFAULT and WHEN text the
//                    schema has: bounded by the schema, and kept, because an
//                    evaluation reads it without the store's lock
//   query arenas     QUERY_ARENA_POOL empty arenas, process-wide
//
// memory_release walks the stores that are open (memory_register) and drops
// those entries; the soft limit asks for it (memory_settle), and so do
// sqlite3_release_memory and sqlite3_db_release_memory.

@(private = "file")
memory_stores: [dynamic]^Store
@(private = "file")
memory_stores_mutex: sync.Mutex

// memory_register records an open store, so a release reaches its caches.
memory_register :: proc(store: ^Store) {
	sync.mutex_lock(&memory_stores_mutex)
	defer sync.mutex_unlock(&memory_stores_mutex)
	// The list is the process's, not any caller's context's.
	if memory_stores == nil do memory_stores = make([dynamic]^Store, 0, 8, runtime.heap_allocator())
	append(&memory_stores, store)
}

// memory_unregister forgets a store that is closing, before its caches go.
memory_unregister :: proc(store: ^Store) {
	sync.mutex_lock(&memory_stores_mutex)
	defer sync.mutex_unlock(&memory_stores_mutex)
	for candidate, i in memory_stores {
		if candidate == store {
			unordered_remove(&memory_stores, i)
			return
		}
	}
}

// memory_release lets go of what the open stores keep and nothing holds, and
// answers how many bytes of the counted heap that gave back. `wanted` is how
// much the caller would like; every cache is dropped either way, as SQLite's
// sqlite3_release_memory frees what it can.
memory_release :: proc(wanted: int) -> int {
	before := memory_used()
	sync.mutex_lock(&memory_stores_mutex)
	for store in memory_stores do store_release_memory(store)
	sync.mutex_unlock(&memory_stores_mutex)
	query_arena_trim()
	return int(max(before - memory_used(), 0))
}

// store_release_memory drops what one store keeps that nothing holds: the
// parses and trees no statement has out, and the trigger lists (a statement
// copies the one it reads).
store_release_memory :: proc(store: ^Store) {
	// A map is not changed while it is walked: the keys to drop are listed
	// first.
	idle := make([dynamic]string, 0, 16, context.temp_allocator)
	sync.mutex_lock(&store.statement_cache_mutex)
	for key, entry in store.statement_cache do if !entry.running do append(&idle, key)
	for key in idle {
		stored, entry := delete_key(&store.statement_cache, key)
		delete(stored)
		query_destroy(entry.query)
		free(entry.query)
	}
	sync.mutex_unlock(&store.statement_cache_mutex)
	clear(&idle)
	sync.mutex_lock(&store.tree_cache_mutex)
	for key, entry in store.tree_cache do if !entry.running do append(&idle, key)
	for key in idle {
		stored, entry := delete_key(&store.tree_cache, key)
		delete(stored, store.alloc)
		query_destroy(entry.query)
		free(entry.query, store.alloc)
	}
	sync.mutex_unlock(&store.tree_cache_mutex)
	trigger_lists_clear(store)
}

// query_arena_trim gives back the empty arenas the parser keeps for the next
// statement.
query_arena_trim :: proc() {
	sync.mutex_lock(&query_arena_mutex)
	defer sync.mutex_unlock(&query_arena_mutex)
	for i in 0 ..< query_arena_count {
		virtual.arena_destroy(&query_arena_pool[i])
		query_arena_pool[i] = {}
	}
	query_arena_count = 0
}
