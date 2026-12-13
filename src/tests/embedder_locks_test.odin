package tests

// Locks an embedder meets with threads (R2.5, DE-47, DE-49): each case runs
// the call on a thread of its own and gives it a bounded time, so a deadlock
// fails the test instead of hanging the suite.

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
