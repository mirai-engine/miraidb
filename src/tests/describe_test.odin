package tests

import "core:testing"

import db "../engine"

@(test)
test_result_column_origins :: proc(t: ^testing.T) {
	// A result column that names a table's column has an origin: the table's
	// real name (not its alias), the column and its type. An expression has
	// none, and a statement whose source is not a table answers nothing rather
	// than a guess. This is what sqlite3_column_table_name, _origin_name and
	// _decltype read.
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	setup := db.embed_exec(conn, "CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, score REAL)")
	testing.expect(t, db.error_drop(setup))

	stmt := db.embed_prepare(conn, "SELECT p.name, score * 2, id AS key FROM people p")
	if !testing.expect(t, stmt != nil) do return
	origins := db.embed_column_origins(stmt)
	defer db.embed_column_origins_destroy(origins)
	if testing.expect_value(t, len(origins), 3) {
		testing.expect_value(t, origins[0].table, "people")
		testing.expect_value(t, origins[0].column, "name")
		testing.expect_value(t, origins[0].decltype, "TEXT")
		testing.expect_value(t, origins[1].table, "")
		testing.expect_value(t, origins[2].column, "id")
		testing.expect_value(t, origins[2].decltype, "INTEGER")
	}
	db.embed_finalize(stmt)

	derived := db.embed_prepare(conn, "SELECT name FROM (SELECT name FROM people) AS d")
	if testing.expect(t, derived != nil) {
		testing.expect(t, db.embed_column_origins(derived) == nil)
		db.embed_finalize(derived)
	}

	// Inside an open transaction the description sees the tables it created.
	testing.expect(t, db.error_drop(db.embed_exec(conn, "BEGIN")))
	testing.expect(t, db.error_drop(db.embed_exec(conn, "CREATE TABLE later (v BLOB)")))
	fresh := db.embed_prepare(conn, "SELECT v FROM later")
	if testing.expect(t, fresh != nil) {
		later := db.embed_column_origins(fresh)
		defer db.embed_column_origins_destroy(later)
		if testing.expect_value(t, len(later), 1) do testing.expect_value(t, later[0].decltype, "BLOB")
		db.embed_finalize(fresh)
	}
	testing.expect(t, db.error_drop(db.embed_exec(conn, "ROLLBACK")))
}

@(test)
test_empty_aggregate_bare_column :: proc(t: ^testing.T) {
	store := fresh_db(t, "empty_aggregate")
	if store == nil do return
	defer cleanup_db(store, "empty_aggregate")
	run_done(t, store, "CREATE TABLE p (id INTEGER PRIMARY KEY, score REAL)")

	// An aggregate over no row answers one row, and a bare column in it is
	// NULL: it used to fail with "column id does not exist" until the table had
	// a row.
	result, err := db.sql_execute(store, "SELECT count(*), id * 2, p.score FROM p")
	defer db.sql_result_destroy(&result)
	if testing.expectf(t, db.error_ok(err), "empty aggregate: %s", err.message) && testing.expect_value(t, len(result.rows), 1) {
		testing.expect_value(t, result.rows[0][0].i, i64(0))
		testing.expect_value(t, result.rows[0][1].kind, db.Value_Kind.Null)
		testing.expect_value(t, result.rows[0][2].kind, db.Value_Kind.Null)
	}
	grouped, grouped_err := db.sql_execute(store, "SELECT count(*) FROM p GROUP BY score")
	defer db.sql_result_destroy(&grouped)
	testing.expect(t, db.error_ok(grouped_err))
	testing.expect_value(t, len(grouped.rows), 0)
}

@(test)
test_expression_column_names :: proc(t: ^testing.T) {
	store := fresh_db(t, "expression_names")
	if store == nil do return
	defer cleanup_db(store, "expression_names")
	run_done(t, store, "CREATE TABLE p (id INTEGER PRIMARY KEY, score REAL)")

	// An unaliased expression is ?column? by default, and named by its text
	// when the store asks for SQLite's names.
	named, _ := db.sql_execute(store, "SELECT count(*), 1+2, id AS k FROM p")
	defer db.sql_result_destroy(&named)
	testing.expect_value(t, named.columns[0], "?column?")
	store.sqlite_names = true
	sqlite_named, _ := db.sql_execute(store, "SELECT count(*), 1+2, id AS k FROM p")
	defer db.sql_result_destroy(&sqlite_named)
	if testing.expect_value(t, len(sqlite_named.columns), 3) {
		testing.expect_value(t, sqlite_named.columns[0], "count(*)")
		testing.expect_value(t, sqlite_named.columns[1], "1+2")
		testing.expect_value(t, sqlite_named.columns[2], "k")
	}
}

