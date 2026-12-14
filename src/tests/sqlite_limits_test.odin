package tests

import "core:fmt"
import "core:strings"
import "core:testing"

import db "../engine"

// SQLite's default limits, with its messages (DE-32): 2000 columns in a
// table, an index, a result set and a SET list, 2000 terms in an ORDER BY and
// a GROUP BY, 32766 parameters. Each was checked against SQLite 3.45.

@(private = "file")
repeat_list :: proc(item: string, count: int, numbered := false) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< count {
		if i > 0 do strings.write_string(&b, ",")
		if numbered {
			fmt.sbprintf(&b, "%s%d", item, i)
		} else {
			strings.write_string(&b, item)
		}
	}
	return strings.to_string(b)
}

@(test)
test_statements_past_sqlites_limits_are_refused_with_its_messages :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, err.kind == .None, "open: %s", err.message) do return
	defer db.store_close(store)
	limit := db.SQL_MAX_COLUMN
	refused := [][2]string {
		{fmt.tprintf("CREATE TABLE wide (%s)", repeat_list("c", limit + 1, true)), "too many columns on wide"},
		{fmt.tprintf("SELECT %s", repeat_list("1", limit + 1)), "too many columns in result set"},
		{fmt.tprintf("SELECT x FROM t ORDER BY %s", repeat_list("x", limit + 1)), "too many terms in ORDER BY clause"},
		{fmt.tprintf("SELECT x FROM t GROUP BY %s", repeat_list("x", limit + 1)), "too many terms in GROUP BY clause"},
		{fmt.tprintf("CREATE INDEX i ON t (%s)", repeat_list("x", limit + 1)), "too many columns in index"},
		{fmt.tprintf("UPDATE t SET %s", repeat_list("x = 1", limit + 1)), "too many columns in set list"},
		{fmt.tprintf("SELECT 1 WHERE 1 IN (%s)", repeat_list("?", db.SQL_MAX_PARAMETER + 1)), "too many SQL variables"},
		{"SELECT ?32767", "variable number must be between ?1 and ?32766"},
	}
	run_done(t, store, "CREATE TABLE t (x)")
	for case_ in refused {
		failure := run_error(t, store, case_[0])
		testing.expectf(t, strings.contains(failure.message, case_[1]), "%.40s...: %q, not %q", case_[0], failure.message, case_[1])
	}
	// The limit itself is allowed.
	run_done(t, store, fmt.tprintf("CREATE TABLE widest (%s)", repeat_list("c", limit, true)))
	run_done(t, store, fmt.tprintf("SELECT x FROM t ORDER BY %s", repeat_list("x", limit)))
	run_done(t, store, fmt.tprintf("SELECT %s", repeat_list("1", limit)))
	// ADD COLUMN past it is refused as CREATE is.
	failure := run_error(t, store, "ALTER TABLE widest ADD COLUMN one_more")
	testing.expectf(t, strings.contains(failure.message, "too many columns on widest"), "ADD COLUMN: %s", failure.message)
}

// NOCASE lowers the ASCII letters and nothing else, as SQLite does (DE-44):
// 'É' and 'é' are two keys of a UNIQUE NOCASE column.
@(test)
test_nocase_folds_ascii_letters_only :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, err.kind == .None, "open: %s", err.message) do return
	defer db.store_close(store)
	testing.expect_value(t, scalar(t, store, "SELECT 'É' = 'é' COLLATE NOCASE").i, 0)
	testing.expect_value(t, scalar(t, store, "SELECT 'ÄbC' = 'Äbc' COLLATE NOCASE").i, 1)
	run_done(t, store, "CREATE TABLE u (n TEXT COLLATE NOCASE UNIQUE)")
	run_done(t, store, "INSERT INTO u VALUES ('É'), ('é'), ('a')")
	testing.expect(t, !db.error_ok(run_error(t, store, "INSERT INTO u VALUES ('A')")), "'A' and 'a' are one NOCASE key")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM u WHERE n = 'É'").i, 1)
	testing.expect_value(t, scalar(t, store, "SELECT count(DISTINCT n) FROM u").i, 3)
	// Sorted by bytes after lowering A to Z: 'a', then 'É' (C3 89), then 'é' (C3 A9).
	testing.expect_value(t, scalar(t, store, "SELECT group_concat(n, '') FROM (SELECT n FROM u ORDER BY n)").s, "aÉé")
}

