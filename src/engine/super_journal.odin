package engine

// A transaction over several databases (main and its attachments) commits
// through a super-journal, as SQLite's does (R2.1, DE-57): each database used
// to commit on its own, so a failure or a crash between two of them left one
// committed and the other not.
//
// The steps, SQLite's:
//   1. The super-journal is written beside the main database and synced: a
//      file naming the journal of every database the transaction writes.
//   2. Each database commits as it does alone, with two differences. Its
//      journal ends with the super-journal's name, and stays when the commit
//      is done. A .sqlite file's journal is its rollback journal; an engine
//      database has no rollback journal, so it writes a marker in the same
//      format (`<dir>/log-super`) that names the super-journal and where its
//      commit record starts in the log.
//   3. The super-journal is deleted: that is the commit.
//   4. The journals and markers go.
// A crash before step 3 leaves the super-journal: every journal that names it
// is played back (sqlite_journal_recover_file, and SQLite does the same with
// the .sqlite files), and every engine database cuts its log at the marker
// (store_super_recover). After step 3 a journal naming a missing super-journal
// is left alone and goes.

import "core:fmt"
import "core:strings"

// SUPER_MARKER_NAME is the marker an engine database writes in its directory
// for a transaction over several databases.
SUPER_MARKER_NAME :: "log-super"

// SUPER_MARKER_TAG heads the engine's part of a marker, after the 512-byte
// header SQLite reads.
SUPER_MARKER_TAG :: "MIRAI-SJ"

// Super_Crash is a seam for tests: the commit stops before or after its
// commit point, as a crash there would leave the files.
Super_Crash :: enum u8 {
	None,
	Before_Commit_Point,
	After_Commit_Point,
}

Super_Commit :: struct {
	path:   string,
	vfs:    ^Vfs,
	stores: [dynamic]^Store,
	active: bool,
}

// store_super_engine says the store commits through a log file of its own.
@(private)
store_super_engine :: proc(store: ^Store) -> bool {
	return store.persistent && !store.log.memory_mode && store.log.file != nil
}

// store_super_dir is the engine database's directory, read from its log's
// segment path: the store's path and the log's directory are the caller's
// string, which an attachment's statement frees (DE-75).
@(private)
store_super_dir :: proc(store: ^Store) -> string {
	path := store.log.path
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' || path[i] == '\\' do return path[:i]
	}
	return "."
}

// store_super_file says the store's commits reach a file, the condition to
// take part in a super-journal.
@(private)
store_super_file :: proc(store: ^Store) -> bool {
	return store_super_engine(store) || len(store.sqlite_mirror) > 0
}

// sqlite_journal_super_tail is what a journal ends with when its transaction
// spans several databases, as SQLite's writeSuperJournal writes it: from the
// next sector, the number of the page holding the pending byte, the name, its
// length, the checksum of its bytes and the journal magic.
sqlite_journal_super_tail :: proc(journal_len: int, super: string, page_size: int, alloc := context.allocator) -> []u8 {
	sector :: 512
	pad := (sector - journal_len % sector) % sector
	out := make([]u8, pad + 4 + len(super) + 16, alloc)
	at := pad
	mirror_put_be32(out, at, u32(int(SQLITE_PENDING_BYTE) / page_size + 1))
	copy(out[at + 4:], super)
	at += 4 + len(super)
	mirror_put_be32(out, at, u32(len(super)))
	sum: u32 = 0
	for b in transmute([]u8)super do sum += u32(b)
	mirror_put_be32(out, at + 4, sum)
	copy(out[at + 8:], SQLITE_MIRROR_JOURNAL_MAGIC)
	return out
}

