package engine

import "base:intrinsics"
import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// Connections to one SQLite file in this process see each other the way
// SQLite's do. Each connection keeps its own store, as each SQLite connection
// keeps its own page cache, so what SQLite keeps per connection stays per
// connection (functions, hooks, changes(), the rowid of the last insert,
// PRAGMA foreign_keys). What they share is the file's:
//
//   - a write lock: one connection at a time writes, from its first write
//     to its commit or rollback; another that wants to write waits for its
//     busy timeout and then fails with "database is locked" (SQLITE_BUSY);
//   - a generation: a commit writes the file and moves it on, and a
//     connection reads the file again before its next statement outside a
//     transaction when the generation moved, as SQLite rereads a file whose
//     change counter moved.
//
// A reader is never blocked by another connection's open transaction: it
// reads its own store, which holds the last commit.
//
// Another process -- this engine or SQLite itself -- is coordinated with the way
// SQLite coordinates, through the operating system's byte-range locks on the
// file at SQLite's own offsets:
//
//   - reading the file takes SHARED (the 510-byte shared range, shared);
//   - writing takes RESERVED (one byte, exclusive) from the first write to the
//     transaction's end, so a second writer anywhere waits for its busy timeout
//     and fails with SQLITE_BUSY;
//   - the commit takes PENDING, which stops new readers, and then EXCLUSIVE (the
//     shared range, exclusive), which waits for the readers there are, while the
//     file is written;
//   - a connection compares the file's change counter (offset 24 of the
//     header) with the one it last saw before a statement outside a
//     transaction, and reads the file again when it moved.
//
// Every lock and every read goes through one handle per file in the process:
// on POSIX closing any other descriptor of the file would drop the process's
// locks on it. The mirror's own writes still open the file; they happen under
// EXCLUSIVE, at the end of the commit, so what a close drops early is a lock
// the commit no longer needs.

// SQLite's lock offsets (os.h).
@(private)
SQLITE_PENDING_BYTE :: u64(0x4000_0000)
@(private)
SQLITE_RESERVED_BYTE :: SQLITE_PENDING_BYTE + 1
@(private)
SQLITE_SHARED_FIRST :: SQLITE_PENDING_BYTE + 2
@(private)
SQLITE_SHARED_SIZE :: u32(510)
// How long an open waits for another process's commit before it reads the file.
@(private)
SQLITE_EXCLUSIVE_WAIT_MS :: 5000

@(private)
Sqlite_Share :: struct {
	path:       string,
	refs:       int,
	// writer is the connection that holds the write lock, nil when none does.
	writer:     ^Embed_Conn,
	generation: u64,
	// file guards the file while a statement that may commit writes it, so a
	// connection catching up never reads half a commit.
	file:       sync.RW_Mutex,
	// handle is the process's handle on the file, for the locks and the reads
	// (has_handle is false when the file could not be opened for writing: the
	// connections then coordinate within the process only). reserved says this
	// process holds RESERVED; readers counts the reads holding SHARED.
	handle:     uintptr,
	has_handle: bool,
	reserved:   bool,
	readers:    int,
}

// The registry outlives every connection and is shared by every thread, so it
// lives on the process heap: a caller's context.allocator may be a per-task
// arena (the test runner's is) that is gone while other threads still read the
// map.
@(private)
sqlite_shares: map[string]^Sqlite_Share

@(private)
sqlite_shares_mutex: sync.Mutex

// sqlite_share_key is the name the file is shared under: its absolute path,
// without case on Windows, where the file system has none.
@(private)
sqlite_share_key :: proc(path: string) -> string {
	absolute, abs_err := filepath.abs(path, context.temp_allocator)
	key := abs_err == nil ? absolute : path
	when ODIN_OS == .Windows {
		key, _ = strings.replace_all(strings.to_lower(key, context.temp_allocator), "\\", "/", context.temp_allocator)
	}
	return key
}

// sqlite_share_join makes the connection one of the file's.
sqlite_share_join :: proc(conn: ^Embed_Conn, path: string) {
	sqlite_share_attach(conn, sqlite_share_take(path))
}

// sqlite_share_take is the file's share, made the first time, with one more
// reference: what an open reads the file under before its connection exists.
@(private)
sqlite_share_take :: proc(path: string) -> ^Sqlite_Share {
	key := sqlite_share_key(path)
	context.allocator = runtime.heap_allocator()
	sync.lock(&sqlite_shares_mutex)
	defer sync.unlock(&sqlite_shares_mutex)
	if sqlite_shares == nil do sqlite_shares = make(map[string]^Sqlite_Share)
	share, found := sqlite_shares[key]
	if !found {
		share = new(Sqlite_Share)
		share.path = strings.clone(key)
		sqlite_shares[share.path] = share
		if handle, open_err := lock_os_open(path); open_err.kind == .None {
			share.handle = handle
			share.has_handle = true
		} else {
			error_free(&open_err)
		}
	}
	share.refs += 1
	return share
}

