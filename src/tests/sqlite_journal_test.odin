package tests

// Rollback journals as SQLite writes them (R2.2, DE-59): records back to back
// after a one-sector header, and one header more each time the transaction
// spills its cache.

import "core:os"
import "core:testing"
import "core:time"

import db "../engine"

@(private = "file")
JOURNAL_PAGE :: 4096

@(private = "file")
journal_be32 :: proc(out: ^[dynamic]u8, v: u32) {
	append(out, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
}

// journal_header starts a header of one 512-byte sector.
@(private = "file")
journal_header :: proc(out: ^[dynamic]u8, count, nonce, original: u32) {
	magic := [8]u8{0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7}
	for len(out) % 512 != 0 do append(out, 0)
	start := len(out)
	append(out, ..magic[:])
	journal_be32(out, count)
	journal_be32(out, nonce)
	journal_be32(out, original)
	journal_be32(out, 512)
	journal_be32(out, JOURNAL_PAGE)
	for len(out) < start + 512 do append(out, 0)
}

@(private = "file")
journal_record :: proc(out: ^[dynamic]u8, page: u32, fill: u8, nonce: u32) {
	journal_be32(out, page)
	image := make([]u8, JOURNAL_PAGE, context.temp_allocator)
	for &b in image do b = fill
	append(out, ..image)
	sum := nonce
	for i := JOURNAL_PAGE - 200; i > 0; i -= 200 do sum += u32(image[i])
	journal_be32(out, sum)
}

@(private = "file")
journal_put :: proc(t: ^testing.T, vfs: ^db.Vfs, path: string, data: []u8) {
	file, err := vfs.ops.open(vfs, path, {.Read, .Write, .Create, .Trunc})
	if !testing.expectf(t, db.error_ok(err), "create %s: %s", path, err.message) {
		db.error_free(&err)
		return
	}
	defer vfs.ops.close(file)
	write_err := db.vfs_write_all(file, data)
	testing.expect(t, db.error_ok(write_err))
	db.error_free(&write_err)
}

// A hot journal with two headers, the second after a cache spill, each with
// its records back to back, plays every record back. The engine padded each
// record to a sector and read the first header only: it restored page 2 and
// left pages 3 and 4 as the interrupted transaction wrote them (SQF-1, SQF-2).
@(test)
test_a_journal_with_contiguous_records_and_two_headers_plays_back_whole :: proc(t: ^testing.T) {
	memory := db.vfs_memory_new()
	defer db.vfs_memory_destroy(memory)
	image := make([]u8, 4 * JOURNAL_PAGE)
	defer delete(image)
	for &b in image do b = 'N'
	journal_put(t, memory, "spill.db", image)
	journal: [dynamic]u8
	defer delete(journal)
	journal_header(&journal, 2, 0x11, 4)
	journal_record(&journal, 2, 'b', 0x11)
	journal_record(&journal, 3, 'c', 0x11)
	journal_header(&journal, 1, 0x22, 4)
	journal_record(&journal, 4, 'd', 0x22)
	journal_put(t, memory, "spill.db-journal", journal[:])
	recovered, err := db.sqlite_journal_recover_file("spill.db", memory)
	testing.expectf(t, db.error_ok(err), "recover: %s", err.message)
	db.error_free(&err)
	testing.expect(t, recovered, "a journal was there")
	after, read_err := db.vfs_read_path(memory, "spill.db")
	defer delete(after)
	db.error_free(&read_err)
	if !testing.expect_value(t, len(after), 4 * JOURNAL_PAGE) do return
	testing.expect_value(t, after[0], u8('N'))
	testing.expect_value(t, after[1 * JOURNAL_PAGE], u8('b'))
	testing.expect_value(t, after[2 * JOURNAL_PAGE], u8('c'))
	testing.expect_value(t, after[3 * JOURNAL_PAGE], u8('d'))
}

// A .sqlite file with a -wal beside it belongs to a connection in WAL mode:
// the engine wrote its commit into the file, and the WAL, played back at the
// next open, put the file back over it (SQF-4). The engine refuses the commit
// while the WAL is there, keeps what the file held, and writes again once it
// is gone.
@(test)
test_a_file_with_a_foreign_wal_is_not_written :: proc(t: ^testing.T) {
	path :: "_test_foreign_wal.sqlite"
	wal :: path + "-wal"
	journal :: path + "-journal"
	os.remove(path)
	os.remove(wal)
	os.remove(journal)
	defer os.remove(path)
	defer os.remove(wal)
	defer os.remove(journal)
	testing.expect(t, db.sqlite_create_empty_file(path))
	conn, err := db.embed_open(path, {persistent = true, create = false, durable = true})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	journal_ok(t, conn, "CREATE TABLE t (v INT)")
	journal_ok(t, conn, "INSERT INTO t VALUES (1)")
	testing.expect(t, os.write_entire_file(wal, transmute([]u8)string("a write-ahead log of another connection")) == nil)
	refused := db.embed_exec(conn, "INSERT INTO t VALUES (2)")
	testing.expectf(t, refused.kind == .Locked, "the commit under a foreign WAL answered %v: %s", refused.kind, refused.message)
	db.error_free(&refused)
	testing.expect_value(t, journal_count(t, conn, "SELECT count(*) FROM t"), i64(1))
	os.remove(wal)
	journal_ok(t, conn, "INSERT INTO t VALUES (3)")
	testing.expect_value(t, journal_count(t, conn, "SELECT count(*) FROM t"), i64(2))
}

@(private = "file")
journal_ok :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) {
	err := db.embed_exec(conn, sql)
	defer db.error_free(&err)
	testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message, loc = loc)
}

