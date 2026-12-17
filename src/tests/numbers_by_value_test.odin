package tests

import "core:strings"
import "core:testing"

import db "../engine"

// The engine's own numeric types (unsigned, 128-bit, boolean) order, group,
// unite and count DISTINCT by their value, as `<` and `=` compare them and as
// SQLite would (DE-111, decided 2026-12-16): `true` is 1 and an unsigned 5 is
// 5. They had key spaces of their own.

@(private = "file")
nv_rows :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) -> string {
	stmt := db.embed_prepare(conn, sql)
	if !testing.expectf(t, stmt != nil, "prepare %s: %s", sql, db.embed_error(conn)) do return ""
	defer db.embed_finalize(stmt)
	parts := make([dynamic]string, context.temp_allocator)
	for {
		has_row, err := db.embed_step(stmt)
		if !testing.expectf(t, db.error_drop(err), "%s: %s", sql, db.embed_error(conn)) || !has_row do break
		cells := make([dynamic]string, context.temp_allocator)
		for i in 0 ..< db.embed_column_count(stmt) {
			value, _ := db.embed_column_value(stmt, i)
			append(&cells, db.value_format(value, context.temp_allocator))
		}
		append(&parts, strings.join(cells[:], "|", context.temp_allocator))
	}
	return strings.join(parts[:], " ", context.temp_allocator)
}

@(test)
test_engine_numbers_order_and_group_by_value :: proc(t: ^testing.T) {
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	for sql in ([]string {
		"CREATE TABLE m (id INTEGER PRIMARY KEY, u UINTEGER, a BIGINT, b BOOLEAN, h INT128, g UINT128)",
		"INSERT INTO m (id, u, a, b) VALUES (1, 10, NULL, NULL), (2, NULL, 5, NULL), (3, 5, NULL, true), (4, NULL, 2, false)",
		"INSERT INTO m (id, h) VALUES (5, CAST('-170141183460469231731687303715884105728' AS INT128)), (6, CAST('-18446744073709551617' AS INT128)), (7, CAST('-18446744073709551615' AS INT128)), (8, 7), (12, CAST('-18446744073709551616' AS INT128))",
		"INSERT INTO m (id, g) VALUES (9, 340282366920938463463374607431768211455), (10, 18446744073709551616), (11, 18446744073709551615), (13, 3)",
	}) {
		testing.expectf(t, db.error_drop(db.embed_exec(conn, sql)), "%s: %s", sql, db.embed_error(conn))
	}
	// An unsigned 10 after a signed 5, both ways.
	testing.expect_value(t, nv_rows(t, conn, "SELECT coalesce(u, a) FROM m WHERE id <= 4 ORDER BY 1"), "2 5 5 10")
	testing.expect_value(t, nv_rows(t, conn, "SELECT coalesce(u, a) FROM m WHERE id <= 4 ORDER BY 1 DESC"), "10 5 5 2")
	// The unsigned 5 and the signed 5 are one group, one row of a UNION and
	// one DISTINCT value.
	testing.expect_value(t, nv_rows(t, conn, "SELECT coalesce(u, a), count(*) FROM m WHERE id <= 4 GROUP BY 1 ORDER BY 1"), "2|1 5|2 10|1")
	testing.expect_value(t, nv_rows(t, conn, "SELECT u FROM m WHERE id = 3 UNION SELECT a FROM m WHERE id = 2"), "5")
	testing.expect_value(t, nv_rows(t, conn, "SELECT count(DISTINCT coalesce(u, a)) FROM m WHERE id <= 4"), "3")
	testing.expect_value(t, nv_rows(t, conn, "SELECT DISTINCT coalesce(u, a) FROM m WHERE id IN (2, 3)"), "5")
	// true is 1 and false is 0: between the integers, not before them all.
	testing.expect_value(t, nv_rows(t, conn, "SELECT x FROM (SELECT b AS x FROM m WHERE id = 3 UNION ALL SELECT 2 UNION ALL SELECT 0) ORDER BY x"), "0 true 2")
	testing.expect_value(t, nv_rows(t, conn, "SELECT b FROM m WHERE id = 3 UNION SELECT 1"), "true")
	testing.expect_value(t, nv_rows(t, conn, "SELECT b FROM m WHERE id = 4 UNION SELECT 0"), "false")
	// 128-bit integers past what a real tells apart keep their order among
	// themselves and with the 64-bit ones: below every i64, past every u64.
	testing.expect_value(
		t,
		nv_rows(t, conn, "SELECT id FROM m WHERE id >= 5 ORDER BY coalesce(h, g)"),
		"5 6 12 7 13 8 11 10 9",
	)
	testing.expect_value(t, nv_rows(t, conn, "SELECT h FROM m WHERE id = 8 UNION SELECT 7"), "7")
	// An array compares its items the same way.
	testing.expect_value(t, nv_rows(t, conn, "SELECT ARRAY[u] FROM m WHERE id = 3 UNION SELECT ARRAY[a] FROM m WHERE id = 2"), "[5]")
	// Text that spells a 128-bit integer casts to it exactly, not through a
	// double.
	testing.expect_value(
		t,
		nv_rows(t, conn, "SELECT CAST('-18446744073709551615' AS INT128), CAST(' 340282366920938463463374607431768211455' AS UINT128)"),
		"-18446744073709551615|340282366920938463463374607431768211455",
	)
}