// sqlite_share_attach makes the connection one of the share's, which already
// counts it.
@(private)
sqlite_share_attach :: proc(conn: ^Embed_Conn, share: ^Sqlite_Share) {
	sync.lock(&sqlite_shares_mutex)
	defer sync.unlock(&sqlite_shares_mutex)
	conn.share = share
	conn.share_generation = share.generation
	conn.store.mirror_guard = sqlite_share_mirror_guard
	conn.store.mirror_guard_ctx = conn
	if counter, ok := sqlite_share_counter(share); ok do conn.share_counter = counter
}

// sqlite_share_leave lets go of the file at close.
sqlite_share_leave :: proc(conn: ^Embed_Conn) {
	share := conn.share
	if share == nil do return
	context.allocator = runtime.heap_allocator()
	sqlite_share_hashes_clear(conn)
	delete(conn.share_hashes)
	conn.share_hashes = nil
	sync.lock(&sqlite_shares_mutex)
	defer sync.unlock(&sqlite_shares_mutex)
	if share.writer == conn {
		share.writer = nil
		sqlite_share_os_unreserve(share)
	}
	conn.share = nil
	if conn.store != nil {
		conn.store.mirror_guard = nil
		conn.store.mirror_guard_ctx = nil
	}
	sqlite_share_unref(share)
}

// sqlite_share_drop gives back a reference sqlite_share_take took for an
// open that failed.
@(private)
sqlite_share_drop :: proc(share: ^Sqlite_Share) {
	context.allocator = runtime.heap_allocator()
	sync.lock(&sqlite_shares_mutex)
	defer sync.unlock(&sqlite_shares_mutex)
	sqlite_share_unref(share)
}

// sqlite_share_unref lets one reference go; the last closes the handle. The
// caller holds the registry mutex.
@(private)
sqlite_share_unref :: proc(share: ^Sqlite_Share) {
	share.refs -= 1
	if share.refs > 0 do return
	if share.has_handle do lock_os_close(share.handle)
	delete_key(&sqlite_shares, share.path)
	delete(share.path)
	free(share)
}

// sqlite_share_acquire takes the write lock, waiting up to the connection's
// busy timeout for the connection that holds it.
@(private)
sqlite_share_acquire :: proc(conn: ^Embed_Conn) -> bool {
	share := conn.share
	wait := busy_wait_begin(conn)
	for {
		sync.lock(&sqlite_shares_mutex)
		taken := share.writer == nil || share.writer == conn
		if taken {
			// Then any other process's writer: RESERVED.
			if share.reserved || sqlite_share_os_try(share, SQLITE_RESERVED_BYTE, 1, true) {
				share.reserved = share.has_handle
				share.writer = conn
			} else {
				taken = false
			}
		}
		sync.unlock(&sqlite_shares_mutex)
		if taken do return true
		if !busy_wait_again(conn, &wait) do return false
	}
}

// Busy_Wait is one wait for a lock: until a deadline, or for as long as the
// connection's busy handler says to try again.
@(private)
Busy_Wait :: struct {
	deadline: time.Tick,
	count:    int,
}

@(private)
busy_wait_begin :: proc(conn: ^Embed_Conn) -> Busy_Wait {
	return Busy_Wait{deadline = time.tick_add(time.tick_now(), time.Duration(max(conn.session.busy_timeout_ms, 0)) * time.Millisecond)}
}

// busy_wait_again says whether to try the lock once more, after waiting: the
// handler waits as it likes (SQLite's sleeps), the timeout a millisecond.
@(private)
busy_wait_again :: proc(conn: ^Embed_Conn, wait: ^Busy_Wait) -> bool {
	if conn.session.busy_handler != nil {
		again := conn.session.busy_handler(conn.session.busy_user, wait.count)
		wait.count += 1
		return again
	}
	if time.tick_diff(time.tick_now(), wait.deadline) <= 0 do return false
	time.sleep(time.Millisecond)
	return true
}

@(private)
sqlite_share_release :: proc(conn: ^Embed_Conn) {
	share := conn.share
	sync.lock(&sqlite_shares_mutex)
	if share.writer == conn {
		share.writer = nil
		sqlite_share_os_unreserve(share)
	}
	sync.unlock(&sqlite_shares_mutex)
}

// sqlite_share_os_try takes one OS lock without waiting; with no handle there
// is no other process to wait for.
@(private)
sqlite_share_os_try :: proc(share: ^Sqlite_Share, offset: u64, length: u32, exclusive: bool) -> bool {
	if !share.has_handle do return true
	return lock_os_acquire_range(share.handle, offset, length, exclusive)
}

// sqlite_share_os_unreserve lets RESERVED go. The caller holds the registry
// mutex.
@(private)
sqlite_share_os_unreserve :: proc(share: ^Sqlite_Share) {
	if !share.reserved do return
	lock_os_release_range(share.handle, SQLITE_RESERVED_BYTE, 1)
	share.reserved = false
}

