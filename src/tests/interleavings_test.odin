package tests

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import db "../engine"

// Interleavings the audit's fixes close, forced instead of left to the
// scheduler (DE-48): a second thread is let in exactly where the old code had
// its window, and each test fails without its fix every time.

@(private = "file")
Note_State :: struct {
	store:     ^db.Store,
	allocator: runtime.Allocator,
}

@(private = "file")
note_from_thread :: proc(data: rawptr) {
	state := (^Note_State)(data)
	context.allocator = state.allocator
	db.store_note_error(state.store, db.errf(.Internal, "the compactor failed"))
}

// The compactor records its failure from its own thread while a statement
// may read or replace the store's last error: the record waits for the lock
// the readers take. It wrote the field without it, and a reader could free the
// message being replaced (AUDIT-14 C-6).
@(test)
test_a_background_error_waits_for_the_lock :: proc(t: ^testing.T) {
	store, open_err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.store_close(store)
	state := Note_State{store = store, allocator = context.allocator}
	sync.mutex_lock(&store.last_error_mutex)
	writer := thread.create_and_start_with_data(&state, note_from_thread)
	time.sleep(50 * time.Millisecond)
	// Still ours: the other thread has not written.
	testing.expect_value(t, store.last_error.kind, db.Error_Kind.None)
	sync.mutex_unlock(&store.last_error_mutex)
	thread.join(writer)
	thread.destroy(writer)
	testing.expect_value(t, db.store_last_error_kind(store), db.Error_Kind.Internal)
}

@(private = "file")
Turn_State :: struct {
	store:     ^db.Store,
	allocator: runtime.Allocator,
	mutex:     sync.Mutex,
	published: [dynamic]u64,
	first:     u64,
	// second_may_start lets the other writer in once the first commit's
	// delta is being handed out; second_returned says its statement is back.
	second_may_start: bool,
	second_returned:  bool,
	errors:           int,
}

@(private = "file")
turn_note :: proc(ctx: rawptr, store: ^db.Store, changes: ^db.Commit_Changes) {
	state := (^Turn_State)(ctx)
	if changes.seq == state.first {
		// The first commit's delta is out to its subscriber, which is slow:
		// the second commit goes in now, and its delta must wait for this one.
		sync.atomic_store(&state.second_may_start, true)
		deadline := time.tick_now()
		for !sync.atomic_load(&state.second_returned) && time.tick_since(deadline) < 300 * time.Millisecond {
			time.sleep(time.Millisecond)
		}
	}
	sync.mutex_lock(&state.mutex)
	append(&state.published, changes.seq)
	sync.mutex_unlock(&state.mutex)
}

@(private = "file")
turn_second :: proc(data: rawptr) {
	context = db.oom_context()
	state := (^Turn_State)(data)
	context.allocator = state.allocator
	for !sync.atomic_load(&state.second_may_start) do time.sleep(time.Millisecond)
	session: db.Session
	db.session_init(&session, state.store)
	defer db.session_destroy(&session)
	result, err := db.sql_execute_in(&session, "INSERT INTO t (v) VALUES (2)")
	if err.kind != .None {
		sync.atomic_add(&state.errors, 1)
		db.error_free(&err)
	}
	db.sql_result_destroy(&result)
	sync.atomic_store(&state.second_returned, true)
}

// A commit made while the one before it is still being handed out waits its
// turn: its delta reaches the subscriber after the earlier one, whatever the
// threads do. The deltas went out after the lock was let go, so a commit that
// came in while a subscriber was slow overtook the one before it (AUDIT-14
// C-5); commit_order_test saw that in one run of three.
@(test)
test_a_later_commit_waits_for_the_delta_before_it :: proc(t: ^testing.T) {
	store, open_err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.store_close(store)
	if err := run_err(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"); !testing.expect(t, db.error_ok(err)) do return
	state := Turn_State{store = store, allocator = context.allocator}
	defer delete(state.published)
	state.first = store.commit_seq + 1
	store.on_commit = turn_note
	store.on_commit_ctx = &state
	second := thread.create_and_start_with_data(&state, turn_second)
	first_err := run_err(t, store, "INSERT INTO t (v) VALUES (1)")
	// A first commit that failed never lets the other writer in.
	sync.atomic_store(&state.second_may_start, true)
	thread.join(second)
	thread.destroy(second)
	store.on_commit = nil
	if !testing.expect(t, db.error_ok(first_err)) do return
	testing.expect_value(t, state.errors, 0)
	testing.expectf(t, len(state.published) == 2 && state.published[0] == state.first && state.published[1] == state.first + 1, "deltas handed out as %v, the first commit was %d", state.published[:], state.first)
}

@(private = "file")
Watch_Turn :: struct {
	watch: ^db.Statement_Watch,
	store: ^db.Store,
	next:  ^thread.Thread,
}

@(private = "file")
watch_next_statement :: proc(data: rawptr) {
	state := (^Watch_Turn)(data)
	db.statement_watch_begin(state.watch, state.store)
}

@(private = "file")
watch_decided :: proc(ctx: rawptr) {
	state := (^Watch_Turn)(ctx)
	// The overdue statement ended and the next one starts right where the
	// watchdog has decided and not yet cancelled.
	state.next = thread.create_and_start_with_data(state, watch_next_statement)
	time.sleep(50 * time.Millisecond)
}

// The watchdog cancels the statement it measured, never one that began after
// it looked: a statement that starts while the watchdog is deciding waits for
// it, and starts clean. Reading the start of one statement and cancelling
// after the next began cancelled a statement that had just started
// (AUDIT-14 C-7).
@(test)
test_the_watchdog_cancels_only_the_statement_it_measured :: proc(t: ^testing.T) {
	store, open_err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.store_close(store)
	watch := db.Statement_Watch{timeout_us = 1000}
	db.statement_watch_begin(&watch, store)
	time.sleep(5 * time.Millisecond)
	turn := Watch_Turn{watch = &watch, store = store}
	watch.decided = watch_decided
	watch.decided_ctx = &turn
	testing.expect(t, db.statement_watch_look(&watch, store), "an overdue statement was not cancelled")
	thread.join(turn.next)
	thread.destroy(turn.next)
	testing.expect(t, !db.store_cancel_requested(store), "the statement that began after the look was cancelled")
	watch.decided = nil
	db.statement_watch_end(&watch)
	testing.expect(t, !db.statement_watch_look(&watch, store), "a look with nothing running cancelled")
}
