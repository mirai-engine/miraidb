package tests

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:thread"

import db "../engine"

// Writers on four threads commit to one store. Their deltas reach the store's
// subscriber in commit order, and each statement answers the sequence its own
// commit took. The publication used to run after the lock was let go, so two
// commits could deliver out of order, and a statement read the store's
// sequence after that, maybe another commit's (AUDIT-14 C-5).

@(private = "file")
Order_State :: struct {
	store:     ^db.Store,
	allocator: runtime.Allocator,
	mutex:     sync.Mutex,
	published: [dynamic]u64,
	answered:  [dynamic]u64,
	errors:    int,
}

@(private = "file")
order_note :: proc(ctx: rawptr, store: ^db.Store, changes: ^db.Commit_Changes) {
	state := (^Order_State)(ctx)
	sync.mutex_lock(&state.mutex)
	append(&state.published, changes.seq)
	sync.mutex_unlock(&state.mutex)
}

@(private = "file")
order_writer :: proc(data: rawptr) {
	context = db.oom_context()
	state := (^Order_State)(data)
	// The rows these inserts allocate are freed when the test closes the
	// store, so they come from the test's allocator.
	context.allocator = state.allocator
	session: db.Session
	db.session_init(&session, state.store)
	defer db.session_destroy(&session)
	for _ in 0 ..< 150 {
		result, err := db.sql_execute_in(&session, "INSERT INTO t (v) VALUES (1)")
		if err.kind != .None {
			sync.atomic_add(&state.errors, 1)
			db.error_free(&err)
		} else {
			sync.mutex_lock(&state.mutex)
			append(&state.answered, result.commit_seq)
			sync.mutex_unlock(&state.mutex)
		}
		db.sql_result_destroy(&result)
	}
}

@(test)
test_commits_publish_in_order :: proc(t: ^testing.T) {
	store, open_err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.store_close(store)
	if err := run_err(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"); !testing.expect(t, db.error_ok(err)) do return
	state := Order_State{store = store, allocator = context.allocator}
	defer delete(state.published)
	defer delete(state.answered)
	store.on_commit = order_note
	store.on_commit_ctx = &state
	threads: [4]^thread.Thread
	for &worker in threads do worker = thread.create_and_start_with_data(&state, order_writer)
	for worker in threads {
		thread.join(worker)
		thread.destroy(worker)
	}
	store.on_commit = nil
	testing.expect_value(t, state.errors, 0)
	testing.expect_value(t, len(state.published), 600)
	for i in 1 ..< len(state.published) {
		if state.published[i] <= state.published[i - 1] {
			testing.expectf(t, false, "delta %d published after %d", state.published[i], state.published[i - 1])
			break
		}
	}
	seen := make(map[u64]bool, context.temp_allocator)
	for seq in state.answered {
		if seq in seen {
			testing.expectf(t, false, "two statements answered commit %d", seq)
			break
		}
		seen[seq] = true
	}
}