// sqlite_share_read_begin takes SHARED for a read of the file, waiting up to
// the connection's busy timeout or handler while another process commits (it holds PENDING or EXCLUSIVE). The
// reads of this process share one lock.
@(private)
sqlite_share_read_begin :: proc(share: ^Sqlite_Share, conn: ^Embed_Conn) -> bool {
	if !share.has_handle do return true
	wait := busy_wait_begin(conn)
	for {
		sync.lock(&sqlite_shares_mutex)
		taken := share.readers > 0
		if !taken && lock_os_acquire_range(share.handle, SQLITE_PENDING_BYTE, 1, false) {
			// PENDING is taken shared and let go, as SQLite does: a writer
			// waiting to commit holds it, and no new reader starts then.
			taken = lock_os_acquire_range(share.handle, SQLITE_SHARED_FIRST, SQLITE_SHARED_SIZE, false)
			lock_os_release_range(share.handle, SQLITE_PENDING_BYTE, 1)
		}
		if taken do share.readers += 1
		sync.unlock(&sqlite_shares_mutex)
		if taken do return true
		if !busy_wait_again(conn, &wait) do return false
	}
}

@(private)
sqlite_share_read_end :: proc(share: ^Sqlite_Share) {
	if !share.has_handle do return
	sync.lock(&sqlite_shares_mutex)
	defer sync.unlock(&sqlite_shares_mutex)
	share.readers -= 1
	if share.readers == 0 do lock_os_release_range(share.handle, SQLITE_SHARED_FIRST, SQLITE_SHARED_SIZE)
}

// sqlite_share_counter reads the file's change counter through the share's
// handle (offset 24 of the header).
@(private)
sqlite_share_counter :: proc(share: ^Sqlite_Share) -> (u32, bool) {
	if !share.has_handle do return 0, false
	header: [28]u8
	if lock_os_read_at(share.handle, 0, header[:]) < 28 do return 0, false
	return u32(header[24]) << 24 | u32(header[25]) << 16 | u32(header[26]) << 8 | u32(header[27]), true
}

// sqlite_share_read_file reads the whole file through the share's handle.
@(private)
sqlite_share_read_file :: proc(share: ^Sqlite_Share, path: string) -> ([]u8, bool) {
	if !share.has_handle {
		image, read_err := os.read_entire_file(path, context.allocator)
		return image, read_err == nil
	}
	size := lock_os_size(share.handle)
	if size < 0 do return nil, false
	image := make([]u8, int(size))
	if lock_os_read_at(share.handle, 0, image) != len(image) {
		delete(image)
		return nil, false
	}
	return image, true
}

// sqlite_share_mirror_guard is the store's hook around the write of its file:
// EXCLUSIVE while it writes (PENDING first, so no new reader starts, then the
// shared range once the readers there are have finished). It waits as the
// committing connection's busy timeout or handler says, as SQLite's commit
// does, and answers false when the readers outlast it: the write does not
// happen. It went ahead after five seconds whatever the timeout, under a
// reader's open transaction (SQF-7).
@(private)
sqlite_share_mirror_guard :: proc(ctx: rawptr, begin: bool) -> bool {
	conn := (^Embed_Conn)(ctx)
	share := conn.share
	if share == nil || !share.has_handle do return true
	if !begin {
		lock_os_release_range(share.handle, SQLITE_SHARED_FIRST, SQLITE_SHARED_SIZE)
		lock_os_release_range(share.handle, SQLITE_PENDING_BYTE, 1)
		return true
	}
	wait := busy_wait_begin(conn)
	for !lock_os_acquire_range(share.handle, SQLITE_PENDING_BYTE, 1, true) {
		if !busy_wait_again(conn, &wait) do return false
	}
	for !lock_os_acquire_range(share.handle, SQLITE_SHARED_FIRST, SQLITE_SHARED_SIZE, true) {
		if !busy_wait_again(conn, &wait) {
			lock_os_release_range(share.handle, SQLITE_PENDING_BYTE, 1)
			return false
		}
	}
	return true
}

