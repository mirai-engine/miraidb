package engine

import "core:mem"
import "core:strings"
import "core:sync"

// The trees a statement reads beside its own (A1.8f): a view's query and a
// policy's predicate are kept by their text for a catalog generation, as the
// statement cache keeps a query's, instead of being parsed again at every run
// that reads them (a view's text was parsed by the resolver, the planner and
// the run that materializes it, three times a statement).
//
// A kept tree is one holder's at a time (`running`): a use nested inside another
// of the same tree, or on another thread, parses its own, which is not kept.
// The resolver's trees are kept apart from the ones a run reads (Tree_Use): a
// resolution rewrites the names in the tree it walks, and a run reads a view's
// tree as it was written.
//
// What a tree holds depends on its text alone; what a resolution wrote into it
// depends on the catalog, so a tree is kept for the generation it was used at
// (tx_catalog_generation). A transaction that sees another catalog (one it
// changed, one that began before a change) parses its own and keeps none.

// TREE_CACHE_SIZE is how many trees a store keeps; past it, a tree is parsed
// for its run and freed.
TREE_CACHE_SIZE :: 64

Tree_Use :: enum u8 {
	// View is a view's query as a run reads it: the planner prices it and the
	// run materializes it.
	View,
	// View_Columns is a view's query as the resolver walks it for its columns.
	View_Columns,
	// Policy is a policy's predicate, as `SELECT 1 FROM t WHERE (...)`.
	Policy,
	// Trigger_Body is one statement of a trigger's body, kept by its table
	// too: NEW and OLD name another table's row in a trigger of another.
	Trigger_Body,
	// Internal is a statement the engine runs on its own catalog (the
	// triggers a write fires), by its text.
	Internal,
}

Tree_Entry :: struct {
	query:      ^Query,
	running:    bool,
	generation: u64,
}

// Kept_Tree is a tree taken from the cache, to give back (tree_give). Its key
// is the holder's, in the heap, until tree_give hands it to the cache or frees
// it: a holder may outlive the temporary memory of the statement that took it.
Kept_Tree :: struct {
	key:   string,
	query: ^Query,
	// store is the store whose cache the tree goes back to; nil for a tree of
	// its own (a connection with functions or collations of its own resolves
	// to them, so its trees are not the store's to keep).
	store: ^Store,
	// alloc is what the key and the Query were allocated with, and are freed
	// with: the store's, never the context's, which inside a function call is
	// the transaction's arena (DE-25).
	alloc: mem.Allocator,
}

// tree_cache_store is the store whose cache a transaction's trees come from
// and go back to: none for a connection with a registry of its own.
@(private)
tree_cache_store :: proc(tx: ^Tx) -> ^Store {
	if tx == nil || !session_shares_caches(tx_session(tx)) do return nil
	return tx.store
}

@(private)
tree_key :: proc(use: Tree_Use, text: string, scope := "", alloc := context.allocator) -> string {
	prefix := [Tree_Use]string {
		.View         = "v\x00",
		.View_Columns = "r\x00",
		.Policy       = "p\x00",
		.Trigger_Body = "t\x00",
		.Internal     = "i\x00",
	}
	return strings.concatenate({prefix[use], scope, "\x00", text}, alloc)
}

// tree_parse is the tree of `text` for `use`: the store's kept one when it is
// there for the transaction's generation and nobody holds it, else a parse of
// its own. The caller gives it back with tree_give, under the same key.
tree_parse :: proc(tx: ^Tx, use: Tree_Use, text: string, scope := "") -> (tree: Kept_Tree, err: Error) {
	// A tree the store keeps outlives the statement, and a statement may parse
	// one inside a function call, where context.allocator is the transaction's
	// arena: the key, the Query and the cache's map are the store's. A kept
	// tree allocated in the arena was overwritten when the arena was reused,
	// and a policy then read as "not a predicate" (DE-25).
	tree.alloc = tx != nil && tx.store != nil ? tx.store.alloc : context.allocator
	tree.key = tree_key(use, text, scope, tree.alloc)
	store := tree_cache_store(tx)
	tree.store = store
	if generation, holds := tx_catalog_generation(tx); holds && store != nil {
		sync.mutex_lock(&store.tree_cache_mutex)
		entry, found := &store.tree_cache[tree.key]
		if found && !entry.running {
			if entry.generation == generation {
				entry.running = true
				tree.query = entry.query
				sync.mutex_unlock(&store.tree_cache_mutex)
				return tree, ERROR_NONE
			}
			// Kept for another catalog: what a resolution wrote in it is stale.
			key, dropped := delete_key(&store.tree_cache, tree.key)
			delete(key, store.alloc)
			query_destroy(dropped.query)
			free(dropped.query, store.alloc)
		}
		sync.mutex_unlock(&store.tree_cache_mutex)
	}
	parsed, parse_err := sql_parse(text)
	if parse_err.kind != .None {
		query_destroy(&parsed)
		delete(tree.key, tree.alloc)
		return {}, parse_err
	}
	tree.query = new(Query, tree.alloc)
	tree.query^ = parsed
	return tree, ERROR_NONE
}

// tree_give hands a tree back: the store keeps it for the transaction's
// generation, or it is freed (a full cache, a transaction whose catalog is its
// own, a tree another holder's parse took the place of).
tree_give :: proc(tx: ^Tx, tree: Kept_Tree) {
	if tree.query == nil {
		delete(tree.key, tree.alloc)
		return
	}
	store := tree.store
	generation, holds := tx_catalog_generation(tx)
	if store != nil {
		sync.mutex_lock(&store.tree_cache_mutex)
		entry, found := &store.tree_cache[tree.key]
		if found && entry.query == tree.query {
			if holds && entry.generation == generation {
				entry.running = false
				sync.mutex_unlock(&store.tree_cache_mutex)
				delete(tree.key, tree.alloc)
				return
			}
			key, _ := delete_key(&store.tree_cache, tree.key)
			delete(key, store.alloc)
		} else if !found && holds && len(store.tree_cache) < TREE_CACHE_SIZE && tree.alloc == store.alloc {
			// The map takes the holder's key, and is the store's too.
			if store.tree_cache == nil do store.tree_cache = make(map[string]Tree_Entry, 8, store.alloc)
			store.tree_cache[tree.key] = Tree_Entry{query = tree.query, generation = generation}
			sync.mutex_unlock(&store.tree_cache_mutex)
			return
		}
		sync.mutex_unlock(&store.tree_cache_mutex)
	}
	delete(tree.key, tree.alloc)
	query_destroy(tree.query)
	free(tree.query, tree.alloc)
}

// tree_cache_clear frees every tree the store keeps.
tree_cache_clear :: proc(store: ^Store) {
	sync.mutex_lock(&store.tree_cache_mutex)
	defer sync.mutex_unlock(&store.tree_cache_mutex)
	for key, entry in store.tree_cache {
		delete(key, store.alloc)
		query_destroy(entry.query)
		free(entry.query, store.alloc)
	}
	delete(store.tree_cache)
	store.tree_cache = nil
}
