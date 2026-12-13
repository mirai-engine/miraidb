package tests

// Locks an embedder meets with threads (R2.5, DE-47, DE-49): each case runs
// the call on a thread of its own and gives it a bounded time, so a deadlock
// fails the test instead of hanging the suite.

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import db "../engine"

@(private = "file")
locks_wait :: proc(flag: ^i32, seconds: int) -> bool {
	for _ in 0 ..< seconds * 100 {
		if sync.atomic_load(flag) != 0 do return true
		time.sleep(10 * time.Millisecond)
	}
	return false
}

@(private = "file")
Read_At_Job :: struct {
	store: ^db.Store,
	seq:   u64,
	done:  i32,
}

// A read pinned at a sequence on a store with paged tables: tx_begin_read
// holds the shared lock for the whole read there, and tx_begin_read_at took
// it a second time and waited on itself (CON-5).
@(test)
test_a_pinned_read_of_a_paged_store_does_not_wait_on_itself :: proc(t: ^testing.T) {
	path :: "_test_locks_read_at"
	db.remove_tree(path)
	defer db.remove_tree(path)
	store, err := db.store_open(path, {persistent = true, create = true, durable = false, paged_tables = true, page_frames = 8})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE t (a INTEGER PRIMARY KEY, b TEXT)")
	run_done(t, store, "INSERT INTO t VALUES (1, 'x')")
	job := Read_At_Job{store = store, seq = store.commit_seq}
	worker := thread.create_and_start_with_data(&job, proc(data: rawptr) {
		job := (^Read_At_Job)(data)
		tx := db.tx_begin_read_at(job.store, job.seq)
		db.tx_end(tx)
		sync.atomic_store(&job.done, 1)
	})
	if !testing.expect(t, locks_wait(&job.done, 3), "tx_begin_read_at returned within 3 s") do return
	thread.join(worker)
	thread.destroy(worker)
	// The lock went with the read: a write goes through.
	run_done(t, store, "INSERT INTO t VALUES (2, 'y')")
}

@(private = "file")
Callback_Commit :: struct {
	store:       ^db.Store,
	in_callback: i32,
	once:        i32,
	main_done:   i32,
	nested_done: i32,
	writer_done: i32,
	heard:       i32,
	// ctx is the test's context, so what the threads allocate is the test's
	// allocator's to count and free.
	ctx:         runtime.Context,
}

@(private = "file")
callback_commit_state: ^Callback_Commit

// A subscriber that commits from its callback while another thread writes:
// the commit held a recursive mutex for its deltas and the subscriber's
// commit asked for the writer, while the other thread held the writer and
// asked for that mutex; the three threads hung (DE-49, CON-4). The deltas go
// out through a queue now, in commit order, and every commit returns.
@(test)
test_a_subscriber_that_commits_from_its_callback_does_not_hang_a_writer :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE t (a INTEGER PRIMARY KEY)")
	run_done(t, store, "CREATE TABLE audit (a INTEGER)")
	state := Callback_Commit{store = store, ctx = context}
	callback_commit_state = &state
	defer callback_commit_state = nil
	store.on_commit = proc(ctx: rawptr, store: ^db.Store, changes: ^db.Commit_Changes) {
		state := callback_commit_state
		sync.atomic_add(&state.heard, 1)
		if sync.atomic_add(&state.once, 1) != 0 do return
		sync.atomic_store(&state.in_callback, 1)
		time.sleep(300 * time.Millisecond)
		result, err := db.sql_execute(store, "INSERT INTO audit VALUES (1)")
		db.sql_result_destroy(&result)
		db.error_free(&err)
		sync.atomic_store(&state.nested_done, 1)
	}
	defer store.on_commit = nil
	writer := thread.create_and_start_with_data(&state, proc(data: rawptr) {
		state := (^Callback_Commit)(data)
		context = state.ctx
		for sync.atomic_load(&state.in_callback) == 0 do time.sleep(time.Millisecond)
		result, err := db.sql_execute(state.store, "INSERT INTO t VALUES (2)")
		db.sql_result_destroy(&result)
		db.error_free(&err)
		sync.atomic_store(&state.writer_done, 1)
	})
	committer := thread.create_and_start_with_data(&state, proc(data: rawptr) {
		state := (^Callback_Commit)(data)
		context = state.ctx
		result, err := db.sql_execute(state.store, "INSERT INTO t VALUES (1)")
		db.sql_result_destroy(&result)
		db.error_free(&err)
		sync.atomic_store(&state.main_done, 1)
	})
	all_done := locks_wait(&state.main_done, 5) && locks_wait(&state.writer_done, 5) && locks_wait(&state.nested_done, 5)
	if !testing.expect(t, all_done, "the three commits returned within 5 s") do return
	thread.join(writer)
	thread.join(committer)
	thread.destroy(writer)
	thread.destroy(committer)
	// Every commit was heard: the two inserts into t and the callback's own.
	testing.expect_value(t, sync.atomic_load(&state.heard), i32(3))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM t").i, i64(2))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM audit").i, i64(1))
}

@(private = "file")
Nested_Index :: struct {
	store:  ^db.Store,
	nested: bool,
	calls:  i32,
	done:   i32,
	err:    db.Error_Kind,
	ctx:    runtime.Context,
}

// A function an expression index calls that evaluates the same index again,
// on its thread: the index's scratch was guarded by a mutex held while the
// expression ran, which was not recursive, so the thread waited on itself;
// between two threads the same mutex made a cycle with the store's lock
// (CON-6). The values live in the thread's own scratch now, nesting.
@(test)
test_an_index_expression_may_evaluate_its_index_again :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	state := Nested_Index{store = store, ctx = context}
	reenter :: proc(args: []db.Value, user: rawptr) -> (db.Value, db.Error) {
		state := (^Nested_Index)(user)
		sync.atomic_add(&state.calls, 1)
		if !state.nested {
			state.nested = true
			defer state.nested = false
			table := state.store.tables["t"]
			if table != nil && len(table.indexes) > 0 {
				again := db.index_part_values(table, 0, []db.Value{db.value_int(7)}, context.temp_allocator)
				_ = again
			}
		}
		return args[0], db.ERROR_NONE
	}
	testing.expect(t, db.error_ok(db.store_register_function(store, "reenter", 1, reenter, &state)))
	run_done(t, store, "CREATE TABLE t (a INTEGER)")
	run_done(t, store, "CREATE INDEX t_reenter ON t (reenter(a))")
	worker := thread.create_and_start_with_data(&state, proc(data: rawptr) {
		state := (^Nested_Index)(data)
		context = state.ctx
		result, err := db.sql_execute(state.store, "INSERT INTO t VALUES (1)")
		db.sql_result_destroy(&result)
		state.err = err.kind
		db.error_free(&err)
		sync.atomic_store(&state.done, 1)
	})
	if !testing.expect(t, locks_wait(&state.done, 3), "the insert returned within 3 s") do return
	thread.join(worker)
	thread.destroy(worker)
	testing.expect_value(t, state.err, db.Error_Kind.None)
	testing.expect(t, sync.atomic_load(&state.calls) >= 2, "the function ran, and ran again inside itself")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM t WHERE reenter(a) = 1").i, i64(1))
}