// super_begin writes the super-journal when the transaction writes two
// databases or more that have files, main among them (SQLite uses none when
// main is in memory), and tells each of them its name.
@(private)
super_begin :: proc(tx: ^Tx, main_writes: bool, sc: ^Super_Commit) -> Error {
	main := tx.store
	if !store_super_file(main) do return ERROR_NONE
	if main_writes do append(&sc.stores, main)
	for _, attached in tx.attached_txs {
		if attached.wrote && store_super_file(attached.store) do append(&sc.stores, attached.store)
	}
	if len(sc.stores) < 2 {
		delete(sc.stores)
		sc.stores = nil
		return ERROR_NONE
	}
	base := len(main.sqlite_mirror) > 0 ? main.sqlite_mirror : store_super_dir(main)
	sc.vfs = len(main.sqlite_mirror) > 0 ? main.mirror_vfs : main.vfs
	sc.path = fmt.aprintf("%s-mj%08X", base, mirror_journal_nonce())
	listed := strings.builder_make(context.temp_allocator)
	for store in sc.stores {
		if store_super_engine(store) do fmt.sbprintf(&listed, "%s/%s\x00", store_super_dir(store), SUPER_MARKER_NAME)
		if len(store.sqlite_mirror) > 0 do fmt.sbprintf(&listed, "%s-journal\x00", store.sqlite_mirror)
	}
	fs := log_vfs_or_os(sc.vfs)
	if write_err := super_write_synced(fs, sc.path, strings.to_string(listed)); write_err.kind != .None {
		error_drop(fs.ops.remove(fs, sc.path))
		super_free(sc)
		return write_err
	}
	for store in sc.stores {
		store.super_journal = sc.path
		store.super_entered = false
	}
	sc.active = true
	return ERROR_NONE
}

// super_write_synced writes a new file and syncs it and its directory.
@(private)
super_write_synced :: proc(fs: ^Vfs, path: string, data: string) -> Error {
	file, open_err := fs.ops.open(fs, path, {.Read, .Write, .Create, .Trunc})
	if open_err.kind != .None do return error_wrap(open_err, .Io, "cannot write %s: %s", path, open_err.message)
	if write_err := vfs_write_all(file, transmute([]u8)data); write_err.kind != .None {
		fs.ops.close(file)
		return error_wrap(write_err, .Io, "cannot write %s: %s", path, write_err.message)
	}
	if sync_err := fs.ops.sync(file); sync_err.kind != .None {
		fs.ops.close(file)
		return error_wrap(sync_err, .Io, "cannot flush %s: %s", path, sync_err.message)
	}
	fs.ops.close(file)
	return fs.ops.sync_dir(fs, vfs_parent(path))
}

// super_marker_write is step 2 for an engine database: before its commit
// record is appended, the marker names the super-journal and the segment and
// offset the record starts at. The log rotates first if the record would, so
// the record starts where the marker says.
@(private)
super_marker_write :: proc(store: ^Store, next_seq: u64) -> Error {
	log := &store.log
	if log.size >= log_segment_max(log) {
		if rotate_err := log_rotate(log, next_seq); rotate_err.kind != .None do return rotate_err
	}
	segment := log.path
	for i := len(segment) - 1; i >= 0; i -= 1 {
		if segment[i] == '/' || segment[i] == '\\' {
			segment = segment[i + 1:]
			break
		}
	}
	marker: [dynamic]u8
	defer delete(marker)
	resize(&marker, 512)
	copy(marker[:8], SQLITE_MIRROR_JOURNAL_MAGIC)
	mirror_put_be32(marker[:], 20, 512)
	mirror_put_be32(marker[:], 24, 4096)
	append(&marker, ..transmute([]u8)string(SUPER_MARKER_TAG))
	length: [4]u8
	mirror_put_be32(length[:], 0, u32(len(segment)))
	append(&marker, ..length[:])
	append(&marker, ..transmute([]u8)segment)
	offset: [8]u8
	put_u64_le(offset[:], u64(log.size))
	append(&marker, ..offset[:])
	tail := sqlite_journal_super_tail(len(marker), store.super_journal, 4096, context.temp_allocator)
	append(&marker, ..tail)
	path := strings.concatenate({store_super_dir(store), "/", SUPER_MARKER_NAME}, context.temp_allocator)
	store.super_entered = true
	return super_write_synced(log_vfs_or_os(store.vfs), path, string(marker[:]))
}

// super_finish is steps 3 and 4: the super-journal goes, which commits the
// transaction, then each database's journal or marker.
@(private)
super_finish :: proc(sc: ^Super_Commit, crash: Super_Crash) -> Error {
	if !sc.active do return ERROR_NONE
	if crash == .Before_Commit_Point {
		super_abandon(sc)
		return errf(.Io, "the commit stopped before its super-journal went")
	}
	fs := log_vfs_or_os(sc.vfs)
	remove_err := fs.ops.remove(fs, sc.path)
	if remove_err.kind == .None do remove_err = fs.ops.sync_dir(fs, vfs_parent(sc.path))
	if remove_err.kind != .None {
		super_abandon(sc)
		return error_wrap(remove_err, .Io, "cannot commit over several databases: %s", remove_err.message)
	}
	for store in sc.stores {
		if crash != .After_Commit_Point do super_store_finish(store)
		store.super_journal = ""
		store.super_entered = false
	}
	super_free(sc)
	return ERROR_NONE
}

