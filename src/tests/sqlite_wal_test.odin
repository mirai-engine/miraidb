package tests

import "core:os"
import "core:strings"
import "core:testing"

import db "../engine"

// A -wal file beside a SQLite database counts only for the transactions it
// committed, as SQLite reads it (AUDIT-14 R-5). Each case writes a log over
// the tiny fixture whose one frame renames "Ada" to "Ava" in page 2.

@(private = "file")
put_be32 :: proc(data: []u8, at: int, value: u32) {
	data[at] = u8(value >> 24)
	data[at + 1] = u8(value >> 16)
	data[at + 2] = u8(value >> 8)
	data[at + 3] = u8(value)
}

// SQLite's WAL checksum with little-endian words (magic 0x377f0682).
@(private = "file")
wal_checksum :: proc(data: []u8, s0, s1: u32) -> (u32, u32) {
	s0, s1 := s0, s1
	for at := 0; at + 8 <= len(data); at += 8 {
		s0 += u32(data[at]) | u32(data[at + 1]) << 8 | u32(data[at + 2]) << 16 | u32(data[at + 3]) << 24
		s0 += s1
		s1 += u32(data[at + 4]) | u32(data[at + 5]) << 8 | u32(data[at + 6]) << 16 | u32(data[at + 7]) << 24
		s1 += s0
	}
	return s0, s1
}

@(private = "file")
Wal_Frame :: enum {
	Committed,
	Uncommitted,
	Bad_Checksum,
}

// first_name opens a copy of the fixture with a log of one frame and returns
// the name of the first row of people.
@(private = "file")
first_name :: proc(t: ^testing.T, frame_kind: Wal_Frame) -> string {
	PAGE :: 512
	path := "_test_wal.sqlite"
	wal_path := "_test_wal.sqlite-wal"
	defer remove_db_files(path)
	defer remove_db_files(wal_path)
	original, read_err := os.read_entire_file(SQLITE_FIXTURE, context.allocator)
	if !testing.expectf(t, read_err == nil, "read the fixture: %v", read_err) do return ""
	defer delete(original)
	testing.expect(t, os.write_entire_file(path, original) == nil, "copy the fixture")

	wal := make([]u8, 32 + 24 + PAGE)
	defer delete(wal)
	put_be32(wal, 0, 0x377f0682)
	put_be32(wal, 4, 3007000)
	put_be32(wal, 8, PAGE)
	put_be32(wal, 16, 0x11223344)
	put_be32(wal, 20, 0x55667788)
	s0, s1 := wal_checksum(wal[:24], 0, 0)
	put_be32(wal, 24, s0)
	put_be32(wal, 28, s1)
	frame := wal[32:]
	put_be32(frame, 0, 2)
	// A commit frame carries the database size in pages; any other, zero.
	put_be32(frame, 4, frame_kind == .Uncommitted ? 0 : u32(len(original) / PAGE))
	put_be32(frame, 8, 0x11223344)
	put_be32(frame, 12, 0x55667788)
	page := frame[24:]
	copy(page, original[PAGE:2 * PAGE])
	for i in 0 ..< PAGE - 2 {
		if page[i] == 'A' && page[i + 1] == 'd' && page[i + 2] == 'a' {
			page[i + 1] = 'v'
			break
		}
	}
	s0, s1 = wal_checksum(frame[:8], s0, s1)
	s0, s1 = wal_checksum(page, s0, s1)
	if frame_kind == .Bad_Checksum do s1 += 1
	put_be32(frame, 16, s0)
	put_be32(frame, 20, s1)
	testing.expect(t, os.write_entire_file(wal_path, wal) == nil, "write the log")

	file, open_err := db.sqlite_file_open(path)
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return ""
	defer db.sqlite_file_destroy(&file)
	rows, rows_err := db.sqlite_table_rows(&file, &file.tables[0], context.temp_allocator)
	if !testing.expectf(t, db.error_ok(rows_err), "rows: %s", rows_err.message) do return ""
	// The text may live in the file, which goes before the caller reads it.
	return strings.clone(rows[0][1].s, context.temp_allocator)
}

@(test)
test_a_wal_counts_only_committed_frames :: proc(t: ^testing.T) {
	testing.expect_value(t, first_name(t, .Committed), "Ava")
	testing.expect_value(t, first_name(t, .Uncommitted), "Ada")
	testing.expect_value(t, first_name(t, .Bad_Checksum), "Ada")
}