@(private = "file")
journal_count :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) -> i64 {
	stmt := db.embed_prepare(conn, sql)
	if !testing.expectf(t, stmt != nil, "prepare %s: %s", sql, db.embed_error(conn), loc = loc) do return -1
	defer db.embed_finalize(stmt)
	has_row, err := db.embed_step(stmt)
	defer db.error_free(&err)
	if !testing.expectf(t, db.error_ok(err) && has_row, "step %s: %s", sql, err.message, loc = loc) do return -1
	return db.embed_column_int(stmt, 0)
}

// A reader of another process that holds SHARED past the committing
// connection's busy timeout makes the commit fail with "database is locked",
// as SQLite's does, and nothing is written: the engine wrote anyway after five
// seconds, whatever the timeout, under that reader's open transaction (SQF-7).
// A second handle on the file stands for the other process, which only
// Windows' locks tell apart within one process.
@(test)
test_a_commit_waits_out_a_foreign_reader_only_as_long_as_its_busy_timeout :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return
	path :: "_test_foreign_reader.sqlite"
	os.remove(path)
	os.remove(path + "-journal")
	defer os.remove(path)
	defer os.remove(path + "-journal")
	testing.expect(t, db.sqlite_create_empty_file(path))
	conn, err := db.embed_open(path, {persistent = true, create = false, durable = true})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	journal_ok(t, conn, "CREATE TABLE t (v INT)")
	journal_ok(t, conn, "INSERT INTO t VALUES (1)")
	reader, open_err := db.lock_os_open(path)
	if !testing.expectf(t, db.error_ok(open_err), "open a second handle: %s", open_err.message) do return
	defer db.lock_os_close(reader)
	shared_first := u64(0x4000_0000) + 2
	testing.expect(t, db.lock_os_acquire_range(reader, shared_first, 510, false), "the other reader takes SHARED")
	db.embed_set_busy_timeout(conn, 50)
	started := time.tick_now()
	refused := db.embed_exec(conn, "INSERT INTO t VALUES (2)")
	waited := time.tick_since(started)
	testing.expectf(t, refused.kind == .Locked, "the commit under a foreign reader answered %v: %s", refused.kind, refused.message)
	db.error_free(&refused)
	testing.expectf(t, waited < 2 * time.Second, "the commit waited %v, past its 50 ms busy timeout", waited)
	db.lock_os_release_range(reader, shared_first, 510)
	testing.expect_value(t, journal_count(t, conn, "SELECT count(*) FROM t"), i64(1))
	journal_ok(t, conn, "INSERT INTO t VALUES (3)")
	testing.expect_value(t, journal_count(t, conn, "SELECT count(*) FROM t"), i64(2))
}

