package tests

import "core:strings"
import "core:testing"

import db "../engine"

// Text and bytes that nest past what the stack holds are refused with an
// error, never followed into an overflow (AUDIT-14 R-6, R-9).

@(private = "file")
nested :: proc(open, middle, close: string, levels: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< levels do strings.write_string(&b, open)
	strings.write_string(&b, middle)
	for _ in 0 ..< levels do strings.write_string(&b, close)
	return strings.to_string(b)
}

@(private = "file")
parse_kind :: proc(text: string) -> db.Error_Kind {
	query, err := db.sql_parse(text)
	db.query_destroy(&query)
	kind := err.kind
	db.error_free(&err)
	return kind
}

@(test)
test_statements_that_nest_too_deep_are_refused :: proc(t: ^testing.T) {
	deep := db.MAX_SELECT_DEPTH + 1
	shapes := []string {
		nested("SELECT * FROM (", "SELECT 1", ")", deep),
		nested("SELECT (", "SELECT 1", ")", deep),
		nested("SELECT EXISTS (", "SELECT 1", ")", deep),
		strings.concatenate({"SELECT ", nested("NOT ", "1", "", db.MAX_EXPRESSION_DEPTH + 1)}, context.temp_allocator),
		strings.concatenate({"SELECT ", nested("- ", "1", "", db.MAX_EXPRESSION_DEPTH + 1)}, context.temp_allocator),
		strings.concatenate({"SELECT 1", nested("", "", " ISNULL", db.MAX_EXPRESSION_DEPTH + 1)}, context.temp_allocator),
		strings.concatenate({"SELECT 'a'", nested("", "", " COLLATE NOCASE", db.MAX_EXPRESSION_DEPTH + 1)}, context.temp_allocator),
		strings.concatenate({"SELECT 1", nested("", "", " BETWEEN 1 AND 1", db.MAX_EXPRESSION_DEPTH + 1)}, context.temp_allocator),
		strings.concatenate({"SELECT 1", nested("", "", " UNION SELECT 1", db.MAX_COMPOUND_TERMS)}, context.temp_allocator),
	}
	for shape in shapes {
		testing.expectf(t, parse_kind(shape) == .Sql_Unsupported, "not refused: %.60s...", shape)
	}
	// What fits runs, the compound terms included: a term no longer reads the
	// rest of the chain by recursion.
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, err.kind == .None, "open: %s", err.message) do return
	defer db.store_close(store)
	fits := []string {
		nested("SELECT * FROM (", "SELECT 1", ")", db.MAX_SELECT_DEPTH - 1),
		strings.concatenate({"SELECT ", nested("NOT ", "1", "", 90)}, context.temp_allocator),
		strings.concatenate({"SELECT count(*) FROM (SELECT 1", nested("", "", " UNION ALL SELECT 1", db.MAX_COMPOUND_TERMS - 1), ")"}, context.temp_allocator),
	}
	for statement in fits {
		result, run_err := db.sql_execute(store, statement)
		testing.expectf(t, run_err.kind == .None, "%.60s...: %s", statement, run_err.message)
		db.error_free(&run_err)
		db.sql_result_destroy(&result)
	}
	// A VALUES of many rows is not a compound of as many terms.
	rows := strings.concatenate({"SELECT count(*) FROM (VALUES (1)", nested("", "", ", (1)", 2 * db.MAX_COMPOUND_TERMS), ")"}, context.temp_allocator)
	testing.expect_value(t, scalar(t, store, rows).i, i64(2 * db.MAX_COMPOUND_TERMS + 1))
}

@(test)
test_a_value_nested_too_deep_does_not_decode :: proc(t: ^testing.T) {
	encode :: proc(levels: int) -> []u8 {
		value := db.value_int(1)
		for _ in 0 ..< levels {
			items := make([]db.Value, 1)
			items[0] = value
			value = db.value_array(items)
		}
		defer db.value_deep_free(value, context.allocator)
		w: db.Byte_Writer
		db.bw_init(&w)
		db.value_encode(&w, value)
		return db.bw_bytes(&w)
	}
	decodes :: proc(data: []u8) -> bool {
		r: db.Byte_Reader
		db.br_init(&r, data)
		value := db.value_decode(&r, context.allocator)
		defer db.value_deep_free(value, context.allocator)
		return !r.bad
	}
	fits := encode(db.MAX_VALUE_DEPTH)
	defer delete(fits)
	testing.expect(t, decodes(fits), "an array as deep as the limit decodes")
	too_deep := encode(2000)
	defer delete(too_deep)
	testing.expect(t, !decodes(too_deep), "an array 2000 deep is refused")
}