// super_store_finish removes what step 2 left in one database. The commit
// stands whatever happens here: a journal or marker left behind names a
// super-journal that is gone, and goes at the next open.
@(private)
super_store_finish :: proc(store: ^Store) {
	if store_super_engine(store) {
		fs := log_vfs_or_os(store.vfs)
		marker := strings.concatenate({store_super_dir(store), "/", SUPER_MARKER_NAME}, context.temp_allocator)
		if log_file_exists(store.vfs, marker) do error_drop(fs.ops.remove(fs, marker))
	}
	if len(store.sqlite_mirror) > 0 {
		fs := log_vfs_or_os(store.mirror_vfs)
		journal := strings.concatenate({store.sqlite_mirror, "-journal"}, context.temp_allocator)
		file, open_err := fs.ops.open(fs, journal, {.Read, .Write})
		if open_err.kind != .None {
			error_free(&open_err)
			return
		}
		defer fs.ops.close(file)
		error_drop(fs.ops.truncate(file, 0))
		error_drop(fs.ops.sync(file))
	}
}

// super_abandon gives up before the commit point. What each database wrote
// stays on disk with the super-journal, which takes it back at the next open;
// a database that applied its part refuses statements until then.
@(private)
super_abandon :: proc(sc: ^Super_Commit) {
	if !sc.active do return
	for store in sc.stores {
		if store.super_entered {
			cause := errf(.Io, "a commit over several databases stopped before its end")
			store_damage(store, cause)
			error_free(&cause)
		}
		store.super_journal = ""
		store.super_entered = false
	}
	super_free(sc)
}

@(private)
super_free :: proc(sc: ^Super_Commit) {
	delete(sc.path)
	delete(sc.stores)
	sc^ = {}
}

// store_super_recover runs before an engine database's log opens: a marker
// whose super-journal is still there belongs to a transaction that never
// committed, and the log is cut where its record starts. Either way the
// marker goes, and the super-journal too once no journal it names is hot.
store_super_recover :: proc(directory: string, vfs: ^Vfs) -> Error {
	marker := strings.concatenate({directory, "/", SUPER_MARKER_NAME}, context.temp_allocator)
	if !log_file_exists(vfs, marker) do return ERROR_NONE
	fs := log_vfs_or_os(vfs)
	data, read_err := vfs_read_path(fs, marker)
	if read_err.kind != .None do return error_wrap(read_err, .Io, "cannot read %s: %s", marker, read_err.message)
	defer delete(data)
	super := sqlite_journal_super(data, 4096)
	tag := len(SUPER_MARKER_TAG)
	if len(super) > 0 && log_file_exists(vfs, super) && len(data) >= 512 + tag + 4 && string(data[512:512 + tag]) == SUPER_MARKER_TAG {
		at := 512 + tag
		length := int(sqlite_be32(data, at))
		at += 4
		if at + length + 8 <= len(data) {
			segment := string(data[at:at + length])
			offset := i64(get_u64_le(data[at + length:at + length + 8]))
			path := strings.concatenate({directory, "/", segment}, context.temp_allocator)
			if log_file_exists(vfs, path) {
				file, open_err := fs.ops.open(fs, path, {.Read})
				size: i64 = -1
				if open_err.kind == .None {
					size = fs.ops.size(file)
					fs.ops.close(file)
				} else {
					error_free(&open_err)
				}
				if size > offset {
					if cut_err := log_truncate(path, offset, vfs); cut_err.kind != .None do return cut_err
				}
			}
		}
	}
	super_owned := strings.clone(super, context.temp_allocator)
	if remove_err := fs.ops.remove(fs, marker); remove_err.kind != .None {
		return error_wrap(remove_err, .Io, "cannot remove %s: %s", marker, remove_err.message)
	}
	sqlite_super_journal_release(vfs, super_owned, marker)
	return ERROR_NONE
}
