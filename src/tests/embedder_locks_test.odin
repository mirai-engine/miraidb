package tests

// Locks an embedder meets with threads (R2.5, DE-47, DE-49): each case runs
// the call on a thread of its own and gives it a bounded time, so a deadlock
// fails the test instead of hanging the suite.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import db "../engine"

// locks_shared_context is the allocator every thread of a test shares, with
// the test's logger kept: testing reports a failed expectation through it.
@(private = "file")
locks_shared_context :: proc() -> runtime.Context {
	ctx := db.oom_context()
	ctx.logger = context.logger
	return ctx
}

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

@(private = "file")
Kept_Readers :: struct {
	store:      ^db.Store,
	stop:       i32,
	mismatches: i32,
	reads:      i32,
}

// The catalog a .sqlite file kept is rebuilt when a schema change rewrites
// the file, under the store's lock held shared, which readers of
// sqlite_schema hold too: they read another table's text, a truncated one, or
// freed memory (CON-3). The list has its own lock now, and the rows a reader
// makes are copies.
@(test)
test_sqlite_schema_reads_while_the_kept_catalog_is_rebuilt :: proc(t: ^testing.T) {
	// Every thread on one allocator, as a program's are: a table version a
	// reader drops last is freed on the reader's thread. The test's logger
	// stays, which is how a failed expectation is told.
	context = locks_shared_context()
	path :: "_test_locks_kept.sqlite"
	os.remove(path)
	os.remove(path + "-journal")
	defer os.remove(path)
	defer os.remove(path + "-journal")
	testing.expect(t, db.sqlite_create_empty_file(path))
	conn, err := db.embed_open(path)
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	for i in 0 ..< 20 do run_done(t, conn.store, fmt.tprintf("CREATE TABLE base%d (a INTEGER PRIMARY KEY, b TEXT, c_%d INTEGER)", i, i))
	state := Kept_Readers{store = conn.store}
	readers: [3]^thread.Thread
	for &reader in readers {
		reader = thread.create_and_start_with_data(&state, proc(data: rawptr) {
			state := (^Kept_Readers)(data)
			context = db.oom_context()
			for sync.atomic_load(&state.stop) == 0 {
				result, err := db.sql_execute(state.store, "SELECT name, sql FROM sqlite_schema WHERE type = 'table'")
				if db.error_ok(err) {
					for row in result.rows {
						name := row[0].kind == .String ? row[0].s : ""
						sql := row[1].kind == .String ? row[1].s : ""
						if len(name) > 0 && !strings.contains(sql, name) do sync.atomic_add(&state.mismatches, 1)
					}
				}
				db.sql_result_destroy(&result)
				db.error_free(&err)
				sync.atomic_add(&state.reads, 1)
			}
		})
	}
	deadline := time.tick_add(time.tick_now(), 2 * time.Second)
	for n := 0; time.tick_diff(time.tick_now(), deadline) > 0; n += 1 {
		run_done(t, conn.store, fmt.tprintf("CREATE TABLE churn%d (a INTEGER PRIMARY KEY, b TEXT)", n))
		run_done(t, conn.store, fmt.tprintf("DROP TABLE churn%d", n))
	}
	sync.atomic_store(&state.stop, 1)
	for reader in readers {
		thread.join(reader)
		thread.destroy(reader)
	}
	testing.expect(t, sync.atomic_load(&state.reads) > 0, "the readers read")
	testing.expect_value(t, sync.atomic_load(&state.mismatches), i32(0))
}

@(private = "file")
Stats_Readers :: struct {
	store:  ^db.Store,
	stop:   i32,
	reads:  i32,
	errors: i32,
}

// ANALYZE installs a table's statistics, freeing the ones it replaces, while
// a statement plans from them without the store's lock: the planner read
// freed columns (DE-47). The map has its own lock now, and a plan reads a
// copy.
@(test)
test_queries_plan_while_analyze_replaces_the_statistics :: proc(t: ^testing.T) {
	context = locks_shared_context()
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE t (a INTEGER PRIMARY KEY, b INTEGER, c TEXT)")
	run_done(t, store, "CREATE INDEX t_b ON t (b)")
	run_done(t, store, "CREATE INDEX t_c ON t (c)")
	run_done(t, store, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) INSERT INTO t SELECT i, i % 37, 'v' || (i % 101) FROM n")
	run_done(t, store, "ANALYZE")
	// What a plan reads is its own: the columns the store keeps go with the
	// next ANALYZE.
	{
		seen, has := db.stats_get(store, "t")
		kept := store.stats["t"]
		if testing.expect(t, has && len(seen.columns) > 0 && len(kept.columns) == len(seen.columns), "t has statistics") {
			testing.expect(t, raw_data(seen.columns) != raw_data(kept.columns), "stats_get hands out a copy, not the store's columns")
		}
	}
	state := Stats_Readers{store = store}
	readers: [3]^thread.Thread
	for &reader in readers {
		reader = thread.create_and_start_with_data(&state, proc(data: rawptr) {
			state := (^Stats_Readers)(data)
			context = db.oom_context()
			for sync.atomic_load(&state.stop) == 0 {
				result, err := db.sql_execute(state.store, "SELECT count(*) FROM t WHERE b = 5 AND c > 'v50' AND a > 10")
				if !db.error_ok(err) do sync.atomic_add(&state.errors, 1)
				db.sql_result_destroy(&result)
				db.error_free(&err)
				sync.atomic_add(&state.reads, 1)
			}
		})
	}
	deadline := time.tick_add(time.tick_now(), 2 * time.Second)
	for time.tick_diff(time.tick_now(), deadline) > 0 do run_done(t, store, "ANALYZE")
	sync.atomic_store(&state.stop, 1)
	for reader in readers {
		thread.join(reader)
		thread.destroy(reader)
	}
	testing.expect(t, sync.atomic_load(&state.reads) > 0, "the readers read")
	testing.expect_value(t, sync.atomic_load(&state.errors), i32(0))
}

