package tests

import "base:runtime"
import "core:fmt"
import "core:testing"

import db "../engine"

// Three ways the replay of a log used to lose confirmed commits (AUDIT-16
// DUR-1, DUR-2, DUR-3): a compaction that crashed half way, a failed commit
// right after an open that cut a torn tail, and damage in the middle of the
// log, which was cut as if it were the tail.

@(private = "file")
recovery_exec :: proc(store: ^db.Store, sql: string) -> bool {
	result, err := db.sql_execute(store, sql)
	db.sql_result_destroy(&result)
	defer db.error_free(&err)
	return err.kind == .None
}

@(private = "file")
recovery_count :: proc(store: ^db.Store, sql: string) -> i64 {
	result, err := db.sql_execute(store, sql)
	defer db.sql_result_destroy(&result)
	defer db.error_free(&err)
	if err.kind != .None || len(result.rows) == 0 do return -1
	return result.rows[0][0].i
}

@(private = "file")
recovery_file :: proc(vfs: ^db.Vfs, path: string) -> []u8 {
	return (cast(^db.Memory_Vfs)vfs.data).files[path]
}

// compaction_workload writes ten rows across small segments and compacts.
@(private = "file")
compaction_workload :: proc(vfs: ^db.Vfs) {
	store, err := db.store_open("cc", {persistent = true, create = true, durable = true, durability = .Full, vfs = vfs, log_segment_bytes = 200})
	if err.kind != .None {
		db.error_free(&err)
		return
	}
	defer db.store_close(store)
	recovery_exec(store, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
	for i in 1 ..= 10 do recovery_exec(store, fmt.tprintf("INSERT INTO t VALUES (%d, 'some padding text for row %d')", i, i))
	err = db.store_compact(store)
	db.error_free(&err)
}

@(test)
test_a_crashed_compaction_keeps_the_commits_after_it :: proc(t: ^testing.T) {
	steps: u64
	{
		vfs := db.vfs_crash_new()
		defer db.vfs_crash_destroy(vfs)
		compaction_workload(vfs)
		steps = db.vfs_crash_steps(vfs)
	}
	for mode in ([]db.Crash_Mode{.Process, .Power}) {
		for step in 1 ..= steps {
			vfs := db.vfs_crash_new()
			db.vfs_crash_arm(vfs, step, mode)
			compaction_workload(vfs)
			image := db.vfs_crash_take_image(vfs)
			db.vfs_crash_destroy(vfs)
			if image == nil do continue
			defer db.vfs_memory_destroy(image)
			store, open_err := db.store_open("cc", {persistent = true, durable = true, durability = .Full, vfs = image})
			if open_err.kind != .None {
				// A crash before the database existed leaves nothing to open.
				db.error_free(&open_err)
				continue
			}
			before := recovery_count(store, "SELECT count(*) FROM t")
			confirmed := recovery_exec(store, "INSERT INTO t VALUES (100, 'confirmed after recovery')")
			db.store_close(store)
			if before < 0 || !confirmed do continue
			store, open_err = db.store_open("cc", {persistent = true, durable = true, durability = .Full, vfs = image})
			if !testing.expectf(t, open_err.kind == .None, "%v step %d: second open: %s", mode, step, open_err.message) {
				db.error_free(&open_err)
				continue
			}
			kept := recovery_count(store, "SELECT count(*) FROM t WHERE id = 100")
			db.store_close(store)
			testing.expectf(t, kept == 1, "%v crash before step %d of %d: the commit confirmed after recovery is gone", mode, step, steps)
		}
	}
}

@(test)
test_a_failed_commit_after_a_cut_tail_stays_failed :: proc(t: ^testing.T) {
	memory := db.vfs_memory_new()
	defer db.vfs_memory_destroy(memory)
	fault := db.vfs_fault_new(memory)
	defer db.vfs_fault_destroy(fault)
	options := db.Store_Options{persistent = true, create = true, durable = true, durability = .Full, vfs = fault}
	store, err := db.store_open("cut", options)
	if !testing.expect(t, err.kind == .None) do return
	recovery_exec(store, "CREATE TABLE t (id INTEGER PRIMARY KEY)")
	recovery_exec(store, "INSERT INTO t VALUES (1)")
	db.store_close(store)
	// A torn tail longer than the next record: 200 bytes of a write that did
	// not finish.
	files := &(cast(^db.Memory_Vfs)memory.data).files
	tail := make([]u8, 200, context.temp_allocator)
	for i in 0 ..< len(tail) do tail[i] = u8(i * 7 + 3)
	grown := make([]u8, len(files["cut/log"]) + len(tail))
	copy(grown, files["cut/log"])
	copy(grown[len(files["cut/log"]):], tail)
	delete(files["cut/log"])
	files["cut/log"] = grown
	options.create = false
	store, err = db.store_open("cut", options)
	if !testing.expectf(t, err.kind == .None, "a torn tail still opens: %s", err.message) do return
	testing.expect(t, store.log_cut_bytes == 200, "the torn tail is cut")
	db.vfs_fault_arm(fault, .Sync, 1)
	testing.expect(t, !recovery_exec(store, "INSERT INTO t VALUES (2)"), "the commit whose sync fails fails")
	db.store_close(store)
	store, err = db.store_open("cut", {persistent = true, vfs = memory})
	if !testing.expect(t, err.kind == .None) do return
	testing.expect_value(t, recovery_count(store, "SELECT count(*) FROM t"), i64(1))
	db.store_close(store)
}

@(test)
test_damage_in_the_log_refuses_to_open :: proc(t: ^testing.T) {
	memory := db.vfs_memory_new()
	defer db.vfs_memory_destroy(memory)
	store, err := db.store_open("dmg", {persistent = true, create = true, durable = true, vfs = memory})
	if !testing.expect(t, err.kind == .None) do return
	recovery_exec(store, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
	for i in 1 ..= 5 do recovery_exec(store, fmt.tprintf("INSERT INTO t VALUES (%d, 'row %d')", i, i))
	db.store_close(store)
	// Flip the last byte of the third record (the second insert).
	data := recovery_file(memory, "dmg/log")
	size := len(data)
	pos := db.LOG_HEADER_LEN
	for _ in 0 ..< 2 do pos += db.LOG_RECORD_HEADER_LEN + int(db.get_u32_le(data[pos:pos + 4]))
	length := int(db.get_u32_le(data[pos:pos + 4]))
	data[pos + db.LOG_RECORD_HEADER_LEN + length - 1] ~= 0x01

	store, err = db.store_open("dmg", {persistent = true, vfs = memory})
	testing.expectf(t, err.kind == .Corrupt_Log, "damage with commits after it is refused, got %v %s", err.kind, err.message)
	db.error_free(&err)
	if store != nil do db.store_close(store)
	testing.expect_value(t, len(recovery_file(memory, "dmg/log")), size)

	// Repairing is asked for: the log is cut at the damage.
	store, err = db.store_open("dmg", {persistent = true, vfs = memory, repair_log = true})
	if !testing.expectf(t, err.kind == .None, "repair opens: %s", err.message) do return
	testing.expect(t, store.log_cut_bytes > 0, "the repair says what it cut")
	testing.expect_value(t, recovery_count(store, "SELECT count(*) FROM t"), i64(1))
	db.store_close(store)
}

// A record longer than the 32-bit length field is refused before it is
// written: its length was cut to the low 32 bits, replay read it as a torn
// tail, and a compaction that wrote one deleted its snapshot (AUDIT-16 DUR-5).
// The slice only claims its length: nothing reads its bytes.
@(test)
test_a_record_past_4_gib_is_refused :: proc(t: ^testing.T) {
	byte_: u8
	huge := transmute([]u8)runtime.Raw_Slice{data = &byte_, len = int(max(u32)) + 1}
	err := db.log_record_fits(huge)
	testing.expect_value(t, err.kind, db.Error_Kind.Quota_Exceeded)
	db.error_free(&err)
	fits := transmute([]u8)runtime.Raw_Slice{data = &byte_, len = int(max(u32))}
	testing.expect_value(t, db.log_record_fits(fits).kind, db.Error_Kind.None)
}

// The first record of a log carries the sequence after the base its header
// names. That sequence is outside the record's checksum, and it was taken as it
// came: a damaged one made the replay read the next record as a torn tail and
// cut every commit after the first (AUDIT-16 DUR-13). Now it is damage, which
// refuses to open and keeps the bytes.
@(test)
test_a_first_record_with_another_sequence_refuses_to_open :: proc(t: ^testing.T) {
	memory := db.vfs_memory_new()
	defer db.vfs_memory_destroy(memory)
	store, err := db.store_open("first", {persistent = true, create = true, durable = true, vfs = memory})
	if !testing.expect(t, err.kind == .None) do return
	recovery_exec(store, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
	for i in 1 ..= 5 do recovery_exec(store, fmt.tprintf("INSERT INTO t VALUES (%d, 'row %d')", i, i))
	db.store_close(store)
	data := recovery_file(memory, "first/log")
	size := len(data)
	// The sequence of the first record, 1, becomes 1 + 64.
	data[db.LOG_HEADER_LEN + 8] ~= 0x40

	store, err = db.store_open("first", {persistent = true, vfs = memory})
	testing.expectf(t, err.kind == .Corrupt_Log, "a first record out of sequence is refused, got %v %s", err.kind, err.message)
	db.error_free(&err)
	if store != nil do db.store_close(store)
	testing.expect_value(t, len(recovery_file(memory, "first/log")), size)
}

// snapshot_workload writes five rows, a snapshot of them, and a sixth row after
// it. The snapshot is the one `miraidb snapshot` writes; a compaction removes
// its own once the log holds the same state.
@(private = "file")
snapshot_workload :: proc(memory: ^db.Vfs, name: string) -> bool {
	store, err := db.store_open(name, {persistent = true, create = true, durable = true, vfs = memory})
	if err.kind != .None {
		db.error_free(&err)
		return false
	}
	defer db.store_close(store)
	recovery_exec(store, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
	for i in 1 ..= 5 do recovery_exec(store, fmt.tprintf("INSERT INTO t VALUES (%d, 'row %d')", i, i))
	snapshot_err := db.store_snapshot(store)
	defer db.error_free(&snapshot_err)
	if snapshot_err.kind != .None do return false
	return recovery_exec(store, "INSERT INTO t VALUES (6, 'after the snapshot')")
}

// A snapshot whose bytes do not check is ignored, and the log, which holds
// every commit, rebuilds the database. A damaged snapshot used
// to refuse the open, and a damaged base_seq, outside the CRC, was believed: the
// replay skipped the commits it claimed (AUDIT-16 DUR-11). A snapshot written
// before the header had its own CRC still loads.
@(test)
test_a_damaged_snapshot_falls_back_to_the_log :: proc(t: ^testing.T) {
	for damage in ([]string{"payload", "base_seq", "none (old header)"}) {
		memory := db.vfs_memory_new()
		defer db.vfs_memory_destroy(memory)
		if !testing.expectf(t, snapshot_workload(memory, "snap"), "%s: workload", damage) do continue
		data := recovery_file(memory, "snap/snapshot")
		if !testing.expectf(t, len(data) > db.SNAPSHOT_HEADER_LEN, "%s: no snapshot", damage) do continue
		switch damage {
		case "payload":
			data[len(data) - 1] ~= 0x01
		case "base_seq":
			// The snapshot claims 64 commits more than it holds.
			data[16] ~= 0x40
		case:
			// The flags and the header CRC of a snapshot written before them.
			for i in 12 ..< 16 do data[i] = 0
			for i in 36 ..< 40 do data[i] = 0
		}
		store, err := db.store_open("snap", {persistent = true, vfs = memory})
		if !testing.expectf(t, err.kind == .None, "%s: open: %s", damage, err.message) {
			db.error_free(&err)
			continue
		}
		testing.expectf(t, store.snapshot_ignored == (damage != "none (old header)"), "%s: snapshot_ignored is %v", damage, store.snapshot_ignored)
		testing.expectf(t, recovery_count(store, "SELECT count(*) FROM t") == 6, "%s: rows lost", damage)
		db.store_close(store)
	}
}
