package tests

import "core:fmt"
import "core:strings"
import "core:testing"

import db "../engine"

// The allocation failure walk (oom_test.odin) over more of the engine (DE-41,
// a fault matrix): each workload runs once per allocation it makes, failing
// that one and every one after it. Each statement works or answers
// Out_Of_Memory, the connection works again once memory is back, and the
// database holds what the statements that worked left, a transaction cut short
// rolled back whole.

@(private = "file")
Oom_Workload :: struct {
	name:       string,
	statements: []string,
	// begin and commit are the statements' indexes of BEGIN and COMMIT, or -1.
	begin:      int,
	commit:     int,
	// dump is one query whose single text answers what the database holds.
	dump:       string,
}

@(private = "file")
oom_matrix_dump :: proc(conn: ^db.Embed_Conn, sql: string) -> string {
	stmt := db.embed_prepare(conn, sql)
	if stmt == nil do return "(no table)"
	defer db.embed_finalize(stmt)
	has_row, err := db.embed_step(stmt)
	if !db.error_ok(err) {
		defer db.error_free(&err)
		return fmt.tprintf("(error %v)", err.kind)
	}
	if !has_row do return "(no row)"
	return strings.clone(db.embed_column_text(stmt, 0), context.temp_allocator)
}

@(private = "file")
oom_matrix_walk :: proc(t: ^testing.T, work: Oom_Workload) {
	states := make([]string, len(work.statements) + 1, context.temp_allocator)
	{
		conn, open_err := db.embed_open("", {persistent = false})
		if !testing.expectf(t, db.error_ok(open_err), "%s: open: %s", work.name, open_err.message) do return
		states[0] = oom_matrix_dump(conn, work.dump)
		for sql, i in work.statements {
			err := db.embed_exec(conn, sql)
			defer db.error_free(&err)
			if !testing.expectf(t, db.error_ok(err), "%s: %s: %s", work.name, sql, err.message) {
				db.embed_close(conn)
				return
			}
			states[i + 1] = oom_matrix_dump(conn, work.dump)
		}
		db.embed_close(conn)
	}
	walked := 0
	failures := 0
	for nth := 1; nth < 200_000; nth += 1 {
		conn, open_err := db.embed_open("", {persistent = false})
		if !testing.expectf(t, db.error_ok(open_err), "%s: open: %s", work.name, open_err.message) do return
		db.oom_inject(nth)
		worked := 0
		refused := false
		for sql in work.statements {
			err := db.embed_exec(conn, sql)
			defer db.error_free(&err)
			if db.error_ok(err) {
				if !testing.expectf(t, !refused, "%s, nth %d: %s worked after a refusal", work.name, nth, sql) do break
				worked += 1
				continue
			}
			if !testing.expectf(t, err.kind == .Out_Of_Memory, "%s, nth %d: %s: %v %s", work.name, nth, sql, err.kind, err.message) do break
			refused = true
			break
		}
		reached := db.oom_injected_calls() >= nth
		db.oom_inject(0)
		in_tx := work.begin >= 0 && worked > work.begin && worked <= work.commit
		if in_tx {
			err := db.embed_exec(conn, "ROLLBACK")
			testing.expectf(t, db.error_ok(err), "%s, nth %d: rollback: %s", work.name, nth, err.message)
			db.error_free(&err)
		}
		want := states[in_tx ? work.begin : worked]
		got := oom_matrix_dump(conn, work.dump)
		testing.expectf(t, got == want, "%s, nth %d, %d statements worked: got %q, want %q", work.name, nth, worked, got, want)
		if refused {
			err := db.embed_exec(conn, "CREATE TABLE after_failure (x)")
			testing.expectf(t, db.error_ok(err), "%s, nth %d: after: %s", work.name, nth, err.message)
			db.error_free(&err)
			failures += 1
		}
		db.embed_close(conn)
		walked = nth
		if !reached || testing.failed(t) do break
	}
	testing.expectf(t, walked > 100 && failures > 0, "%s: the workload made %d allocations, %d refused", work.name, walked, failures)
}

@(test)
test_allocation_failure_walk_over_queries :: proc(t: ^testing.T) {
	backing := context.allocator
	context.allocator = db.oom_allocator(&backing)
	oom_matrix_walk(t, Oom_Workload {
		name = "queries",
		statements = []string {
			"CREATE TABLE p (id INTEGER PRIMARY KEY, g TEXT, v INTEGER, doc TEXT)",
			"INSERT INTO p VALUES (1, 'a', 3, '{\"k\": [1, 2]}'), (2, 'b', 5, '{\"k\": []}'), (3, 'a', 7, NULL), (4, 'c', 1, '[1, {\"x\": 2}]')",
			"CREATE VIEW totals AS SELECT g, sum(v) AS s, count(*) AS n FROM p GROUP BY g",
			"CREATE TABLE out (line TEXT)",
			"INSERT INTO out SELECT g || ':' || s || ':' || n FROM totals ORDER BY g",
			"INSERT INTO out SELECT id || '/' || rank() OVER (PARTITION BY g ORDER BY v DESC) || '/' || sum(v) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) FROM p",
			"INSERT INTO out WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20) SELECT group_concat(i, '-') FROM n",
			"INSERT INTO out SELECT p.id || '=' || j.value FROM p, json_each(p.doc) AS j WHERE p.doc IS NOT NULL",
			"INSERT INTO out SELECT printf('%5.2f|%s|%x', v / 3.0, upper(g), v * 255) FROM p WHERE v IN (SELECT max(v) FROM p GROUP BY g)",
			"DELETE FROM out WHERE line LIKE '%=2%'",
		},
		begin = -1,
		commit = -1,
		dump = "SELECT coalesce(group_concat(line, ','), '') FROM (SELECT line FROM out ORDER BY line)",
	})
}

@(test)
test_allocation_failure_walk_over_schema_changes :: proc(t: ^testing.T) {
	backing := context.allocator
	context.allocator = db.oom_allocator(&backing)
	oom_matrix_walk(t, Oom_Workload {
		name = "schema",
		statements = []string {
			"CREATE TABLE s (id INTEGER PRIMARY KEY, name TEXT NOT NULL, n INTEGER DEFAULT 0)",
			"CREATE UNIQUE INDEX s_name ON s (name)",
			"INSERT INTO s (name, n) VALUES ('a', 1), ('b', 2), ('c', 3)",
			"BEGIN",
			"SAVEPOINT one",
			"ALTER TABLE s ADD COLUMN note TEXT DEFAULT 'x'",
			"UPDATE s SET note = name || n WHERE n > 1",
			"ROLLBACK TO one",
			"ALTER TABLE s RENAME TO renamed",
			"INSERT INTO renamed (name, n) VALUES ('d', 4)",
			"RELEASE one",
			"COMMIT",
			"CREATE TABLE copy AS SELECT name, n * 10 AS ten FROM renamed WHERE n % 2 = 0",
			"DROP INDEX s_name",
		},
		begin = 3,
		commit = 11,
		dump = "SELECT (SELECT group_concat(name || n, ',') FROM (SELECT * FROM renamed ORDER BY id)) || ' / ' || coalesce((SELECT group_concat(name || ten, ',') FROM copy), '-') || ' / ' || (SELECT count(*) FROM sqlite_master)",
	})
}