// sqlite_share_refresh reads the file again when another connection committed
// since this one last read or wrote it: one of this process (the generation
// moved) or of any other (the file's change counter moved).
//
// A commit of another process that lands while the file is being read is
// read too: the refresh starts again (`attempt`), as a reader that met BUSY
// would, and fails as SQLite's BUSY after SHARE_REFRESH_ATTEMPTS.
@(private)
sqlite_share_refresh :: proc(conn: ^Embed_Conn, attempt := 0) -> Error {
	share := conn.share
	sync.lock(&sqlite_shares_mutex)
	generation := share.generation
	sync.unlock(&sqlite_shares_mutex)
	if generation == conn.share_generation && !share.has_handle do return ERROR_NONE
	// A statement of this thread that holds the file (a function that runs a
	// statement on another connection mid-commit) leaves the read for later.
	if !sync.rw_mutex_try_shared_lock(&share.file) do return ERROR_NONE
	defer sync.rw_mutex_shared_unlock(&share.file)
	store := conn.store
	mirror := strings.clone(store.sqlite_mirror, context.temp_allocator)
	if len(mirror) == 0 do return ERROR_NONE
	// The rows read again are converted as a statement of this store converts
	// them, SQLite's affinity included: outside its scope a real in an INTEGER
	// column was read back as an integer (55.441 became 55).
	previous_scope := aggregate_scope_enter(&conn.session)
	defer aggregate_scope_leave(previous_scope)
	// Another process committing past the wait is SQLite's BUSY: reading what
	// the store held before would answer from an older database.
	if !sqlite_share_read_begin(share, conn) do return errf(.Locked, "database is locked")
	shared := true
	defer if shared do sqlite_share_read_end(share)
	counter, counted := sqlite_share_counter(share)
	if generation == conn.share_generation && (!counted || counter == conn.share_counter) do return ERROR_NONE
	image, read_ok := sqlite_share_read_file(share, mirror)
	if !read_ok do return errf(.Io, "disk I/O error")
	defer delete(image)
	// The file is in memory now: SHARED goes, and what follows reads the
	// copy. Held through the parse, the hashes and the reload, it kept another
	// process's commit waiting for EXCLUSIVE all that time (SQLite holds it
	// while it reads pages). The paths that read the file from disk take it
	// again, and go ahead only if no commit came in between (shared_again).
	sqlite_share_read_end(share)
	shared = false
	shared_again :: proc(share: ^Sqlite_Share, conn: ^Embed_Conn, shared: ^bool, counter: u32, counted: bool) -> bool {
		if !sqlite_share_read_begin(share, conn) do return false
		shared^ = true
		now, now_counted := sqlite_share_counter(share)
		return !counted || (now_counted && now == counter)
	}
	// What the connection set for itself stays; the content is the file's.
	sqlite_rules := store.sqlite_rules
	// Most commits change a table or two: those are reloaded, and the store
	// keeps the rest. Anything else (a schema change, a file this cannot hash)
	// reads the whole file again, as before.
	file, parse_err := sqlite_file_from_bytes(image)
	parsed := parse_err.kind == .None
	if !parsed do error_free(&parse_err)
	defer if parsed do sqlite_file_destroy(&file)
	hashes := make(map[string]Share_Tree, 16, context.temp_allocator)
	same := make(map[string]bool, 16, context.temp_allocator)
	if parsed do sqlite_share_hash_file(&file, &hashes, conn.share_hashes, &same)
	caught_up := parsed && sqlite_share_catch_up(conn, &file, hashes, mirror)
	stale := false
	if caught_up {
		if !sqlite_share_follow_mirror(store, mirror, &file, same, share, conn, &shared, counter, counted, shared_again) {
			// Another commit came in before the mirror could be read again from
			// the file: the store holds the copy's state, with no mirror, and
			// the next statement reads the file whole.
			stale = true
		}
		// Another process (one with the function a kept index needs) may have
		// written its table: the kept entries are read again from the file, or
		// a rewrite here would put back the ones it replaced (D24).
		if store.mirror_kept_indexes > 0 do store_mirror_keep(store, &file)
	} else {
		// The whole file again, and its mirror read from disk: under SHARED, and
		// only while the file is still the copy.
		if !shared_again(share, conn, &shared, counter, counted) {
			sqlite_share_hashes_clear(conn)
			if !shared do return errf(.Locked, "database is locked")
			sqlite_share_read_end(share)
			shared = false
			if attempt + 1 >= SHARE_REFRESH_ATTEMPTS do return errf(.Locked, "database is locked")
			return sqlite_share_refresh(conn, attempt + 1)
		}
		if replace_err := store_replace_content(store, image, true); replace_err.kind != .None {
			// The store keeps what it had and stays the file's, so the next
			// statement tries again; this one fails rather than read it.
			store_set_sqlite_mirror(store, mirror)
			sqlite_share_hashes_clear(conn)
			return replace_err
		}
		store_set_sqlite_mirror(store, mirror)
	}
	if parsed && !stale {
		sqlite_share_hashes_keep(conn, hashes)
	} else {
		sqlite_share_hashes_clear(conn)
	}
	store.sqlite_rules = sqlite_rules
	if stale {
		if shared {
			sqlite_share_read_end(share)
			shared = false
		}
		if attempt + 1 >= SHARE_REFRESH_ATTEMPTS do return errf(.Locked, "database is locked")
		return sqlite_share_refresh(conn, attempt + 1)
	}
	conn.share_generation = generation
	if counted do conn.share_counter = counter
	return ERROR_NONE
}

// SHARE_REFRESH_ATTEMPTS is how many times a refresh reads the file again when
// another process commits while it reads.
@(private)
SHARE_REFRESH_ATTEMPTS :: 8

// SHARE_HASH_SCHEMA and SHARE_HASH_SEQUENCE key the hashes of sqlite_master
// (with the header integers a program sets) and of sqlite_sequence; no table
// name starts with a zero byte.
@(private)
SHARE_HASH_SCHEMA :: "\x00schema"
@(private)
SHARE_HASH_SEQUENCE :: "\x00sequence"

// Share_Tree is what a connection knows of one b-tree of the file: a hash of
// its rows, its root, and the pages it is made of with a sum of each page's
// bytes. A tree whose root is the same and whose pages all hold the same bytes
// is the same tree, so its rows are not read again. The schema and
// sqlite_sequence keep the hash alone and are always hashed again.
Share_Tree :: struct {
	hash:  u64,
	root:  u32,
	pages: []u32,
	sums:  []u64,
}

