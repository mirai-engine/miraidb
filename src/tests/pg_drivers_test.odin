package tests

import "core:testing"

import db "../engine"

// What psycopg needed from the engine: parameters read as the type the driver
// declared, a boolean column that takes PostgreSQL's spellings, and COPY of a
// query.

@(private = "file")
drivers_store :: proc(t: ^testing.T) -> ^db.Store {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return nil
	return store
}

@(private = "file")
decode :: proc(t: ^testing.T, data: []u8, binary: bool, oid: u32, loc := #caller_location) -> (db.Value, bool) {
	value, ok := db.pg_decode_param(data, binary, oid)
	if !ok do return {}, false
	out := db.value_clone(value, context.temp_allocator)
	db.value_deep_free(value, context.allocator)
	return out, true
}

// A text parameter is read as the type the client declared; with no type, as
// the text it is unless it is a number. 'null' was NULL and 'true' a boolean,
// so a name of 'null' broke a NOT NULL column.
@(test)
test_a_text_parameter_is_read_as_its_declared_type :: proc(t: ^testing.T) {
	text :: proc(s: string) -> []u8 {return transmute([]u8)s}
	for word in ([]string{"null", "NULL", "true", "false"}) {
		value, ok := decode(t, text(word), false, 0)
		testing.expectf(t, ok && value.kind == .String && value.s == word, "%q came back as %v", word, value)
	}
	value, ok := decode(t, text("t"), false, 16)
	testing.expect(t, ok && value.kind == .Bool && value.b)
	value, ok = decode(t, text("off"), false, 16)
	testing.expect(t, ok && value.kind == .Bool && !value.b)
	_, ok = decode(t, text("maybe"), false, 16)
	testing.expect(t, !ok, "a boolean that is none is refused")
	value, ok = decode(t, text("42"), false, 23)
	testing.expect(t, ok && value.kind == .Int && value.i == 42)
	_, ok = decode(t, text("abc"), false, 23)
	testing.expect(t, !ok, "an int4 that is no number is refused")
	value, ok = decode(t, text("2020-01-02 03:04:05"), false, 1114)
	testing.expect(t, ok && value.kind == .Timestamp && value.i == 1_577_934_245_000_000)
	value, ok = decode(t, text("2020-01-02"), false, 1082)
	testing.expect(t, ok && value.kind == .String && value.s == "2020-01-02")
	value, ok = decode(t, text("\\x00ff"), false, 17)
	testing.expect(t, ok && value.kind == .Bytes && len(value.bytes) == 2 && value.bytes[1] == 0xff)
	value, ok = decode(t, text("{1,2,3}"), false, 1005)
	testing.expect(t, ok && value.kind == .Array && len(value.list) == 3 && value.list[2].i == 3)
}

// psycopg sends dates, timestamps, numerics and arrays in binary. A timestamp
// in binary was refused as a parameter it could not decode.
@(test)
test_a_binary_parameter_of_each_driver_type :: proc(t: ^testing.T) {
	// 2020-01-02 03:04:05, in microseconds from 2000-01-01.
	stamp := []u8{0x00, 0x02, 0x3e, 0x1e, 0x36, 0xef, 0x13, 0x40}
	value, ok := decode(t, stamp, true, 1114)
	testing.expect(t, ok && value.kind == .Timestamp && value.i == 1_577_934_245_000_000, "timestamp")
	// 7306 days from 2000-01-01.
	value, ok = decode(t, []u8{0x00, 0x00, 0x1c, 0x8a}, true, 1082)
	testing.expectf(t, ok && value.kind == .String && value.s == "2020-01-02", "date: %v", value)
	// numeric 1.50: two base-10000 digits (1, 5000), weight 0, scale 2.
	value, ok = decode(t, []u8{0, 2, 0, 0, 0, 0, 0, 2, 0, 1, 0x13, 0x88}, true, 1700)
	testing.expectf(t, ok && value.kind == .Float && value.f == 1.5, "numeric: %v", value)
	// numeric -12345.678: digits 1, 2345, 6780, weight 1, scale 3.
	value, ok = decode(t, []u8{0, 3, 0, 1, 0x40, 0, 0, 3, 0, 1, 0x09, 0x29, 0x1a, 0x7c}, true, 1700)
	testing.expectf(t, ok && value.kind == .Float && value.f == -12345.678, "negative numeric: %v", value)
	// jsonb: a version byte, then the text.
	value, ok = decode(t, []u8{1, '{', '}'}, true, 3802)
	testing.expect(t, ok && value.kind == .String && value.s == "{}", "jsonb")
	// int8[] {5, NULL}: one dimension, a null flag, the element type, then
	// the length and lower bound, then each element.
	array := []u8 {
		0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 20,
		0, 0, 0, 2, 0, 0, 0, 1,
		0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 5,
		0xff, 0xff, 0xff, 0xff,
	}
	value, ok = decode(t, array, true, 1016)
	testing.expectf(t, ok && value.kind == .Array && len(value.list) == 2 && value.list[0].i == 5 && value.list[1].kind == .Null, "int8[]: %v", value)
	_, ok = decode(t, []u8{1, 2, 3}, true, 1114)
	testing.expect(t, !ok, "a timestamp of three bytes is refused")
}

// A BOOLEAN column takes PostgreSQL's spellings of a boolean, as a literal
// or a text parameter writes them.
@(test)
test_a_boolean_column_takes_postgresql_spellings :: proc(t: ^testing.T) {
	store := drivers_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE flags (id INT PRIMARY KEY, f BOOLEAN)")
	run_done(t, store, "INSERT INTO flags VALUES (1, 't'), (2, 'yes'), (3, 'OFF'), (4, '0')")
	rows := run_temp(t, store, "SELECT f FROM flags ORDER BY id")
	if testing.expect_value(t, len(rows.rows), 4) {
		testing.expect(t, rows.rows[0][0].kind == .Bool && rows.rows[0][0].b)
		testing.expect(t, rows.rows[1][0].b)
		testing.expect(t, rows.rows[2][0].kind == .Bool && !rows.rows[2][0].b)
		testing.expect(t, !rows.rows[3][0].b)
	}
	testing.expect(t, run_error(t, store, "INSERT INTO flags VALUES (5, 'maybe')").kind != .None)
}

// COPY (SELECT ...) TO STDOUT writes the query's rows.
@(test)
test_copy_of_a_query :: proc(t: ^testing.T) {
	store := drivers_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE c (id INT PRIMARY KEY, name TEXT)")
	run_done(t, store, "INSERT INTO c VALUES (1, 'a'), (2, NULL), (3, 'c')")
	result := run_temp(t, store, "COPY (SELECT id, name FROM c WHERE id < 3 ORDER BY id) TO STDOUT")
	testing.expect_value(t, result.message, "1\ta\n2\t\\N\n")
	testing.expect(t, run_error(t, store, "COPY (SELECT 1) FROM STDIN").kind != .None)
}