@(private = "file")
Pragma_Readers :: struct {
	store:  ^db.Store,
	stop:   i32,
	reads:  i32,
	wrong:  i32,
}

// PRAGMA page_size, page_count and synchronous read the header table and the
// log's level while a writer changes the header: they read under the store's
// lock, which a `defer` inside an `if` used to let go before the read (DE-47).
@(test)
test_pragma_reads_while_the_header_changes :: proc(t: ^testing.T) {
	context = locks_shared_context()
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE t (a INTEGER PRIMARY KEY)")
	state := Pragma_Readers{store = store}
	readers: [3]^thread.Thread
	for &reader in readers {
		reader = thread.create_and_start_with_data(&state, proc(data: rawptr) {
			state := (^Pragma_Readers)(data)
			context = db.oom_context()
			for sync.atomic_load(&state.stop) == 0 {
				for sql in ([]string{"PRAGMA page_size", "PRAGMA page_count", "PRAGMA synchronous"}) {
					result, err := db.sql_execute(state.store, sql)
					ok := db.error_ok(err) && len(result.rows) == 1 && len(result.rows[0]) == 1 && result.rows[0][0].kind == .Int
					if ok && sql == "PRAGMA page_size" do ok = result.rows[0][0].i == 4096
					if !ok do sync.atomic_add(&state.wrong, 1)
					db.sql_result_destroy(&result)
					db.error_free(&err)
				}
				sync.atomic_add(&state.reads, 1)
			}
		})
	}
	deadline := time.tick_add(time.tick_now(), time.Second)
	for n := 0; time.tick_diff(time.tick_now(), deadline) > 0; n += 1 {
		run_done(t, store, fmt.tprintf("PRAGMA user_version = %d", n))
		run_done(t, store, n % 2 == 0 ? "PRAGMA synchronous = FULL" : "PRAGMA synchronous = NORMAL")
	}
	sync.atomic_store(&state.stop, 1)
	for reader in readers {
		thread.join(reader)
		thread.destroy(reader)
	}
	testing.expect(t, sync.atomic_load(&state.reads) > 0, "the readers read")
	testing.expect_value(t, sync.atomic_load(&state.wrong), i32(0))
}

@(private = "file")
Session_Readers :: struct {
	store: ^db.Store,
	stop:  i32,
	reads: i32,
	wrong: i32,
}

// The store's default session is every sql_execute(store, ...)'s, from any
// thread: one thread's ATTACH, DETACH and store_set_identity meet another's
// statement, which reads the attached map and the identity under the
// session's guard (CON-8). A torn identity would mix the two bytes.
@(test)
test_the_default_session_changes_while_other_threads_read_it :: proc(t: ^testing.T) {
	context = locks_shared_context()
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	state := Session_Readers{store = store}
	readers: [3]^thread.Thread
	for &reader in readers {
		reader = thread.create_and_start_with_data(&state, proc(data: rawptr) {
			state := (^Session_Readers)(data)
			context = db.oom_context()
			for sync.atomic_load(&state.stop) == 0 {
				result, err := db.sql_execute(state.store, "SELECT current_identity()")
				if db.error_ok(err) && len(result.rows) == 1 && result.rows[0][0].kind == .Identity {
					seen := db.value_identity_of(result.rows[0][0])
					for b in seen do if b != seen[0] do sync.atomic_add(&state.wrong, 1)
				} else {
					sync.atomic_add(&state.wrong, 1)
				}
				db.sql_result_destroy(&result)
				db.error_free(&err)
				// The name is looked up, never read: a DETACH may close it.
				probe, probe_err := db.sql_execute(state.store, "PRAGMA aux.page_size")
				db.sql_result_destroy(&probe)
				db.error_free(&probe_err)
				sync.atomic_add(&state.reads, 1)
			}
		})
	}
	one, two: db.Identity
	for i in 0 ..< len(one) {
		one[i] = 0x11
		two[i] = 0x22
	}
	deadline := time.tick_add(time.tick_now(), time.Second)
	for n := 0; time.tick_diff(time.tick_now(), deadline) > 0; n += 1 {
		db.store_set_identity(store, n % 2 == 0 ? one : two)
		run_done(t, store, "ATTACH ':memory:' AS other")
		run_done(t, store, "DETACH other")
	}
	sync.atomic_store(&state.stop, 1)
	for reader in readers {
		thread.join(reader)
		thread.destroy(reader)
	}
	testing.expect(t, sync.atomic_load(&state.reads) > 0, "the readers read")
	testing.expect_value(t, sync.atomic_load(&state.wrong), i32(0))
}
