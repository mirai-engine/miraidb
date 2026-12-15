package tests

import "core:testing"

import db "../engine"

@(private = "file")
order_int :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) -> []i64 {
	stmt := db.embed_prepare(conn, sql)
	if !testing.expectf(t, stmt != nil, "prepare %s", sql, loc = loc) do return nil
	defer db.embed_finalize(stmt)
	out := make([dynamic]i64, 0, 4, context.temp_allocator)
	for {
		has_row, err := db.embed_step(stmt)
		if !testing.expectf(t, err.kind == .None, "%s: %s", sql, err.message, loc = loc) {
			db.error_free(&err)
			break
		}
		if !has_row do break
		append(&out, db.embed_column_int(stmt, 0))
	}
	return out[:]
}

@(private = "file")
order_exec :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) {
	err := db.embed_exec(conn, sql)
	testing.expectf(t, err.kind == .None, "%s: %s", sql, err.message, loc = loc)
	db.error_free(&err)
}

// A name without a schema that main and temp do not have is an attached
// database's, as SQLite looks it up (DE-23).
@(test)
test_an_unqualified_name_reaches_an_attached_database :: proc(t: ^testing.T) {
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	order_exec(t, conn, "ATTACH DATABASE ':memory:' AS side")
	order_exec(t, conn, "CREATE TABLE side.only_there (v INTEGER)")
	order_exec(t, conn, "INSERT INTO side.only_there VALUES (7), (8)")
	sum := order_int(t, conn, "SELECT sum(v) FROM only_there")
	if testing.expect_value(t, len(sum), 1) do testing.expect_value(t, sum[0], i64(15))
	joined := order_int(t, conn, "SELECT count(*) FROM only_there a JOIN only_there b ON a.v = b.v")
	if testing.expect_value(t, len(joined), 1) do testing.expect_value(t, joined[0], i64(2))
	// main's table of the same name comes first.
	order_exec(t, conn, "CREATE TABLE only_there (v INTEGER)")
	order_exec(t, conn, "INSERT INTO only_there VALUES (100)")
	first := order_int(t, conn, "SELECT sum(v) FROM only_there")
	if testing.expect_value(t, len(first), 1) do testing.expect_value(t, first[0], i64(100))
	// A name no database has is still refused.
	err := db.embed_exec(conn, "SELECT * FROM nowhere")
	testing.expect(t, err.kind != .None)
	db.error_free(&err)
}

// Without ORDER BY, the rows of a table whose INTEGER PRIMARY KEY is its
// rowid come in rowid order, as SQLite's b-tree hands them over, whatever
// order they were inserted in; a subquery's candidates too (DE-24).
@(test)
test_rows_without_order_by_come_in_rowid_order :: proc(t: ^testing.T) {
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	order_exec(t, conn, "CREATE TABLE m (id INTEGER PRIMARY KEY, k INTEGER, w INTEGER)")
	order_exec(t, conn, "CREATE INDEX m_k ON m (k)")
	order_exec(t, conn, "INSERT INTO m VALUES (30, 10, 300), (10, 10, 100), (20, 20, 200)")
	ids := order_int(t, conn, "SELECT id FROM m")
	if testing.expect_value(t, len(ids), 3) {
		testing.expect_value(t, ids[0], i64(10))
		testing.expect_value(t, ids[1], i64(20))
		testing.expect_value(t, ids[2], i64(30))
	}
	by_index := order_int(t, conn, "SELECT w FROM m WHERE k = 10")
	if testing.expect_value(t, len(by_index), 2) do testing.expect_value(t, by_index[0], i64(100))
	order_exec(t, conn, "CREATE TABLE o (x INTEGER)")
	order_exec(t, conn, "INSERT INTO o VALUES (1)")
	scalar_sub := order_int(t, conn, "SELECT (SELECT w FROM m WHERE m.k = 10) FROM o")
	if testing.expect_value(t, len(scalar_sub), 1) do testing.expect_value(t, scalar_sub[0], i64(100))
}

// `UPDATE t SET rowid = n` on a table without an INTEGER PRIMARY KEY moves the
// row to that rowid; a taken one fails as SQLite fails it (DE-04).
@(test)
test_update_set_rowid_moves_the_row :: proc(t: ^testing.T) {
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	order_exec(t, conn, "CREATE TABLE r (x TEXT, n INTEGER)")
	order_exec(t, conn, "INSERT INTO r VALUES ('a', 1), ('b', 2)")
	order_exec(t, conn, "UPDATE r SET rowid = 8, n = 10 WHERE x = 'a'")
	moved := order_int(t, conn, "SELECT rowid FROM r WHERE x = 'a'")
	if testing.expect_value(t, len(moved), 1) do testing.expect_value(t, moved[0], i64(8))
	changed := order_int(t, conn, "SELECT n FROM r WHERE rowid = 8")
	if testing.expect_value(t, len(changed), 1) do testing.expect_value(t, changed[0], i64(10))
	order := order_int(t, conn, "SELECT rowid FROM r")
	if testing.expect_value(t, len(order), 2) do testing.expect_value(t, order[1], i64(8))
	err := db.embed_exec(conn, "UPDATE r SET oid = 8 WHERE x = 'b'")
	testing.expect(t, err.kind != .None)
	db.error_free(&err)
	count := order_int(t, conn, "SELECT count(*) FROM r")
	if testing.expect_value(t, len(count), 1) do testing.expect_value(t, count[0], i64(2))
}