// sqlite_share_page_sum sums a page's bytes, eight at a time.
@(private)
sqlite_share_page_sum :: proc(page: []u8) -> u64 {
	hash := u64(0xcbf29ce484222325) ~ u64(len(page))
	words := len(page) / 8
	for i in 0 ..< words {
		hash = (hash ~ intrinsics.unaligned_load((^u64)(&page[i * 8]))) * 0x9e3779b97f4a7c15
		hash ~= hash >> 29
	}
	for b in page[words * 8:] {
		hash = (hash ~ u64(b)) * 0x9e3779b97f4a7c15
		hash ~= hash >> 29
	}
	return hash
}

// sqlite_share_tree_same says the tree the connection knows is still the
// file's: the same root, and every page of it holding the same bytes.
@(private)
sqlite_share_tree_same :: proc(file: ^Sqlite_File, known: Share_Tree, root: u32) -> bool {
	if known.root != root || len(known.pages) == 0 || len(known.pages) != len(known.sums) do return false
	for page_no, i in known.pages {
		page := sqlite_page(file, page_no)
		if len(page) != int(file.page_size) || sqlite_share_page_sum(page) != known.sums[i] do return false
	}
	return true
}

// sqlite_share_hash_tree hashes a b-tree's rows, each its rowid and its whole
// payload (overflow included), in key order: FNV-1a over the bytes. `pages`,
// when given, collects the pages the tree is made of.
@(private)
sqlite_share_hash_tree :: proc(file: ^Sqlite_File, root: u32, table: bool, pages: ^[dynamic]u32 = nil) -> (u64, bool) {
	Ctx :: struct {
		hash: u64,
	}
	ctx := Ctx{hash = 0xcbf29ce484222325}
	mix :: proc(ctx: ^Ctx, bytes: []u8) {
		for b in bytes {
			ctx.hash ~= u64(b)
			ctx.hash *= 0x100000001b3
		}
	}
	visit := proc(user: rawptr, rowid: i64, payload: []u8) -> bool {
		ctx := (^Ctx)(user)
		id := rowid
		mix(ctx, ([^]u8)(&id)[:size_of(i64)])
		length := len(payload)
		mix(ctx, ([^]u8)(&length)[:size_of(int)])
		mix(ctx, payload)
		return true
	}
	if !sqlite_walk(file, root, table, visit, &ctx, 0, pages) do return 0, false
	return ctx.hash, true
}

// sqlite_share_hash_schema hashes sqlite_master's rows without their rootpage:
// the mirror gives a table that outgrows its page a new root, which says
// nothing of the schema, and the mirror is built again from the file anyway.
@(private)
sqlite_share_hash_schema :: proc(file: ^Sqlite_File) -> (u64, bool) {
	Ctx :: struct {
		hash: u64,
	}
	ctx := Ctx{hash = 0xcbf29ce484222325}
	mix :: proc(ctx: ^Ctx, bytes: []u8) {
		for b in bytes {
			ctx.hash ~= u64(b)
			ctx.hash *= 0x100000001b3
		}
	}
	visit := proc(user: rawptr, rowid: i64, payload: []u8) -> bool {
		ctx := (^Ctx)(user)
		values, decoded := sqlite_record(payload, context.temp_allocator)
		if !decoded do return false
		id := rowid
		mix(ctx, ([^]u8)(&id)[:size_of(i64)])
		for value, column in values {
			if column == 3 do continue
			kind := u8(value.kind)
			mix(ctx, ([^]u8)(&kind)[:1])
			text := value.kind == .String ? value.s : ""
			length := len(text)
			mix(ctx, ([^]u8)(&length)[:size_of(int)])
			mix(ctx, transmute([]u8)text)
		}
		return true
	}
	if !sqlite_walk(file, 1, true, visit, &ctx, 0) do return 0, false
	return ctx.hash, true
}

// sqlite_share_hash_file fills `out` with the hash of every table the file
// declares, of its schema and of sqlite_sequence. A table whose tree `known`
// still matches keeps what is known of it (the entry shares its pages with
// `known`) and goes into `same`; the rest are walked. A tree it cannot walk is left out, and a table
// missing from the hashes is always reloaded.
@(private)
sqlite_share_hash_file :: proc(
	file: ^Sqlite_File,
	out: ^map[string]Share_Tree,
	known: map[string]Share_Tree = nil,
	same: ^map[string]bool = nil,
) {
	if schema, ok := sqlite_share_hash_schema(file); ok {
		// The header's schema cookie, user_version, application_id and the
		// rest of what a program sets (bytes 40 to 91): the change counter and
		// the page count move with every commit and say nothing of content.
		page_one := sqlite_page(file, 1)
		if len(page_one) >= 92 {
			// The page size (bytes 16 and 17) too: a VACUUM to another size
			// rewrites every page without changing a row.
			for b in page_one[16:18] {
				schema ~= u64(b)
				schema *= 0x100000001b3
			}
			for b in page_one[40:92] {
				schema ~= u64(b)
				schema *= 0x100000001b3
			}
			out[SHARE_HASH_SCHEMA] = Share_Tree{hash = schema}
		}
	}
	if file.sequence_root != 0 {
		if sequence, ok := sqlite_share_hash_tree(file, file.sequence_root, true); ok do out[SHARE_HASH_SEQUENCE] = Share_Tree{hash = sequence}
	} else {
		out[SHARE_HASH_SEQUENCE] = Share_Tree{}
	}
	for &table in file.tables {
		if before, has_before := known[table.name]; has_before && sqlite_share_tree_same(file, before, table.root_page) {
			out[table.name] = before
			if same != nil do same[table.name] = true
			continue
		}
		pages := make([dynamic]u32, 0, 16, context.temp_allocator)
		hash, ok := sqlite_share_hash_tree(file, table.root_page, !table.without_rowid, &pages)
		if !ok do continue
		sums := make([]u64, len(pages), context.temp_allocator)
		for page_no, i in pages do sums[i] = sqlite_share_page_sum(sqlite_page(file, page_no))
		out[table.name] = Share_Tree{hash = hash, root = table.root_page, pages = pages[:], sums = sums}
	}
}

