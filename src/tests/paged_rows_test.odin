package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import db "../engine"

// A paged table takes a row as wide as CREATE and INSERT allow: rows of more
// than 1024 values were written and then decoded as nothing, so the row was
// invisible before and after a reopen (AUDIT-16 DUR-4).
@(test)
test_a_wide_paged_row_is_kept :: proc(t: ^testing.T) {
	PATH :: "_test_wide_paged"
	os.remove_all(PATH)
	defer os.remove_all(PATH)
	options := db.Store_Options{persistent = true, create = true, durable = false, paged_tables = true, page_frames = 8}
	store, err := db.store_open(PATH, options)
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	columns := strings.builder_make(context.temp_allocator)
	values := strings.builder_make(context.temp_allocator)
	WIDTH :: 1100
	// NULLs but the last: 1100 values that fit in one page.
	for i in 0 ..< WIDTH {
		fmt.sbprintf(&columns, "%sc%d INTEGER", i > 0 ? ", " : "", i)
		fmt.sbprintf(&values, "%s%s", i > 0 ? ", " : "", i == WIDTH - 1 ? "1099" : "NULL")
	}
	run_done(t, store, fmt.tprintf("CREATE TABLE wide (%s)", strings.to_string(columns)))
	run_done(t, store, fmt.tprintf("INSERT INTO wide VALUES (%s)", strings.to_string(values)))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM wide").i, i64(1))

	// A row no page can hold is refused when it is written, and the database
	// goes on: it failed the commit halfway and asked to be reopened.
	full := strings.builder_make(context.temp_allocator)
	for i in 0 ..< WIDTH do fmt.sbprintf(&full, "%s%d", i > 0 ? ", " : "", 1_000_000 + i)
	refused := run_error(t, store, fmt.tprintf("INSERT INTO wide VALUES (%s)", strings.to_string(full)))
	testing.expect_value(t, refused.kind, db.Error_Kind.Quota_Exceeded)
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM wide").i, i64(1))
	run_done(t, store, "INSERT INTO wide (c0) VALUES (7)")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM wide").i, i64(2))
	run_done(t, store, "DELETE FROM wide WHERE c0 = 7")
	testing.expect_value(t, scalar(t, store, "SELECT c1099 FROM wide").i, i64(1099))
	db.store_close(store)
	reopened, reopen_err := db.store_open(PATH, options)
	if !testing.expectf(t, db.error_ok(reopen_err), "reopen: %s", reopen_err.message) do return
	defer db.store_close(reopened)
	testing.expect_value(t, scalar(t, reopened, "SELECT count(*) FROM wide").i, i64(1))
	testing.expect_value(t, scalar(t, reopened, "SELECT c1099 FROM wide").i, i64(1099))
}

// A page whose checksum matches but whose slot points past the cells is
// corrupt: reading it sliced out of bounds and stopped the process (AUDIT-16
// DUR-8). It answers Corrupt_Log now.
@(test)
test_a_page_with_a_false_slot_is_corrupt :: proc(t: ^testing.T) {
	vfs := db.vfs_memory_new()
	defer db.vfs_memory_destroy(vfs)
	rows, create_err := db.page_rows_create(vfs, "pages", 8)
	if !testing.expectf(t, db.error_ok(create_err), "create: %s", create_err.message) do return
	for i in 1 ..= 3 {
		put_err := db.page_rows_put(rows, db.Row_Id(i), []db.Value{db.value_int(i64(i))})
		testing.expect(t, db.error_ok(put_err))
	}
	testing.expect(t, db.error_ok(db.page_rows_flush(rows, 1)))
	db.page_rows_close(rows)

	// Slot 0 of page 1 now names a cell that runs past the page, and the page
	// is sealed again, so only the slot check can tell.
	memory := (^db.Memory_Vfs)(vfs.data)
	bytes := memory.files["pages"]
	if !testing.expect(t, len(bytes) >= 2 * db.PAGE_SIZE) do return
	page := bytes[db.PAGE_SIZE:2 * db.PAGE_SIZE]
	slot := db.PAGE_SIZE - db.PAGE_SLOT_LEN
	page[slot], page[slot + 1] = u8(4000 & 0xff), u8(4000 >> 8)
	page[slot + 2], page[slot + 3] = u8(500 & 0xff), u8(500 >> 8)
	for i in 16 ..< 20 do page[i] = 0
	sum := db.crc32c(page)
	page[16], page[17], page[18], page[19] = u8(sum), u8(sum >> 8), u8(sum >> 16), u8(sum >> 24)

	reopened, open_err := db.page_rows_open(vfs, "pages", 4)
	if reopened != nil do db.page_rows_close(reopened)
	testing.expectf(t, open_err.kind == .Corrupt_Log, "open answered %v: %s", open_err.kind, open_err.message)
	db.error_free(&open_err)
}

// An open that fails frees what it had made: each early return freed the
// store and left its maps, its session and its lists behind (AUDIT-16
// DUR-15). The test's allocator reports anything left.
@(test)
test_a_failed_open_leaves_nothing :: proc(t: ^testing.T) {
	PATH :: "_test_failed_open"
	os.remove_all(PATH)
	defer os.remove_all(PATH)
	missing, missing_err := db.store_open(PATH, {persistent = true, create = false})
	testing.expect(t, missing == nil && missing_err.kind == .Io)
	db.error_free(&missing_err)
	reader, reader_err := db.store_open(PATH, {persistent = true, create = true, read_only = true})
	testing.expect(t, reader == nil && reader_err.kind == .Invalid_Argument)
	db.error_free(&reader_err)

	owner, owner_err := db.store_open(PATH, {persistent = true, create = true, durable = false})
	if !testing.expectf(t, db.error_ok(owner_err), "open: %s", owner_err.message) do return
	run_done(t, owner, "CREATE TABLE t (a INTEGER)")
	second, second_err := db.store_open(PATH, {persistent = true, create = true, durable = false})
	testing.expect(t, second == nil && second_err.kind == .Locked)
	db.error_free(&second_err)
	db.store_close(owner)

	// A log damaged before a committed record refuses to open (R0.5), and the
	// refused open leaves nothing.
	segments, _ := os.read_directory_by_path(PATH, -1, context.temp_allocator)
	for entry in segments {
		if !strings.has_prefix(entry.name, "log") do continue
		bytes, read_err := os.read_entire_file(entry.fullpath, context.temp_allocator)
		if read_err != nil || len(bytes) < 64 do continue
		bytes[40] ~= 0xff
		_ = os.write_entire_file(entry.fullpath, bytes)
	}
	damaged, damaged_err := db.store_open(PATH, {persistent = true, create = false, durable = false})
	if damaged != nil do db.store_close(damaged)
	db.error_free(&damaged_err)
}

// A commit queue destroyed with entries left frees them: it owns what was
// pushed, and leaked each prepared transaction (AUDIT-16 DUR-15).
@(test)
test_a_destroyed_commit_queue_frees_its_entries :: proc(t: ^testing.T) {
	queue: db.Commit_Queue
	for _ in 0 ..< 3 {
		prepared := new(db.Prepared_Tx)
		prepared.payload = make([]u8, 16)
		db.commit_queue_push(&queue, prepared, .Normal)
	}
	testing.expect_value(t, db.commit_queue_len(&queue), 3)
	db.commit_queue_destroy(&queue)
}
