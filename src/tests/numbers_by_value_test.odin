package tests

import "core:strings"
import "core:testing"

import db "../engine"

// The engine's own numeric types (unsigned, 128-bit, boolean) and their
// values.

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
	// Text that spells a 128-bit integer casts to it exactly, not through a
	// double.
	testing.expect_value(
		t,
		nv_rows(t, conn, "SELECT CAST('-18446744073709551615' AS INT128), CAST(' 340282366920938463463374607431768211455' AS UINT128)"),
		"-18446744073709551615|340282366920938463463374607431768211455",
	)
}