// A PRAGMA that sets the connection's own settings touches nothing of the
// file, and SQLite runs it with no lock on it: it goes through while another
// process commits, with no busy handler. The engine read the file first and
// took the write lock for it, so mptest's clients, which set
// synchronous=OFF before their busy handler, failed it as BUSY whenever
// another one was committing, and every commit of theirs synced (DE-43).
// A second handle holding PENDING and RESERVED stands for that process.
@(test)
test_a_connection_setting_needs_no_lock_on_the_file :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return
	path :: "_test_setting_under_commit.sqlite"
	os.remove(path)
	os.remove(path + "-journal")
	defer os.remove(path)
	defer os.remove(path + "-journal")
	testing.expect(t, db.sqlite_create_empty_file(path))
	conn, err := db.embed_open(path, {persistent = true, create = false, durable = true})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	journal_ok(t, conn, "CREATE TABLE t (v INT)")
	db.embed_set_busy_timeout(conn, 0)
	other, open_err := db.lock_os_open(path)
	if !testing.expectf(t, db.error_ok(open_err), "open a second handle: %s", open_err.message) do return
	defer db.lock_os_close(other)
	pending := u64(0x4000_0000)
	testing.expect(t, db.lock_os_acquire_range(other, pending + 1, 1, true), "the other process takes RESERVED")
	testing.expect(t, db.lock_os_acquire_range(other, pending, 1, true), "the other process takes PENDING")
	// A read of the file waits for that commit, as SQLite's does.
	refused := db.embed_exec(conn, "SELECT count(*) FROM t")
	testing.expectf(t, refused.kind == .Locked, "a read under a foreign commit answered %v: %s", refused.kind, refused.message)
	db.error_free(&refused)
	for sql in ([]string{"PRAGMA synchronous=OFF", "PRAGMA main.busy_timeout = 0", "PRAGMA foreign_keys=ON", "PRAGMA temp_store=2", "PRAGMA cache_size=-2000"}) {
		set := db.embed_exec(conn, sql)
		testing.expectf(t, db.error_ok(set), "%s under a foreign commit: %v %s", sql, set.kind, set.message)
		db.error_free(&set)
	}
	testing.expect_value(t, journal_count(t, conn, "PRAGMA synchronous"), i64(0))
	testing.expect_value(t, journal_count(t, conn, "PRAGMA foreign_keys"), i64(1))
	db.lock_os_release_range(other, pending, 1)
	db.lock_os_release_range(other, pending + 1, 1)
	journal_ok(t, conn, "INSERT INTO t VALUES (1)")
	testing.expect_value(t, journal_count(t, conn, "SELECT count(*) FROM t"), i64(1))
}

// sqlite_sequence has a row for a table once it handed out a value, as in
// SQLite: the file got ('t', 0) for every AUTOINCREMENT table from its CREATE
// on, and a new table made the whole file rewrite with it (SQF-12). The table
// itself is there, empty, from the first AUTOINCREMENT table on.
@(test)
test_sqlite_sequence_has_a_row_only_for_a_counter_that_moved :: proc(t: ^testing.T) {
	path :: "_test_sequence_rows.sqlite"
	os.remove(path)
	os.remove(path + "-journal")
	defer os.remove(path)
	defer os.remove(path + "-journal")
	testing.expect(t, db.sqlite_create_empty_file(path))
	{
		conn, err := db.embed_open(path, {persistent = true, create = false, durable = true})
		if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
		defer db.embed_close(conn)
		journal_ok(t, conn, "CREATE TABLE a (id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)")
		journal_ok(t, conn, "INSERT INTO a (v) VALUES ('x')")
		journal_ok(t, conn, "CREATE TABLE b (id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)")
	}
	// The rows the file holds, read as SQLite reads them: opened again, the
	// engine does not tell a ('b', 0) row from none.
	file, open_err := db.sqlite_file_open(path)
	if !testing.expectf(t, db.error_ok(open_err), "read the file: %s", open_err.message) do return
	defer db.sqlite_file_destroy(&file)
	if !testing.expect(t, file.sequence_root != 0, "the file has sqlite_sequence") do return
	sequence := db.Sqlite_Table {
		name        = "sqlite_sequence",
		root_page   = file.sequence_root,
		columns     = db.sqlite_columns_from_sql("CREATE TABLE sqlite_sequence(name,seq)", context.temp_allocator),
		pk_position = -1,
	}
	rows, rows_err := db.sqlite_table_rows(&file, &sequence, context.temp_allocator)
	if !testing.expectf(t, db.error_ok(rows_err), "read sqlite_sequence: %s", rows_err.message) do return
	testing.expect_value(t, len(rows), 1)
	if len(rows) == 1 && len(rows[0]) == 2 {
		testing.expect_value(t, rows[0][0].s, "a")
		testing.expect_value(t, rows[0][1].i, i64(1))
	}
}
