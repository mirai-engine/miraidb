package tests

// Rollback journals as SQLite writes them (R2.2, DE-59): records back to back
// after a one-sector header, and one header more each time the transaction
// spills its cache.

import "core:testing"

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