// sqlite_share_catch_up brings the store up to the file in the tables whose
// rows changed since the store last matched it, row by row
// (sqlite_share_follow_rows). It answers false, leaving the store as it was,
// whenever that is not enough: no hashes kept, a schema or sqlite_sequence that
// moved, a table it does not follow row by row, a change that does not apply.
@(private)
sqlite_share_catch_up :: proc(conn: ^Embed_Conn, file: ^Sqlite_File, hashes: map[string]Share_Tree, mirror: string) -> bool {
	kept := conn.share_hashes
	if len(kept) == 0 do return false
	for key in ([]string{SHARE_HASH_SCHEMA, SHARE_HASH_SEQUENCE}) {
		now, has_now := hashes[key]
		before, has_before := kept[key]
		if !has_now || !has_before || now.hash != before.hash do return false
	}
	changed := make([dynamic]^Sqlite_Table, 0, 4, context.temp_allocator)
	for &table in file.tables {
		now, has_now := hashes[table.name]
		before, has_before := kept[table.name]
		if has_now && has_before && now.hash == before.hash do continue
		if table.without_rowid || len(table.columns) == 0 do return false
		append(&changed, &table)
	}
	if len(changed) == 0 do return true
	store := conn.store
	for table in changed {
		if _, found := store.tables[table.name]; !found do return false
	}
	// The rows are the file's: no hook reports them, no trigger runs again, and
	// the commit does not write them back.
	saved_commit, saved_row, saved_event := store.default_session.hooks.commit, store.default_session.hooks.row_change, store.default_session.hooks.row_event
	store.default_session.hooks.commit, store.default_session.hooks.row_change, store.default_session.hooks.row_event = nil, nil, nil
	defer store.default_session.hooks.commit, store.default_session.hooks.row_change, store.default_session.hooks.row_event = saved_commit, saved_row, saved_event
	saved_keys := store.default_session.foreign_keys_off
	store.default_session.foreign_keys_off = true
	defer store.default_session.foreign_keys_off = saved_keys
	// The mirror is set aside, not written, and follows the file afterwards.
	saved_mirror := store.mirror
	delete(store.sqlite_mirror)
	store.sqlite_mirror = ""
	store.mirror = nil
	defer {
		store.sqlite_mirror = strings.clone(mirror)
		store.mirror = saved_mirror
	}
	tx := tx_begin_write(store)
	tx.no_triggers = true
	ok := true
	for table in changed {
		if ok = sqlite_share_follow_rows(tx, file, table); !ok do break
	}
	if ok {
		if commit_err := tx_commit(tx); commit_err.kind != .None {
			error_free(&commit_err)
			ok = false
		}
	} else {
		tx_rollback(tx)
	}
	return ok
}

// sqlite_share_follow_rows brings one table up to the file by its rows (A4.5):
// each row the store holds is matched with the file's by rowid, and only what
// differs is written, a delete, an update or an insert. The commit then lists
// what another process changed, row by row, with the rows it replaced, where it
// used to empty the table and fill it again: a subscription follows it by
// delta (D37), and the gate of the commit's consumers (change_consumers.py)
// loses its last reload. Deletes go first, so a key a deleted row held is free
// for the row that takes it. It answers false when a change does not apply
// (rows that trade unique keys, a row the engine refuses), and the caller then
// reads the whole file again, as for any change it cannot follow.
@(private)
sqlite_share_follow_rows :: proc(tx: ^Tx, file: ^Sqlite_File, table: ^Sqlite_Table) -> bool {
	held := make([dynamic]Row, 0, 64, context.temp_allocator)
	if collect_err := tx_collect(tx, table.name, &held); collect_err.kind != .None {
		error_free(&collect_err)
		return false
	}
	// A table without an INTEGER PRIMARY KEY keeps the file's rowids, as the
	// import does: they are the engine's row ids.
	keeps_rowid := table.pk_position < 0
	by_rowid := make(map[i64]int, len(held), context.temp_allocator)
	for row, at in held {
		rowid := i64(row.id)
		if !keeps_rowid {
			if table.pk_position >= len(row.values) || row.values[table.pk_position].kind != .Int do return false
			rowid = row.values[table.pk_position].i
		}
		by_rowid[rowid] = at
	}
	rowids := make([dynamic]i64, 0, len(held), context.temp_allocator)
	rows, rows_err := sqlite_table_rows(file, table, context.allocator, &rowids)
	if rows_err.kind != .None {
		error_free(&rows_err)
		return false
	}
	defer {
		for row in rows {
			for value in row do value_deep_free(value, context.allocator)
			delete(row)
		}
		delete(rows)
	}
	// Which file row each held row is, if any.
	match := make([]int, len(rows), context.temp_allocator)
	kept := make([]bool, len(held), context.temp_allocator)
	for at in 0 ..< len(rows) {
		match[at] = -1
		if found, present := by_rowid[rowids[at]]; present {
			match[at] = found
			kept[found] = true
		}
	}
	for row, at in held {
		if kept[at] do continue
		if delete_err := tx_delete(tx, table.name, row.id); delete_err.kind != .None {
			error_free(&delete_err)
			return false
		}
	}
	for row, at in rows {
		if found := match[at]; found >= 0 {
			if sqlite_share_same_row(held[found].values, row) do continue
			if update_err := tx_update(tx, table.name, held[found].id, row); update_err.kind != .None {
				error_free(&update_err)
				return false
			}
			continue
		}
		if keeps_rowid do tx.explicit_row_id, tx.has_explicit_row_id = Row_Id(rowids[at]), true
		if _, insert_err := tx_insert(tx, table.name, row); insert_err.kind != .None {
			error_free(&insert_err)
			return false
		}
	}
	return true
}

