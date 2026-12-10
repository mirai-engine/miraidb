package tests

import "core:fmt"
import "core:testing"

import db "../engine"

// Files built to lie about their own structure (AUDIT-14 R-1 to R-4) are
// reported damaged, as SQLite reports them, without a crash and without an
// allocation the size of the lie. Each holds one table `t`. They were made by
// hand: lengths that wrap to negative, an overflow chain that loops, a tree
// whose interior cells all name one page, a cell count past the page.
@(private = "file")
CRAFTED := []string {
	"serial_overflow_master", // a serial type in the schema row wraps the body offset
	"payload_negative_master", // a schema row's payload length wraps to negative
	"serial_overflow", // the same in a row of `t`
	"payload_negative",
	"payload_huge", // a payload longer than the file
	"overflow_cycle", // an overflow page that points at itself, 400 MB declared
	"btree_dag", // 300 x 300 x 300 children, all one leaf
	"btree_selfloop", // an interior page that is its own child
	"cellcount_huge", // more cells than the page has room for
}

@(test)
test_crafted_sqlite_files_are_reported_damaged :: proc(t: ^testing.T) {
	read_t :: proc(path: string) -> (rows: int, err: db.Error) {
		file, open_err := db.sqlite_file_open(path)
		if open_err.kind != .None do return 0, open_err
		defer db.sqlite_file_destroy(&file)
		for &table in file.tables {
			if table.name != "t" do continue
			values, rows_err := db.sqlite_table_rows(&file, &table, context.temp_allocator)
			return len(values), rows_err
		}
		return 0, db.errf(.Table_Not_Found, "no table t")
	}
	rows, ok_err := read_t("src/tests/fixtures/crafted/ok.sqlite")
	testing.expectf(t, ok_err.kind == .None && rows == 1, "the sound file reads one row: %d, %s", rows, ok_err.message)
	db.error_free(&ok_err)
	for name in CRAFTED {
		path := fmt.tprintf("src/tests/fixtures/crafted/%s.sqlite", name)
		got, err := read_t(path)
		testing.expectf(t, err.kind == .Corrupt_Log, "%s: expected a damaged file, got %v with %d rows (%s)", name, err.kind, got, err.message)
		db.error_free(&err)
	}
}
