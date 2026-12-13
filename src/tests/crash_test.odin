package tests

import "core:fmt"
import "core:log"
import "core:os"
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
crash_workload :: proc(t: ^testing.T, vfs: ^db.Vfs, durability: db.Durability, segment: i64, grouped: bool) -> (run: Crash_Run) {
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
	if grouped do run_err(t, store, "CREATE TABLE pad (id INTEGER PRIMARY KEY, v TEXT)")
	for i in 1 ..= CRASH_ROWS {
		run.started = i
		statement := fmt.tprintf("INSERT INTO t VALUES (%d, 'row %d of the crash workload')", i, i)
		if grouped {
			if crash_group(store, i) do run.acked[i - 1] = db.vfs_crash_steps(vfs)
		} else if db.error_ok(run_err(t, store, statement)) {
			run.acked[i - 1] = db.vfs_crash_steps(vfs)
		}
		if i == CRASH_ROWS / 2 {
			compact_err := db.store_compact(store)
			db.error_free(&compact_err)
		}
	}
	db.store_close(store)
	return
}

// crash_group commits a row of t and one of pad as one group, as the commit
// queue does: two records, one sync at the end, and with small segments the
// second record opens a new segment while the first is not synced yet. (Two
// prepared inserts into one table collide on their row ids: DE-46.)
@(private = "file")
crash_group :: proc(store: ^db.Store, id: int) -> bool {
	prepared: [2]^db.Prepared_Tx
	defer for p in prepared do if p != nil do db.prepared_destroy(p)
	for table, i in ([2]string{"t", "pad"}) {
		tx := db.tx_begin_write(store)
		statement := fmt.tprintf("INSERT INTO %s VALUES (%d, 'row %d of the crash workload')", table, id, id)
		result, err := db.sql_execute_in_tx(tx, statement)
		db.sql_result_destroy(&result)
		if !db.error_ok(err) {
			db.error_free(&err)
			db.tx_rollback(tx)
			return false
		}
		prepare_err: db.Error
		prepared[i], prepare_err = db.tx_prepare(tx)
		if !db.error_ok(prepare_err) {
			db.error_free(&prepare_err)
			return false
		}
	}
	_, commit_err := db.store_commit_prepared(store, prepared[:])
	defer db.error_free(&commit_err)
	return db.error_ok(commit_err)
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
crash_sweep :: proc(t: ^testing.T, mode: db.Crash_Mode, durability: db.Durability, segment: i64, grouped := false) -> (failures: int, steps: u64) {
	{
		vfs := db.vfs_crash_new()
		defer db.vfs_crash_destroy(vfs)
		crash_workload(t, vfs, durability, segment, grouped)
		steps = db.vfs_crash_steps(vfs)
	}
	for step in 1 ..= steps {
		vfs := db.vfs_crash_new()
		db.vfs_crash_arm(vfs, step, mode)
		run := crash_workload(t, vfs, durability, segment, grouped)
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
			for mode in db.Crash_Mode {
				failures, steps := crash_sweep(t, mode, durability, segment)
				testing.expect(t, steps > 20, "the workload reaches the disk")
				testing.expectf(t, failures == 0, "%v %v %d: %d of %d crash points broke the database", mode, durability, segment, failures, steps)
				fmt.sbprintf(&report, "%v/%v/%d %d/%d ", mode, durability, segment, failures, steps)
			}
		}
	}
	// Group commits sync once per group, over the same small segments.
	for mode in db.Crash_Mode {
		failures, steps := crash_sweep(t, mode, .Full, 300, grouped = true)
		testing.expectf(t, failures == 0, "%v grouped: %d of %d crash points broke the database", mode, failures, steps)
		fmt.sbprintf(&report, "%v/grouped %d/%d ", mode, failures, steps)
	}
	log.infof("crash sweep: %s", strings.to_string(report))
}

