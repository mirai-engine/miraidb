package tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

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

// lower(), upper() and LIKE in the native format fold every letter, as
// PostgreSQL does; under SQLite's rules they fold A to Z only, which
// scripts/sqlite_face.py checks against SQLite itself (DE-78).
@(test)
test_the_native_format_folds_unicode_letters :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, err.kind == .None, "open: %s", err.message) do return
	defer db.store_close(store)
	testing.expect_value(t, scalar(t, store, "SELECT lower('ÉA')").s, "éa")
	testing.expect_value(t, scalar(t, store, "SELECT upper('éa')").s, "ÉA")
	testing.expect_value(t, scalar(t, store, "SELECT 'É' LIKE 'é'").i, 1)
	testing.expect_value(t, scalar(t, store, "SELECT 'xÄb' LIKE '%äB'").i, 1)
}

// A row whose foreign key names a row of its own table looks its parent up
// by key, not by reading the table: loading a chain was quadratic (DE-32).
@(test)
test_a_table_that_references_itself_loads_in_linear_time :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, err.kind == .None, "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "PRAGMA foreign_keys = ON")
	run_done(t, store, "CREATE TABLE node (id INTEGER PRIMARY KEY, up INTEGER REFERENCES node (id))")
	run_done(t, store, "CREATE TABLE tag (name TEXT UNIQUE, up TEXT REFERENCES tag (name))")
	started := time.tick_now()
	run_done(t, store, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000) INSERT INTO node SELECT i, CASE WHEN i > 1 THEN i - 1 END FROM n")
	run_done(t, store, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000) INSERT INTO tag SELECT 't' || i, CASE WHEN i > 1 THEN 't' || (i - 1) END FROM n")
	took := time.tick_since(started)
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM node").i, 20000)
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM tag").i, 20000)
	// Quadratic, these took minutes (62 s in all); by key, well under a second
	// each. A build with AddressSanitizer runs several times slower and took
	// 10.05 s beside the rest of the suite, so it gets 30 s: still far under the
	// quadratic time, which it multiplies too.
	limit := 30 * time.Second when .Address in ODIN_SANITIZER_FLAGS else 10 * time.Second
	testing.expectf(t, took < limit, "loading took %v", took)
	// A missing parent is still refused, by either path.
	testing.expect(t, !db.error_ok(run_error(t, store, "INSERT INTO node VALUES (30000, 29999)")))
	testing.expect(t, !db.error_ok(run_error(t, store, "INSERT INTO tag VALUES ('x', 'nope')")))
	// A parent this transaction wrote, then deleted, is found and then gone;
	// so is a committed parent the transaction deleted.
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	exec :: proc(conn: ^db.Embed_Conn, sql: string) -> bool {
		return db.error_drop(db.embed_exec(conn, sql))
	}
	testing.expect(t, exec(conn, "PRAGMA foreign_keys = ON"))
	testing.expect(t, exec(conn, "CREATE TABLE tag (name TEXT UNIQUE, up TEXT REFERENCES tag (name))"))
	testing.expect(t, exec(conn, "INSERT INTO tag VALUES ('t1', NULL), ('t2', 't1')"))
	testing.expect(t, exec(conn, "BEGIN"))
	testing.expect(t, exec(conn, "INSERT INTO tag VALUES ('p', NULL)"))
	testing.expect(t, exec(conn, "INSERT INTO tag VALUES ('c', 'p')"), "a parent written in the transaction is found")
	testing.expect(t, exec(conn, "DELETE FROM tag WHERE name = 'c'"))
	testing.expect(t, exec(conn, "DELETE FROM tag WHERE name = 'p'"))
	testing.expect(t, !exec(conn, "INSERT INTO tag VALUES ('c2', 'p')"), "a parent deleted in the transaction is gone")
	testing.expect(t, exec(conn, "INSERT INTO tag VALUES ('c3', 't1')"), "a committed parent is found")
	testing.expect(t, exec(conn, "DELETE FROM tag WHERE name IN ('t2', 'c3')"))
	testing.expect(t, exec(conn, "DELETE FROM tag WHERE name = 't1'"))
	testing.expect(t, !exec(conn, "INSERT INTO tag VALUES ('c4', 't1')"), "a committed parent deleted in the transaction is gone")
	testing.expect(t, exec(conn, "ROLLBACK"))
}

// DROP TABLE of a parent runs SQLite's implicit DELETE while foreign keys are
// enforced (DE-82): a child left without its parent fails the DROP, a
// cascading one follows it, and no trigger fires. It used to pass and leave
// the children pointing at nothing.
@(test)
test_dropping_a_parent_runs_the_implicit_delete :: proc(t: ^testing.T) {
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	exec :: proc(conn: ^db.Embed_Conn, sql: string) -> bool {
		return db.error_drop(db.embed_exec(conn, sql))
	}
	count :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) -> i64 {
		stmt := db.embed_prepare(conn, sql)
		if !testing.expectf(t, stmt != nil, "%s: %s", sql, db.embed_error(conn)) do return -1
		defer db.embed_finalize(stmt)
		has_row, err := db.embed_step(stmt)
		if !db.error_drop(err) || !has_row do return -1
		return db.embed_column_int(stmt, 0)
	}
	for sql in ([]string {
		"PRAGMA foreign_keys = ON",
		"CREATE TABLE p (id INTEGER PRIMARY KEY)",
		"CREATE TABLE c (pid INTEGER REFERENCES p (id))",
		"CREATE TABLE q (id INTEGER PRIMARY KEY)",
		"CREATE TABLE d (qid INTEGER REFERENCES q (id) ON DELETE CASCADE)",
		"CREATE TABLE log (x)",
		"CREATE TRIGGER q_gone AFTER DELETE ON q BEGIN INSERT INTO log VALUES (old.id); END",
		"INSERT INTO p VALUES (1), (2)",
		"INSERT INTO c VALUES (1)",
		"INSERT INTO q VALUES (1)",
		"INSERT INTO d VALUES (1), (1)",
	}) {
		testing.expectf(t, exec(conn, sql), "%s: %s", sql, db.embed_error(conn))
	}
	testing.expect(t, !exec(conn, "DROP TABLE p"), "a parent whose child would be left is not dropped")
	testing.expect_value(t, count(t, conn, "SELECT count(*) FROM p"), 2)
	testing.expect(t, exec(conn, "DROP TABLE q"), db.embed_error(conn))
	testing.expect_value(t, count(t, conn, "SELECT count(*) FROM d"), 0)
	testing.expect_value(t, count(t, conn, "SELECT count(*) FROM log"), 0)
	testing.expect(t, exec(conn, "DELETE FROM c"))
	testing.expect(t, exec(conn, "DROP TABLE p"), db.embed_error(conn))
	// With foreign keys off, the DROP does not look at the children.
	testing.expect(t, exec(conn, "PRAGMA foreign_keys = OFF"))
	testing.expect(t, exec(conn, "CREATE TABLE p2 (id INTEGER PRIMARY KEY)"))
	testing.expect(t, exec(conn, "CREATE TABLE c2 (pid INTEGER REFERENCES p2 (id))"))
	testing.expect(t, exec(conn, "INSERT INTO p2 VALUES (1)"))
	testing.expect(t, exec(conn, "INSERT INTO c2 VALUES (1)"))
	testing.expect(t, exec(conn, "DROP TABLE p2"), db.embed_error(conn))
}