// describe_names reads a statement's column names as they stand.
@(private = "file")
describe_names :: proc(stmt: ^db.Embed_Statement) -> []string {
	names := make([]string, db.embed_column_count(stmt), context.temp_allocator)
	for &name, i in names do name = db.embed_column_name(stmt, i)
	return names
}

@(private = "file")
describe_open :: proc(t: ^testing.T, sqlite: bool) -> ^db.Embed_Conn {
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return nil
	conn.store.sqlite_names = sqlite
	conn.store.sqlite_rules = sqlite
	for sql in ([]string {
		"CREATE TABLE t (a INTEGER PRIMARY KEY, b TEXT, c REAL)",
		"CREATE TABLE u (a INTEGER, d TEXT)",
		"CREATE VIEW v AS SELECT a, b AS bee, a + 1 FROM t",
		"INSERT INTO t VALUES (1, 'x', 1.5), (2, 'y', 2.5)",
		"INSERT INTO u VALUES (1, 'p')",
	}) {
		testing.expectf(t, db.error_drop(db.embed_exec(conn, sql)), "%s: %s", sql, db.embed_error(conn))
	}
	return conn
}

@(test)
test_columns_before_the_first_step_come_from_the_plan :: proc(t: ^testing.T) {
	// sqlite3_column_count and _name before the first step answer what the
	// statement will return without running it, as SQLite answers them from
	// the program it prepared (DE-117): better-sqlite3 asks them right after
	// prepare, before binding, to tell a query from a write. They used to run
	// the statement: a RETURNING answered no column, a query with unbound
	// parameters failed and answered none, and the run made the statement
	// "active", so redefining a function failed beside one only prepared.
	for sqlite in ([]bool{true, false}) {
		conn := describe_open(t, sqlite)
		if conn == nil do return
		defer db.embed_close(conn)
		for sql in ([]string {
			"SELECT * FROM t",
			"SELECT a, b AS x, a + 1, 'lit', ?1 + 1 FROM t",
			"SELECT ?1 + 1",
			"SELECT * FROM t JOIN u USING (a)",
			"SELECT t.*, u.d FROM t, u",
			"SELECT * FROM v",
			"SELECT * FROM (SELECT a, b FROM t) AS s",
			"WITH w(p, q) AS (SELECT a, b FROM t) SELECT * FROM w",
			"WITH w AS (SELECT a, b AS bb FROM t) SELECT * FROM w",
			"WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 3) SELECT * FROM r",
			"SELECT a AS first FROM t UNION ALL SELECT d FROM u ORDER BY 1",
			"VALUES (1, 2), (3, 4)",
			"SELECT count(*), max(a) FROM t WHERE a > ?",
			"SELECT * FROM t AS x JOIN t AS y ON x.a = y.a",
			"SELECT * FROM t NATURAL JOIN u",
			// Under SQLite's names the rowid of t is named a, its key (DE-116).
			"SELECT rowid, oid, t._rowid_, * FROM t",
			"SELECT rowid FROM u",
			"INSERT INTO t (b) VALUES (?1) RETURNING a + 1, b AS bee, *",
			"UPDATE t SET b = 'q' WHERE a = 1 RETURNING *",
			"DELETE FROM t WHERE a = 2 RETURNING a",
			"INSERT INTO t (b) VALUES ('z')",
			"CREATE TABLE z (x)",
		}) {
			stmt := db.embed_prepare(conn, sql)
			if !testing.expectf(t, stmt != nil, "prepare %s: %s", sql, db.embed_error(conn)) do continue
			before := describe_names(stmt)
			testing.expectf(t, !db.embed_busy(stmt), "%s: only prepared, it is not busy", sql)
			_, step_err := db.embed_step(stmt)
			testing.expectf(t, db.error_drop(step_err), "%s: %s", sql, db.embed_error(conn))
			after := describe_names(stmt)
			same := len(before) == len(after)
			for name, i in before do if same && name != after[i] do same = false
			testing.expectf(t, same, "sqlite %v, %s: %v before the step, %v after", sqlite, sql, before, after)
			db.embed_finalize(stmt)
		}
	}

	conn := describe_open(t, true)
	if conn == nil do return
	defer db.embed_close(conn)
	// A RETURNING names its columns and writes nothing until it steps.
	returning := db.embed_prepare(conn, "INSERT INTO t (b) VALUES ('z') RETURNING a, b AS bee")
	if testing.expect(t, returning != nil) {
		names := describe_names(returning)
		testing.expect(t, len(names) == 2 && names[0] == "a" && names[1] == "bee")
		db.embed_finalize(returning)
	}
	count := db.embed_prepare(conn, "SELECT count(*) FROM t")
	if testing.expect(t, count != nil) {
		has_row, _ := db.embed_step(count)
		testing.expect(t, has_row && db.embed_column_int(count, 0) == 2)
		db.embed_finalize(count)
	}
	// Under SQLite's names an expression is named by its text, under the
	// engine's PostgreSQL's ?column?.
	expression := db.embed_prepare(conn, "SELECT ?1 + 1 FROM t")
	if testing.expect(t, expression != nil) {
		names := describe_names(expression)
		testing.expect(t, len(names) == 1 && names[0] == "?1 + 1")
		// An unbound parameter runs as NULL, as SQLite reads it.
		has_row, step_err := db.embed_step(expression)
		testing.expectf(t, db.error_drop(step_err) && has_row, "unbound: %s", db.embed_error(conn))
		testing.expect_value(t, db.embed_column_type(expression, 0), db.Value_Kind.Null)
		testing.expect(t, db.embed_busy(expression))
		db.embed_reset(expression)
		testing.expect(t, !db.embed_busy(expression))
		db.embed_finalize(expression)
	}
	// An unbound LIMIT is NULL, which SQLite refuses as a datatype mismatch.
	for sql in ([]string{"SELECT a FROM t LIMIT ?", "SELECT a FROM t LIMIT 1 OFFSET ?"}) {
		limited := db.embed_prepare(conn, sql)
		if !testing.expect(t, limited != nil) do continue
		_, limit_err := db.embed_step(limited)
		testing.expectf(t, limit_err.kind == .Invalid_Type, "%s: %v", sql, limit_err.kind)
		db.error_free(&limit_err)
		db.embed_finalize(limited)
	}
	// A statement whose columns only a run tells (a table function) is run
	// with its parameters as bound, NULL for the rest, and only its names are
	// kept: the step runs it again with what was bound since.
	table_function := db.embed_prepare(conn, "SELECT * FROM json_each(?1)")
	if testing.expect(t, table_function != nil) {
		testing.expect_value(t, db.embed_column_count(table_function), 8)
		testing.expect(t, db.error_drop(db.embed_bind_text(table_function, 0, "[7, 8]")))
		has_row, step_err := db.embed_step(table_function)
		testing.expect(t, db.error_drop(step_err) && has_row)
		testing.expect_value(t, db.embed_column_name(table_function, 1), "value")
		testing.expect_value(t, db.embed_column_int(table_function, 1), i64(7))
		db.embed_finalize(table_function)
	}
	// Without parameters it runs once, there, and the step reads that run;
	// it is not busy until it steps, after a reset too.
	constant := db.embed_prepare(conn, "SELECT * FROM json_each('[1]')")
	if testing.expect(t, constant != nil) {
		for _ in 0 ..< 2 {
			testing.expect_value(t, db.embed_column_count(constant), 8)
			testing.expect(t, !db.embed_busy(constant))
			has_row, _ := db.embed_step(constant)
			testing.expect(t, has_row && db.embed_busy(constant))
			db.embed_reset(constant)
		}
		db.embed_finalize(constant)
	}
}