// sqlite_share_same_row says a row the store holds is the file's row as it is:
// the same values, bit for bit.
@(private)
sqlite_share_same_row :: proc(held, file_row: []Value) -> bool {
	if len(held) != len(file_row) do return false
	for value, at in held {
		if !value_identical(value, file_row[at]) do return false
	}
	return true
}

// sqlite_share_follow_mirror brings the store's mirror up to the file the store
// just caught up with: the tables in `same` keep their place, and the rest are
// read again. Without that the mirror patched the next commit onto the file as
// it was before, change counter included, which could then match the counter
// another process last read. A file with a hot journal beside it, or one the
// mirror cannot follow, builds the mirror again from the file on disk.
//
// Reading the file from disk takes SHARED again first (`again`); it answers
// false, leaving the store with no mirror, when the file moved on meanwhile.
@(private)
sqlite_share_follow_mirror :: proc(
	store: ^Store,
	mirror: string,
	file: ^Sqlite_File,
	same: map[string]bool,
	share: ^Sqlite_Share,
	conn: ^Embed_Conn,
	shared: ^bool,
	counter: u32,
	counted: bool,
	again: proc(share: ^Sqlite_Share, conn: ^Embed_Conn, shared: ^bool, counter: u32, counted: bool) -> bool,
) -> bool {
	if store.mirror != nil && !sqlite_journal_hot(nil, strings.concatenate({mirror, "-journal"}, context.temp_allocator)) {
		if mirror_refresh(store, store.mirror, file, same) do return true
	}
	if !again(share, conn, shared, counter, counted) {
		mirror_destroy(store.mirror)
		store.mirror = nil
		return false
	}
	store_set_sqlite_mirror(store, mirror)
	return true
}

// sqlite_share_hashes_keep makes `hashes` the ones the connection matches. They
// may share pages with the ones it held, so they are copied before those go.
@(private)
sqlite_share_hashes_keep :: proc(conn: ^Embed_Conn, hashes: map[string]Share_Tree) {
	context.allocator = runtime.heap_allocator()
	kept := make(map[string]Share_Tree, max(len(hashes), 16))
	for name, tree in hashes {
		copied := tree
		copied.pages = slice.clone(tree.pages)
		copied.sums = slice.clone(tree.sums)
		kept[strings.clone(name)] = copied
	}
	sqlite_share_hashes_clear(conn)
	delete(conn.share_hashes)
	conn.share_hashes = kept
}

// sqlite_share_hashes_clear forgets the hashes: the next catch-up reads the
// whole file.
@(private)
sqlite_share_hashes_clear :: proc(conn: ^Embed_Conn) {
	context.allocator = runtime.heap_allocator()
	for name, tree in conn.share_hashes {
		delete(name)
		delete(tree.pages)
		delete(tree.sums)
	}
	clear(&conn.share_hashes)
}

// store_mirror_note_touched records what a commit to a shared file changed:
// the tables whose rows it wrote, sqlite_sequence for an AUTOINCREMENT table,
// and the schema for anything else (DDL, a view, a trigger, a header integer,
// a write the file did not take). The connection forgets those hashes after the
// commit, so the next catch-up reloads them instead of trusting a hash of the
// file from before this commit.
@(private)
store_mirror_note_touched :: proc(store: ^Store, ops: []Store_Op, mirror_failed: bool) {
	context.allocator = store.alloc
	note :: proc(store: ^Store, name: string) {
		append(&store.mirror_touched, strings.clone(name))
	}
	if mirror_failed do note(store, SHARE_HASH_SCHEMA)
	for op in ops {
		#partial switch op.kind {
		case .Insert, .Update, .Delete, .Truncate:
			if strings.has_prefix(op.name, "_") {
				note(store, SHARE_HASH_SCHEMA)
				continue
			}
			note(store, op.name)
			if table, found := store.tables[op.name]; found && table.schema.auto_increment_column >= 0 {
				note(store, SHARE_HASH_SEQUENCE)
			}
		case:
			note(store, SHARE_HASH_SCHEMA)
		}
	}
}

