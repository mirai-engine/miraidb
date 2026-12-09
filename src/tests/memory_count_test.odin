package tests

import "core:fmt"
import "core:mem"
import "core:testing"

import db "../engine"

// The counted heap (A6) holds what the engine allocates through it, as the
// tracking allocator sees it: at every point of a workload the counter moved
// by what the tracker says is live, and back to where it was once the store is
// closed. Other tests (the SQLite face's) allocate through the counted heap
// beside this one, so the count compared is this thread's.
@(test)
test_the_counted_heap_counts_what_the_tracker_sees :: proc(t: ^testing.T) {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, db.oom_heap_allocator())
	defer mem.tracking_allocator_destroy(&tracker)
	before := db.memory_thread_used()
	{
		context.allocator = mem.tracking_allocator(&tracker)
		store, err := db.store_open("", {persistent = false})
		if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
		check :: proc(t: ^testing.T, tracker: ^mem.Tracking_Allocator, before: i64, when_: string) {
			testing.expectf(t, db.memory_thread_used() - before == i64(tracker.current_memory_allocated), "%s: counter %d, tracker %d", when_, db.memory_thread_used() - before, tracker.current_memory_allocated)
		}
		check(t, &tracker, before, "opened")
		for sql in ([]string {
			"CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT, n INT)",
			"CREATE INDEX t_n ON t (n)",
			"INSERT INTO t SELECT value, 'row ' || value, value % 7 FROM generate_series(1, 500)",
			"UPDATE t SET v = v || '!' WHERE n = 3",
			"DELETE FROM t WHERE n = 5",
			"SELECT n, count(*), group_concat(v) FROM t GROUP BY n ORDER BY n",
		}) {
			result, run_err := db.sql_execute(store, sql)
			testing.expectf(t, db.error_ok(run_err), "%s: %s", sql, run_err.message)
			db.error_free(&run_err)
			db.sql_result_destroy(&result)
			check(t, &tracker, before, sql)
		}
		testing.expect(t, db.memory_highwater() >= db.memory_used())
		db.store_close(store)
	}
	testing.expect_value(t, tracker.current_memory_allocated, 0)
	testing.expect_value(t, db.memory_thread_used(), before)
}

// The soft limit asks for a release, which the next statement answers by
// dropping the parses and trees a store keeps; the hard limit refuses an
// allocation as the system refuses one, and the statement answers
// Out_Of_Memory, after which the store goes on.
@(test)
test_the_heap_limits_release_and_refuse :: proc(t: ^testing.T) {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, db.oom_heap_allocator())
	defer mem.tracking_allocator_destroy(&tracker)
	// The limits act on this thread alone: the tests beside it are not refused.
	db.memory_scope_limits(true)
	defer db.memory_scope_limits(false)
	defer db.memory_set_soft_limit(0)
	defer db.memory_set_hard_limit(0)
	{
		context.allocator = mem.tracking_allocator(&tracker)
		store, err := db.store_open("", {persistent = false})
		if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
		defer db.store_close(store)
		run :: proc(store: ^db.Store, sql: string) -> db.Error_Kind {
			result, run_err := db.sql_execute(store, sql)
			kind := run_err.kind
			db.error_free(&run_err)
			db.sql_result_destroy(&result)
			return kind
		}
		testing.expect_value(t, run(store, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"), db.Error_Kind.None)
		for i in 0 ..< 8 do run(store, fmt.tprintf("SELECT %d, count(*) FROM t", i))
		testing.expect(t, len(store.statement_cache) >= 8)
		// Released on demand (the store's alone: memory_release would reach the
		// stores of the tests beside this one).
		held := db.memory_thread_used()
		db.store_release_memory(store)
		testing.expect(t, db.memory_thread_used() < held)
		testing.expect_value(t, len(store.statement_cache), 0)
		for i in 0 ..< 8 do run(store, fmt.tprintf("SELECT %d, count(*) FROM t", i))
		// Past the soft limit the next statement releases first.
		db.memory_set_soft_limit(1)
		run(store, "SELECT 'after the limit'")
		testing.expect(t, len(store.statement_cache) <= 1)
		db.memory_set_soft_limit(0)
		// The hard limit refuses: a big insert answers Out_Of_Memory.
		db.memory_set_hard_limit(db.memory_used() + 64 * 1024)
		testing.expect_value(t, run(store, "INSERT INTO t SELECT value, printf('%0500d', value) FROM generate_series(1, 20000)"), db.Error_Kind.Out_Of_Memory)
		db.memory_set_hard_limit(0)
		testing.expect_value(t, run(store, "INSERT INTO t VALUES (1, 'one')"), db.Error_Kind.None)
		result, run_err := db.sql_execute(store, "SELECT count(*) FROM t")
		testing.expect(t, db.error_ok(run_err) && len(result.rows) == 1 && result.rows[0][0].i == 1)
		db.error_free(&run_err)
		db.sql_result_destroy(&result)
	}
}
