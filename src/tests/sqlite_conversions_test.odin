package tests

import "core:strings"
import "core:testing"

import db "../engine"

// Under SQLite's rules a function reads its arguments as SQLite's does
// (DE-81): a number where it wants text is its text, a text where it wants a
// number is the number it spells, and a math function given no number answers
// NULL. scripts/sqlite_conversions.py compares every scalar function with
// SQLite; these are a case of each rule.

@(private = "file")
conv_answer :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) -> string {
	stmt := db.embed_prepare(conn, sql)
	if stmt == nil do return strings.concatenate({"prepare error: ", db.embed_error(conn)}, context.temp_allocator)
	defer db.embed_finalize(stmt)
	has_row, err := db.embed_step(stmt)
	if !db.error_drop(err) do return "error"
	if !has_row do return "none"
	value, _ := db.embed_column_value(stmt, 0)
	kind := ""
	#partial switch value.kind {
	case .Null:
		return "null"
	case .Bool:
		return value.b ? "integer 1" : "integer 0"
	case .Int:
		kind = "integer"
	case .Float:
		kind = "real"
	case .String:
		kind = "text"
	case .Bytes:
		kind = "blob"
	}
	text := value.kind == .Bytes ? strings.concatenate({"x", db.value_format(value, context.temp_allocator)}, context.temp_allocator) : db.value_format(value, context.temp_allocator)
	return strings.concatenate({kind, " ", text}, context.temp_allocator)
}

@(test)
test_functions_read_their_arguments_as_sqlite_does :: proc(t: ^testing.T) {
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	conn.store.sqlite_names = true
	conn.store.sqlite_rules = true
	cases := [][2]string {
		// A text that is a number, for a math function; any other is NULL.
		{"SELECT cos('0')", "real 1"},
		{"SELECT sqrt(' 16 ')", "real 4"},
		{"SELECT sqrt('abc')", "null"},
		{"SELECT exp(x'30')", "null"},
		{"SELECT pow('2', 3)", "real 8"},
		{"SELECT sign('-2.5')", "integer -1"},
		{"SELECT sin(true)", "real 0.8414709848078965"},
		// ceil() and floor() of an integer are that integer.
		{"SELECT ceil(12)", "integer 12"},
		{"SELECT floor('7')", "integer 7"},
		{"SELECT trunc(-3)", "integer -3"},
		{"SELECT ceil(2.5)", "real 3"},
		// abs() and round() read a text as sqlite3_value_double does.
		{"SELECT abs('-12')", "real 12"},
		{"SELECT abs('x')", "real 0"},
		{"SELECT abs(-3)", "integer 3"},
		{"SELECT round('2.5')", "real 3"},
		{"SELECT round(2.567, '1')", "real 2.6"},
		{"SELECT round(2.5, NULL)", "null"},
		// char() and zeroblob() read integers.
		{"SELECT char('65', 66.9)", "text AB"},
		{"SELECT length(zeroblob(NULL))", "integer 0"},
		// A number where a function wants text is its text.
		{"SELECT substr(12345, 2, 2)", "text 23"},
		{"SELECT substr('abcdef', '2', 2.9)", "text bc"},
		{"SELECT replace(12321, 2, 'x')", "text 1x3x1"},
		{"SELECT replace(12, '', NULL)", "text 12"},
		{"SELECT ltrim(0.5, 0)", "text .5"},
		{"SELECT upper(x'6162')", "text AB"},
		{"SELECT unicode(x'3132')", "integer 49"},
		{"SELECT instr(12345, 34)", "integer 3"},
		{"SELECT like(1, 1)", "integer 1"},
		// A blob is cut and searched by bytes.
		{"SELECT hex(substr(x'010203', 2))", "text 0203"},
		{"SELECT instr(x'010203', x'0203')", "integer 2"},
		// The JSON functions read a number as JSON; a blob cannot be a value.
		{"SELECT json_quote(json(12))", "text 12"},
		{"SELECT json_array(x'01')", "error"},
		{"SELECT json_error_position(NULL)", "null"},
		// unhex(X, Y) skips what Y lists, where it is no digit.
		{"SELECT hex(unhex('12-34', '-'))", "text 1234"},
		{"SELECT hex(unhex('1234', '12'))", "text 1234"},
		{"SELECT unhex('12', NULL)", "null"},
		// log(B, X), and the escape of like() read before the texts.
		{"SELECT log(2, 8)", "real 3"},
		{"SELECT log(2, x'38')", "real 3"},
		{"SELECT log(-2, 8)", "null"},
		{"SELECT like('a', NULL, 'xy')", "error"},
		{"SELECT subtype(json_array(1))", "integer 74"},
		{"SELECT degrees(pi())", "real 180"},
	}
	for c in cases {
		got := conv_answer(t, conn, c[0])
		testing.expectf(t, got == c[1], "%s: want %s, got %s", c[0], c[1], got)
	}
}

@(test)
test_json_functions_follow_sqlites_rules :: proc(t: ^testing.T) {
	// The JSON functions' own rules, as SQLite 3.54.1 has them (DE-118): a path
	// is text that starts with `$`, a malformed document is an error, a NULL
	// path is NULL for a reader and skipped by a setter, a blob that is no
	// JSONB is the JSON text its bytes spell.
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	conn.store.sqlite_names = true
	conn.store.sqlite_rules = true
	cases := [][2]string {
		{"SELECT json_extract('{\"a\":1}', 'a')", "error"},
		{"SELECT json_remove('[1,2]', 0)", "error"},
		{"SELECT json_set('[1]', 2.5, 0)", "error"},
		{"SELECT json_extract('[1]', NULL)", "null"},
		{"SELECT json_extract('x', NULL)", "error"},
		{"SELECT json_type('x')", "error"},
		{"SELECT json_array_length('x')", "error"},
		{"SELECT json_extract('[1]')", "null"},
		{"SELECT jsonb_extract('[1]')", "null"},
		{"SELECT json_remove('[1, 2]')", "text [1,2]"},
		{"SELECT json_insert('[1]', NULL, 5, '$[#]', 2)", "text [1,2]"},
		{"SELECT json_insert(NULL, '$')", "error"},
		{"SELECT json_patch('x', NULL)", "error"},
		{"SELECT json_patch(1, 2)", "text 2"},
		{"SELECT json(x'5b315d')", "text [1]"},
		{"SELECT json_quote(x'01')", "error"},
		{"SELECT json_valid(x'5b315d')", "integer 1"},
		{"SELECT json_valid('[1]', 4)", "integer 0"},
		{"SELECT json_valid('[1]', '2')", "integer 1"},
		{"SELECT json_valid(NULL, 0)", "error"},
		{"SELECT json_valid(NULL, 1)", "null"},
		{"SELECT json_valid(jsonb('[1]'), 8)", "integer 1"},
	}
	for c in cases {
		got := conv_answer(t, conn, c[0])
		testing.expectf(t, got == c[1], "%s: want %s, got %s", c[0], c[1], got)
	}
}
