package engine

import "core:strings"
import "core:sync"

// A snapshot is a standalone copy of the whole state at one commit sequence. It
// is optional: the commit log alone can rebuild the database. Loading one turns
// startup into "snapshot + the records after it" instead of "the whole history",
// and compaction writes one so a checkpoint stays cheap.
//
// File layout:
//
//	header  40 bytes: "MIRASNP1" + u32 version | u32 flags | u64 base_seq
//	                  | u64 payload_len | u32 payload_crc32c | u32 header_crc32c
//	payload         : the same op list a compacted log record holds
//
// The payload uses the commit log encoding, so both files share one decoder and
// one format version. With flag 1 the last field is the CRC of the 36 bytes
// before it, so base_seq and the length are checked too (AUDIT-16 DUR-11); a
// snapshot written before the flag has 0 in both and is read as before.
//
// A snapshot is never the only copy of what it holds. One written on request
// (`miraidb snapshot`) leaves the log whole. A compaction writes one, replaces
// the log with a single record holding the same state, and then removes it; one
// that stopped half way leaves the old log, still whole. An open that finds the
// snapshot damaged ignores it and replays the log from its start.

SNAPSHOT_MAGIC :: "MIRASNP1"
SNAPSHOT_VERSION :: LOG_VERSION
SNAPSHOT_HEADER_LEN :: 40
SNAPSHOT_FLAG_HEADER_CRC :: u32(1)

store_snapshot_path :: proc(directory: string) -> string {
	return strings.concatenate({directory, "/snapshot"})
}

// store_snapshot is the public name for writing <database>/snapshot.
store_snapshot :: proc(store: ^Store) -> Error {
	return store_write_snapshot(store)
}

// store_write_snapshot persists the state at the current commit sequence.
store_write_snapshot :: proc(store: ^Store) -> Error {
	if store.log.memory_mode || !store.persistent {
		return errf(.Invalid_Argument, "an in-memory database has no snapshot")
	}
	sync.lock(&store.mutex)
	defer sync.unlock(&store.mutex)
	return store_write_snapshot_locked(store)
}

// store_state_payload encodes every table, its indexes and its rows as one op
// list. The caller owns the result.
@(private)
store_state_payload :: proc(store: ^Store) -> []u8 {
	ops := make([dynamic]Store_Op)
	defer delete(ops)
	names := make([dynamic]string, 0, len(store.tables))
	for name in store.tables do append(&names, name)
	slice_sort_strings(names[:])
	for name in names {
		table := store.tables[name]
		append(&ops, Store_Op{kind = .Create_Table, name = name, schema = table.schema})
		rows := make([dynamic]Row)
		table_collect(table, &rows, max(u64))
		for row in rows {
			append(&ops, Store_Op{kind = .Insert, name = name, row_id = row.id, values = row.values})
		}
		// A paged table decoded its rows for this encoding only.
		table_collect_release(table, &rows)
	}
	delete(names)
	return tx_encode_ops(ops[:])
}

@(private)
store_write_snapshot_locked :: proc(store: ^Store) -> Error {
	payload := store_state_payload(store)
	defer delete(payload)
	return store_write_snapshot_payload(store, payload)
}

@(private)
store_write_snapshot_payload :: proc(store: ^Store, payload: []u8) -> Error {
	path := store_snapshot_path(store.path)
	defer delete(path)
	temp_path := strings.concatenate({store.path, "/snapshot.tmp"})
	defer delete(temp_path)
	fs := log_vfs_or_os(store.vfs)
	file, open_err := fs.ops.open(fs, temp_path, {.Read, .Write, .Create, .Trunc})
	if open_err.kind != .None {
		return error_wrap(open_err, .Io, "cannot create %s: %s", temp_path, open_err.message)
	}
	data := make([]u8, SNAPSHOT_HEADER_LEN + len(payload))
	defer delete(data)
	copy(data[:8], SNAPSHOT_MAGIC)
	put_u32_le(data[8:12], SNAPSHOT_VERSION)
	put_u32_le(data[12:16], SNAPSHOT_FLAG_HEADER_CRC)
	put_u64_le(data[16:24], store.commit_seq)
	put_u64_le(data[24:32], u64(len(payload)))
	put_u32_le(data[32:36], crc32c(payload))
	put_u32_le(data[36:40], crc32c(data[:36]))
	copy(data[SNAPSHOT_HEADER_LEN:], payload)
	if write_err := vfs_write_all(file, data); write_err.kind != .None {
		fs.ops.close(file)
		return error_wrap(write_err, .Io, "cannot write the snapshot: %s", write_err.message)
	}
	if sync_err := fs.ops.sync(file); sync_err.kind != .None {
		fs.ops.close(file)
		return error_wrap(sync_err, .Io, "cannot sync the snapshot: %s", sync_err.message)
	}
	fs.ops.close(file)
	if rename_err := fs.ops.rename(fs, temp_path, path); rename_err.kind != .None {
		return error_wrap(rename_err, .Io, "cannot publish the snapshot: %s", rename_err.message)
	}
	// Compaction removes the segments the snapshot replaces right after this:
	// the snapshot's name must be on disk first (AUDIT-14 D-4).
	if dir_err := fs.ops.sync_dir(fs, store.path); dir_err.kind != .None {
		return error_wrap(dir_err, .Io, "cannot sync the directory of the snapshot: %s", dir_err.message)
	}
	return ERROR_NONE
}

