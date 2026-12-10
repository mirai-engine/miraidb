package tests

import "core:fmt"
import "core:os"
import "core:testing"

import db "../engine"

// Replay keeps every commit the log holds, or refuses to open (AUDIT-14).

@(private = "file")
count_rows :: proc(vfs: ^db.Vfs, path: string) -> (rows: i64, err: db.Error) {
	store, open_err := db.store_open(path, {persistent = true, durable = true, vfs = vfs})
	if open_err.kind != .None do return 0, open_err
	defer db.store_close(store)
	result, run_err := db.sql_execute(store, "SELECT count(*) FROM t")
	defer db.sql_result_destroy(&result)
	if run_err.kind != .None do return 0, run_err
	return result.rows[0][0].i, db.ERROR_NONE
}

// A read that fails while the log is replayed fails the open; it is not the
// end of the log, and the commits after it stay in the file (D-1). Each read
// of the open is failed in turn.
@(test)
test_a_read_error_during_replay_keeps_the_commits :: proc(t: ^testing.T) {
	ROWS :: 10
	fired_any := false
	for n in u64(1) ..= 60 {
		memory := db.vfs_memory_new()
		defer db.vfs_memory_destroy(memory)
		path := "replay_read"
		store, err := db.store_open(path, {persistent = true, create = true, durable = true, vfs = memory})
		if !testing.expectf(t, err.kind == .None, "create: %s", err.message) do return
		run_done(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY)")
		for i in 1 ..= ROWS do run_done(t, store, fmt.tprintf("INSERT INTO t VALUES (%d)", i))
		db.store_close(store)

		fault := db.vfs_fault_new(memory)
		db.vfs_fault_arm(fault, .Read, n)
		rows, open_err := count_rows(fault, path)
		fired := db.vfs_fault_fired(fault)
		db.vfs_fault_destroy(fault)
		if fired {
			fired_any = true
			// Either the open failed, or the failed read was not one replay
			// needed: never an open that lost rows.
			if open_err.kind == .None {
				testing.expectf(t, rows == ROWS, "read #%d failed: opened with %d rows of %d", n, rows, ROWS)
			}
		}
		db.error_free(&open_err)
		clean, clean_err := count_rows(memory, path)
		if !testing.expectf(t, clean_err.kind == .None, "read #%d: clean reopen: %s", n, clean_err.message) do return
		testing.expectf(t, clean == ROWS, "read #%d failed once: a clean reopen has %d rows of %d", n, clean, ROWS)
	}
	testing.expect(t, fired_any, "no read was failed")
}

// Damage in a segment that is not the last one fails the open and leaves the
// files as they were: the segments after it hold commits, and applying them
// over the hole would open a database missing the ones in between (D-2).
@(test)
test_damage_before_the_last_segment_fails_the_open :: proc(t: ^testing.T) {
	path := "_test_segment_damage"
	db.remove_tree(path)
	defer db.remove_tree(path)
	options := db.Store_Options{persistent = true, create = true, durable = false, log_segment_bytes = 64 << 10}
	store, err := db.store_open(path, options)
	if !testing.expectf(t, err.kind == .None, "create: %s", err.message) do return
	run_done(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY, pad TEXT)")
	for i in 1 ..= 200 do run_done(t, store, fmt.tprintf("INSERT INTO t VALUES (%d, printf('%%.1000c', 'x'))", i))
	db.store_close(store)

	first := fmt.tprintf("%s/log", path)
	last := fmt.tprintf("%s/log.2", path)
	if !testing.expect(t, os.exists(last), "200 rows of 1 KB fill three 64 KB segments") do return
	data, read_err := os.read_entire_file(first, context.allocator)
	if !testing.expectf(t, read_err == nil, "read %s: %v", first, read_err) do return
	defer delete(data)
	data[len(data) / 2] ~= 0xff
	testing.expect(t, os.write_entire_file(first, data) == nil, "write the damaged segment")
	size_of :: proc(path: string) -> i64 {
		info, stat_err := os.stat(path, context.temp_allocator)
		return stat_err == nil ? info.size : -1
	}
	last_size := size_of(last)

	options.create = false
	for attempt in 0 ..< 2 {
		reopened, reopen_err := db.store_open(path, options)
		if reopen_err.kind == .None {
			db.store_close(reopened)
			testing.expectf(t, false, "attempt %d: a damaged first segment opened", attempt)
			return
		}
		testing.expect_value(t, reopen_err.kind, db.Error_Kind.Corrupt_Log)
		db.error_free(&reopen_err)
	}
	testing.expect_value(t, size_of(last), last_size)
}

