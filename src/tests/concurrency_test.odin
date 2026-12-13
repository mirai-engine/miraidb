package tests

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import db "../engine"

// Writers in their own sessions on one store (AUDIT-14 C-1). A write
// transaction reads the rows as of the last commit before it: one that waited
// for the write lock must see what the writers before it committed, or its
// `v = v + 1` overwrites their increments with a stale value.

@(private = "file")
Increment_State :: struct {
	store:  ^db.Store,
	rounds: int,
	errors: int,
}

@(private = "file")
increment_rounds :: proc(data: rawptr) {
	context = db.oom_context()
	state := (^Increment_State)(data)
	session: db.Session
	db.session_init(&session, state.store)
	defer db.session_destroy(&session)
	for _ in 0 ..< state.rounds {
		result, err := db.sql_execute_in(&session, "UPDATE t SET v = v + 1 WHERE id = 1")
		if err.kind != .None {
			sync.atomic_add(&state.errors, 1)
			db.error_free(&err)
		}
		db.sql_result_destroy(&result)
	}
}

@(test)
test_concurrent_writers_do_not_lose_updates :: proc(t: ^testing.T) {
	WRITERS :: 4
	ROUNDS :: 500
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, err.kind == .None, "open: %s", err.message) do return
	defer db.store_close(store)
	for sql in ([]string{"CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)", "INSERT INTO t (id, v) VALUES (1, 0)"}) {
		result, run_err := db.sql_execute(store, sql)
		testing.expectf(t, run_err.kind == .None, "%s: %s", sql, run_err.message)
		db.error_free(&run_err)
		db.sql_result_destroy(&result)
	}
	state := Increment_State{store = store, rounds = ROUNDS}
	threads: [WRITERS]^thread.Thread
	for i in 0 ..< WRITERS do threads[i] = thread.create_and_start_with_data(&state, increment_rounds)
	for i in 0 ..< WRITERS {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}
	testing.expect_value(t, state.errors, 0)
	result, read_err := db.sql_execute(store, "SELECT v FROM t WHERE id = 1")
	defer db.sql_result_destroy(&result)
	if !testing.expectf(t, read_err.kind == .None, "read: %s", read_err.message) do return
	testing.expect_value(t, result.rows[0][0].i, i64(WRITERS * ROUNDS))
}

@(private = "file")
Waiter_State :: struct {
	store:     ^db.Store,
	read_seq:  u64,
	committed: u64,
	// waiting is set once the waiter found the write lock taken.
	waiting:   bool,
}

@(private = "file")
begin_after_wait :: proc(data: rawptr) {
	context = db.oom_context()
	state := (^Waiter_State)(data)
	session: db.Session
	db.session_init(&session, state.store)
	defer db.session_destroy(&session)
	// The session's wait says when the lock was found taken, so the test commits
	// while this thread waits instead of guessing with a sleep (DE-72).
	session.writer_wait = proc(ctx: rawptr, count: int, started: time.Tick) -> bool {
		sync.atomic_store(&(^Waiter_State)(ctx).waiting, true)
		time.sleep(time.Millisecond)
		return true
	}
	session.writer_wait_ctx = state
	tx := db.tx_begin_write_in(&session, may_refuse = true)
	state.read_seq = tx.read_seq
	state.committed = state.store.commit_seq
	db.tx_rollback(tx)
}

// The same, made certain: a write transaction that began while another held
// the write lock reads as of the commit it waited for, not as of the one
// before it.
@(test)
test_a_writer_that_waited_reads_the_commit_before_it :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, err.kind == .None, "open: %s", err.message) do return
	defer db.store_close(store)
	holder: db.Session
	db.session_init(&holder, store)
	defer db.session_destroy(&holder)
	run :: proc(t: ^testing.T, session: ^db.Session, sql: string) {
		result, run_err := db.sql_execute_in(session, sql)
		testing.expectf(t, run_err.kind == .None, "%s: %s", sql, run_err.message)
		db.error_free(&run_err)
		db.sql_result_destroy(&result)
	}
	run(t, &holder, "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)")
	run(t, &holder, "INSERT INTO t (id, v) VALUES (1, 0)")
	tx := db.tx_begin_write_in(&holder)
	_, insert_err := db.tx_insert(tx, "t", {{kind = .Int, i = 2}, {kind = .Int, i = 0}})
	testing.expectf(t, insert_err.kind == .None, "insert: %s", insert_err.message)
	state := Waiter_State{store = store}
	waiter := thread.create_and_start_with_data(&state, begin_after_wait)
	// Commit only once the waiter is waiting for the write lock.
	asked := time.tick_now()
	for !sync.atomic_load(&state.waiting) && time.tick_since(asked) < 30 * time.Second do time.sleep(time.Millisecond)
	testing.expect(t, sync.atomic_load(&state.waiting), "the waiter never waited for the write lock")
	commit_err := db.tx_commit(tx)
	testing.expectf(t, commit_err.kind == .None, "commit: %s", commit_err.message)
	thread.join(waiter)
	thread.destroy(waiter)
	testing.expect_value(t, state.read_seq, state.committed)
}