// store_load_snapshot applies the snapshot file if one exists and leaves
// commit_seq at the snapshot boundary. Replay then skips everything at or below
// that sequence. A snapshot whose bytes do not check is ignored, and the replay
// starts from the log's first record (AUDIT-16 DUR-11): store.snapshot_ignored
// says so. One that checks but cannot be applied, or that a newer build wrote,
// still fails the open.
store_load_snapshot :: proc(store: ^Store) -> Error {
	path := store_snapshot_path(store.path)
	defer delete(path)
	if !log_file_exists(store.vfs, path) do return ERROR_NONE
	fs := log_vfs_or_os(store.vfs)
	file, open_err := fs.ops.open(fs, path, {.Read})
	if open_err.kind != .None {
		return error_wrap(open_err, .Io, "cannot read the snapshot %s: %s", path, open_err.message)
	}
	data, read_err := vfs_read_all(file, int(fs.ops.size(file)))
	fs.ops.close(file)
	if read_err.kind != .None {
		return error_wrap(read_err, .Io, "cannot read the snapshot %s: %s", path, read_err.message)
	}
	defer delete(data)
	payload, base_seq, damaged, check_err := snapshot_check(data, path)
	if check_err.kind != .None do return check_err
	if damaged {
		store.snapshot_ignored = true
		return ERROR_NONE
	}
	if apply_err := store_apply_payload(store, payload, store.commit_seq + 1); apply_err.kind != .None {
		return error_wrap(apply_err, .Corrupt_Log, "snapshot %s cannot be applied: %s", path, apply_err.message)
	}
	store.commit_seq = base_seq
	return ERROR_NONE
}

// snapshot_check reads a snapshot's header. damaged is a file whose bytes do not
// check (short, bad magic, bad length, a CRC that fails); err is one this build
// must not read past (a newer or older format).
@(private = "file")
snapshot_check :: proc(data: []u8, path: string) -> (payload: []u8, base_seq: u64, damaged: bool, err: Error) {
	if len(data) < SNAPSHOT_HEADER_LEN || string(data[:8]) != SNAPSHOT_MAGIC do return nil, 0, true, ERROR_NONE
	flags := get_u32_le(data[12:16])
	if flags & SNAPSHOT_FLAG_HEADER_CRC != 0 && crc32c(data[:36]) != get_u32_le(data[36:40]) {
		return nil, 0, true, ERROR_NONE
	}
	version := get_u32_le(data[8:12])
	if version > SNAPSHOT_VERSION {
		return nil, 0, false, errf(
			.Format_Too_New,
			"%s uses snapshot format %d, this build reads %d",
			path,
			version,
			SNAPSHOT_VERSION,
		)
	}
	if version < SNAPSHOT_VERSION {
		return nil, 0, false, errf(
			.Corrupt_Log,
			"%s uses snapshot format %d, this build reads %d",
			path,
			version,
			SNAPSHOT_VERSION,
		)
	}
	payload_len := get_u64_le(data[24:32])
	if payload_len != u64(len(data) - SNAPSHOT_HEADER_LEN) do return nil, 0, true, ERROR_NONE
	payload = data[SNAPSHOT_HEADER_LEN:]
	if crc32c(payload) != get_u32_le(data[32:36]) do return nil, 0, true, ERROR_NONE
	return payload, get_u64_le(data[16:24]), false, ERROR_NONE
}
