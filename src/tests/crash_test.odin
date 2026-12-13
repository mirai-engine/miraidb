package tests

import "core:fmt"
import "core:log"
import "core:strings"
import "core:testing"

import db "../engine"

// The power goes at every step of a workload in turn: the store is created,
// a table made, rows inserted one commit at a time while the log rotates over
// small segments, and the log compacted halfway. Each crash image is reopened.
// The database must open, its rows must be a prefix of the inserts, and with
// synchronous=FULL every commit confirmed before the crash must be there
// (AUDIT-14 D-4 to D-9, DE-37, DE-41).

@(private = "file")
CRASH_ROWS :: 10

@(private = "file")
Crash_Run :: struct {
	opened_at:  u64, // the step count once store_open returned; zero: it failed
	created_at: u64, // once CREATE TABLE was confirmed
	acked:      [CRASH_ROWS]u64, // once each insert was confirmed; zero: refused
	started:    int, // inserts attempted
}

@(private = "file")
crash_workload :: proc(t: ^testing.T, vfs: ^db.Vfs, durability: db.Durability, segment: i64) -> (run: Crash_Run) {
	store, open_err := db.store_open(
		"crash",
		{persistent = true, create = true, durable = true, durability = durability, vfs = vfs, log_segment_bytes = segment},
	)
	if !db.error_ok(open_err) {
		db.error_free(&open_err)
		return
	}
	run.opened_at = db.vfs_crash_steps(vfs)
	if db.error_ok(run_err(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")) {
		run.created_at = db.vfs_crash_steps(vfs)
	}
	for i in 1 ..= CRASH_ROWS {
		run.started = i
		statement := fmt.tprintf("INSERT INTO t VALUES (%d, 'row %d of the crash workload')", i, i)
		if db.error_ok(run_err(t, store, statement)) do run.acked[i - 1] = db.vfs_crash_steps(vfs)
		if i == CRASH_ROWS / 2 {
			compact_err := db.store_compact(store)
			db.error_free(&compact_err)
		}
	}
	db.store_close(store)
	return
}

// crash_check reopens one image and says what is wrong with it, "" when nothing.
@(private = "file")
crash_check :: proc(image: ^db.Vfs, run: Crash_Run, step: u64, durability: db.Durability) -> string {
	before :: proc(at, step: u64) -> bool {return at != 0 && at < step}
	store, open_err := db.store_open("crash", {persistent = true, create = false, durable = false, vfs = image})
	if !db.error_ok(open_err) {
		defer db.error_free(&open_err)
		if before(run.opened_at, step) {
			return fmt.tprintf("the database does not open: %s", open_err.message)
		}
		return ""
	}
	defer db.store_close(store)
	result, query_err := db.sql_execute(store, "SELECT id FROM t ORDER BY id")
	defer db.sql_result_destroy(&result)
	if !db.error_ok(query_err) {
		defer db.error_free(&query_err)
		// synchronous=NORMAL may lose the last commits to a power loss, as
		// SQLite's does: here all of them, the CREATE included.
		if before(run.created_at, step) && durability == .Full {
			return fmt.tprintf("the confirmed table is gone: %s", query_err.message)
		}
		return ""
	}
	for row, i in result.rows {
		if row[0].i != i64(i + 1) do return fmt.tprintf("row %d holds id %d: not a prefix", i + 1, row[0].i)
	}
	count := len(result.rows)
	if count > run.started do return fmt.tprintf("%d rows, %d inserts attempted", count, run.started)
	if durability == .Full {
		confirmed := 0
		for at in run.acked do if before(at, step) do confirmed += 1
		if count < confirmed do return fmt.tprintf("%d rows, %d confirmed before the crash", count, confirmed)
	}
	return ""
}

// crash_sweep crashes the workload at every step in `mode` and reports the
// images that came back wrong.
@(private = "file")
crash_sweep :: proc(t: ^testing.T, mode: db.Crash_Mode, durability: db.Durability, segment: i64) -> (failures: int, steps: u64) {
	{
		vfs := db.vfs_crash_new()
		defer db.vfs_crash_destroy(vfs)
		crash_workload(t, vfs, durability, segment)
		steps = db.vfs_crash_steps(vfs)
	}
	for step in 1 ..= steps {
		vfs := db.vfs_crash_new()
		db.vfs_crash_arm(vfs, step, mode)
		run := crash_workload(t, vfs, durability, segment)
		image := db.vfs_crash_take_image(vfs)
		db.vfs_crash_destroy(vfs)
		if image == nil do continue
		problem := crash_check(image, run, step, durability)
		db.vfs_memory_destroy(image)
		if len(problem) == 0 do continue
		failures += 1
		if failures <= 3 {
			log.infof("%v %v %d, crash before step %d of %d: %s", mode, durability, segment, step, steps, problem)
		}
	}
	return
}

@(test)
test_crash_at_every_step :: proc(t: ^testing.T) {
	report := strings.builder_make(context.temp_allocator)
	// Small segments rotate every commit or two; large ones never do, so the
	// compacted log takes the commits after it.
	for segment in ([?]i64{300, 1 << 20}) {
		for durability in ([?]db.Durability{.Full, .Batched}) {
			for mode in ([?]db.Crash_Mode{.Process, .Power_Meta, .Torn}) {
				failures, steps := crash_sweep(t, mode, durability, segment)
				testing.expect(t, steps > 20, "the workload reaches the disk")
				testing.expectf(t, failures == 0, "%v %v %d: %d of %d crash points broke the database", mode, durability, segment, failures, steps)
				fmt.sbprintf(&report, "%v/%v/%d %d/%d ", mode, durability, segment, failures, steps)
			}
		}
	}
	log.infof("crash sweep: %s", strings.to_string(report))
}