// copy_files copies a database directory, its table files included, as a crash leaves
// them: what the open store wrote is there, what it would write at close is
// not.
@(private = "file")
copy_files :: proc(t: ^testing.T, from, to: string) {
	db.remove_tree(to)
	testing.expect(t, os.make_directory(to) == nil, "make the copy's directory")
	entries, read_err := os.read_all_directory_by_path(from, context.allocator)
	if !testing.expectf(t, read_err == nil, "list %s: %v", from, read_err) do return
	defer os.file_info_slice_delete(entries, context.allocator)
	for entry in entries {
		source := fmt.tprintf("%s/%s", from, entry.name)
		if entry.type == .Directory {
			copy_files(t, source, fmt.tprintf("%s/%s", to, entry.name))
			continue
		}
		data, data_err := os.read_entire_file(source, context.allocator)
		if !testing.expectf(t, data_err == nil, "read %s: %v", source, data_err) do continue
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", to, entry.name), data) == nil, "copy a file")
		delete(data)
	}
}

// A paged database whose last session rotated to a new segment and crashed
// before its close opens with every commit that session acknowledged. The
// catalog names the commit of the clean close before it; the log goes past
// it, so the open replays (D-3).
@(test)
test_a_crash_after_a_rotation_keeps_the_acknowledged_commits :: proc(t: ^testing.T) {
	path := "_test_trusted_rotation"
	crashed := "_test_trusted_rotation_crash"
	db.remove_tree(path)
	defer db.remove_tree(path)
	defer db.remove_tree(crashed)
	options := db.Store_Options{persistent = true, create = true, durable = true, paged_tables = true, log_segment_bytes = 64 << 10}
	store, err := db.store_open(path, options)
	if !testing.expectf(t, err.kind == .None, "create: %s", err.message) do return
	run_done(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY, pad TEXT)")
	first := 0
	for store.log.size < 64 << 10 {
		first += 1
		run_done(t, store, fmt.tprintf("INSERT INTO t VALUES (%d, printf('%%.200c', 'x'))", first))
	}
	db.store_close(store)

	options.create = false
	store, err = db.store_open(path, options)
	if !testing.expectf(t, err.kind == .None, "reopen: %s", err.message) do return
	for i in 1 ..= 50 do run_done(t, store, fmt.tprintf("INSERT INTO t VALUES (%d, 'acked')", 100000 + i))
	testing.expect(t, store.log.segment > 0, "the 50 commits rotate to a new segment")
	copy_files(t, path, crashed)
	db.store_close(store)

	for round in 0 ..< 2 {
		reopened, reopen_err := db.store_open(crashed, options)
		if !testing.expectf(t, reopen_err.kind == .None, "round %d: open the crashed copy: %s", round, reopen_err.message) do return
		testing.expect_value(t, scalar(t, reopened, "SELECT count(*) FROM t WHERE id > 100000").i, i64(50 + round))
		testing.expect_value(t, scalar(t, reopened, "SELECT count(*) FROM t").i, i64(first + 50 + round))
		// A commit after the open gets a sequence of its own, and the next
		// open keeps it.
		run_done(t, reopened, fmt.tprintf("INSERT INTO t VALUES (%d, 'after')", 200000 + round))
		db.store_close(reopened)
	}
}