// sqlite_share_forget_touched drops the hashes of what the store's own commits
// changed, and empties the list.
@(private)
sqlite_share_forget_touched :: proc(conn: ^Embed_Conn) {
	store := conn.store
	for name in store.mirror_touched {
		if name in conn.share_hashes {
			key, tree := delete_key(&conn.share_hashes, name)
			delete(key, runtime.heap_allocator())
			delete(tree.pages, runtime.heap_allocator())
			delete(tree.sums, runtime.heap_allocator())
		}
		delete(name, store.alloc)
	}
	clear(&store.mirror_touched)
}

// embed_pragma_on_connection reports a PRAGMA that reads or sets a setting
// of the connection and nothing of the file: SQLite runs it with no lock on
// the file, so it neither catches up with the file nor takes its write lock.
// Run like a write, a client's `PRAGMA synchronous=OFF` issued before its busy
// handler failed as BUSY whenever another process was committing, and every
// commit of that client then synced (DE-43, mptest).
@(private)
embed_pragma_on_connection :: proc(prepared: ^Stmt_Prepared) -> bool {
	if !prepared.is_pragma do return false
	name := strings.trim_space(prepared.pragma_body)
	if at := strings.index_any(name, "=("); at >= 0 do name = strings.trim_space(name[:at])
	if dot := strings.index_byte(name, '.'); dot >= 0 {
		if !strings.equal_fold(strings.trim_space(name[:dot]), "main") do return false
		name = strings.trim_space(name[dot + 1:])
	}
	for setting in ([]string{"synchronous", "busy_timeout", "foreign_keys", "temp_store", "cache_size"}) {
		if strings.equal_fold(name, setting) do return true
	}
	return false
}

// embed_statement_writes reports a statement that needs the write lock: one
// that is not a plain read.
@(private)
embed_statement_writes :: proc(prepared: ^Stmt_Prepared) -> bool {
	if prepared.is_pragma do return strings.contains(prepared.pragma_body, "=")
	#partial switch _ in prepared.query.statement {
	case Select_Stmt, With_Stmt, Explain_Stmt, Describe_Stmt, Show_Stmt, Commit_Stmt, Rollback_Stmt:
		return false
	}
	return true
}

// embed_run_shared runs a statement on a connection that shares its file:
// outside a transaction it catches up with the file first, a write takes the
// file's write lock until the transaction ends, and a commit moves the
// generation on.
@(private)
embed_run_shared :: proc(conn: ^Embed_Conn, prepared: ^Stmt_Prepared, params: []Value) -> (Sql_Result, Error) {
	share := conn.share
	// A statement a function runs in the middle of another on this
	// connection: the outer one holds the file (taking it again waited on
	// this very thread) and lets it go when it ends.
	if conn.share_depth > 0 do return embed_run_statement(conn, prepared, params)
	conn.share_depth += 1
	defer conn.share_depth -= 1
	if conn.tx == nil && !embed_pragma_on_connection(prepared) {
		if embed_statement_writes(prepared) {
			// The catch-up comes first, under SHARED alone, as SQLite reads
			// before it writes: holding RESERVED through it made every other
			// writer wait for this one's reading too. Once the lock is taken
			// the file is looked at again, which costs its change counter
			// when no commit came in between.
			if refresh_err := sqlite_share_refresh(conn); refresh_err.kind != .None do return {}, refresh_err
			if !sqlite_share_acquire(conn) do return {}, errf(.Locked, "database is locked")
		}
		if refresh_err := sqlite_share_refresh(conn); refresh_err.kind != .None {
			if share.writer == conn && conn.tx == nil do sqlite_share_release(conn)
			return {}, refresh_err
		}
	}
	holds := share.writer == conn
	if holds do sync.rw_mutex_lock(&share.file)
	seq := conn.store.commit_seq
	result, err := embed_run_statement(conn, prepared, params)
	if conn.store.mirror_failed {
		// The file did not take the commit: this connection is behind it now,
		// and its next statement reads it again.
		conn.store.mirror_failed = false
		sync.lock(&sqlite_shares_mutex)
		share.generation += 1
		sync.unlock(&sqlite_shares_mutex)
	} else if conn.store.commit_seq != seq && holds {
		sync.lock(&sqlite_shares_mutex)
		share.generation += 1
		conn.share_generation = share.generation
		sync.unlock(&sqlite_shares_mutex)
		// The file now carries this commit's counter: it is not news here.
		if counter, ok := sqlite_share_counter(share); ok do conn.share_counter = counter
	}
	if len(conn.store.mirror_touched) > 0 do sqlite_share_forget_touched(conn)
	if holds do sync.rw_mutex_unlock(&share.file)
	if conn.tx == nil do sqlite_share_release(conn)
	return result, err
}