// A failed fsync may have lost pages the kernel then forgets about, so a later
// fsync that succeeds proves nothing. The store refuses every commit after the
// first failed sync, compaction included, until it is reopened; the reopened
// database holds what was confirmed and not the commit that failed
// (AUDIT-14 D-10).
@(test)
test_failed_sync_poisons_the_log :: proc(t: ^testing.T) {
	memory := db.vfs_memory_new()
	defer db.vfs_memory_destroy(memory)
	fault := db.vfs_fault_new(memory)
	defer db.vfs_fault_destroy(fault)
	store, open_err := db.store_open("poison", {persistent = true, create = true, durable = true, vfs = fault})
	if !testing.expect(t, db.error_ok(open_err)) do return
	testing.expect(t, db.error_ok(run_err(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY)")))
	testing.expect(t, db.error_ok(run_err(t, store, "INSERT INTO t VALUES (1)")))
	db.vfs_fault_arm(fault, .Sync, 1)
	failed := run_err(t, store, "INSERT INTO t VALUES (2)")
	testing.expect(t, !db.error_ok(failed), "the commit whose sync failed reports it")
	db.vfs_fault_arm(fault, .None, 0)
	later := run_err(t, store, "INSERT INTO t VALUES (3)")
	testing.expectf(t, strings.contains(later.message, "must be reopened"), "a later commit is refused: %q", later.message)
	compact_err := db.store_compact(store)
	testing.expectf(t, strings.contains(compact_err.message, "must be reopened"), "compaction is refused: %q", compact_err.message)
	db.error_free(&compact_err)
	db.store_close(store)

	reopened, reopen_err := db.store_open("poison", {persistent = true, create = false, durable = true, vfs = memory})
	if !testing.expect(t, db.error_ok(reopen_err)) do return
	defer db.store_close(reopened)
	testing.expect(t, db.error_ok(run_err(t, reopened, "INSERT INTO t VALUES (4)")), "the reopened database commits")
	result, query_err := db.sql_execute(reopened, "SELECT id FROM t ORDER BY id")
	defer db.sql_result_destroy(&result)
	testing.expect(t, db.error_ok(query_err))
	ids := make([dynamic]i64, context.temp_allocator)
	for row in result.rows do append(&ids, row[0].i)
	testing.expectf(t, len(ids) == 2 && ids[0] == 1 && ids[1] == 4, "rows after the reopen: %v", ids[:])
}

// The nonce a rollback journal's page checksums start from is random, as
// SQLite's: one derived from the change counter or the file size repeated
// across journals of the same layout (AUDIT-14 D-10).
@(test)
test_journal_nonce_is_random :: proc(t: ^testing.T) {
	first := db.mirror_journal_nonce()
	differs := false
	for _ in 0 ..< 8 do if db.mirror_journal_nonce() != first do differs = true
	testing.expect(t, differs, "eight journals did not all start from the same nonce")
}

// A rollback journal a commit creates is a new name in the directory: until the
// directory is synced, a power loss may take the journal and leave the pages it
// was there to restore half written. The commit that creates it syncs the
// directory; the commits after it, which find it truncated, do not
// (AUDIT-14 D-4, as SQLite's journal_mode=truncate).
@(test)
test_new_journal_syncs_its_directory :: proc(t: ^testing.T) {
	path := "_test_journal_dir.db"
	journal := "_test_journal_dir.db-journal"
	os.remove(path)
	os.remove(journal)
	defer remove_db_files(path)
	defer remove_db_files(journal)
	if !testing.expect(t, db.sqlite_create_empty_file(path)) do return
	conn, open_err := db.embed_open(path)
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	fault := db.vfs_fault_new(db.vfs_os())
	defer db.vfs_fault_destroy(fault)
	db.store_set_mirror_vfs(conn.store, fault)
	// Armed past any call it will see: it only counts.
	db.vfs_fault_arm(fault, .Sync_Dir, max(u64))
	exec_ok :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) {
		err := db.embed_exec(conn, sql)
		testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message)
		db.error_free(&err)
	}
	exec_ok(t, conn, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
	exec_ok(t, conn, "INSERT INTO t (v) VALUES ('first')")
	first := db.vfs_fault_calls(fault)
	testing.expectf(t, first >= 1, "creating the journal synced its directory %d times", first)
	exec_ok(t, conn, "INSERT INTO t (v) VALUES ('second')")
	testing.expectf(t, db.vfs_fault_calls(fault) == first, "a commit that reuses the journal synced the directory: %d, then %d", first, db.vfs_fault_calls(fault))
}
