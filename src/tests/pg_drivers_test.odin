package tests

import "core:testing"

import db "../engine"

// What psycopg and SQLAlchemy needed from the engine (scripts/pg_drivers.py
// runs them for real): parameters read as the type the driver declared, the
// set-returning functions and boolean aggregates the reflection queries use,
// casts to an enum, DROP TYPE, COPY of a query, and the catalog's answers.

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
	testing.expectf(t, ok && value.kind == .Decimal && db.value_format(value, context.temp_allocator) == "1.50", "numeric: %v", value)
	// numeric -12345.678: digits 1, 2345, 6780, weight 1, scale 3.
	value, ok = decode(t, []u8{0, 3, 0, 1, 0x40, 0, 0, 3, 0, 1, 0x09, 0x29, 0x1a, 0x7c}, true, 1700)
	testing.expectf(t, ok && value.kind == .Decimal && db.value_format(value, context.temp_allocator) == "-12345.678", "negative numeric: %v", value)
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

// unnest() and generate_subscripts() in the select list give a row per
// element, advancing together; SQLAlchemy reads index columns this way.
@(test)
test_set_returning_functions_in_the_select_list :: proc(t: ^testing.T) {
	store := drivers_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE keyed (id INT PRIMARY KEY, k INT[])")
	run_done(t, store, "INSERT INTO keyed VALUES (1, '{10,20}'), (2, '{30}'), (3, '{}')")
	rows := run_temp(t, store, "SELECT * FROM (SELECT id, unnest(k) AS v, generate_subscripts(k, 1) AS n FROM keyed) s ORDER BY id, n")
	if testing.expect_value(t, len(rows.rows), 3) {
		testing.expect(t, rows.rows[0][0].i == 1 && rows.rows[0][1].i == 10 && rows.rows[0][2].i == 1)
		testing.expect(t, rows.rows[1][0].i == 1 && rows.rows[1][1].i == 20 && rows.rows[1][2].i == 2)
		testing.expect(t, rows.rows[2][0].i == 2 && rows.rows[2][1].i == 30 && rows.rows[2][2].i == 1)
		testing.expect_value(t, rows.columns[1], "v")
	}
	// Arrays of different lengths: the shorter gives NULL past its end.
	rows = run_temp(t, store, "SELECT unnest(ARRAY[1, 2]) AS a, unnest(ARRAY[7]) AS b")
	if testing.expect_value(t, len(rows.rows), 2) {
		testing.expect(t, rows.rows[1][0].i == 2 && rows.rows[1][1].kind == .Null)
	}
	// What would read the expanded rows at the same level is refused.
	testing.expect(t, run_error(t, store, "SELECT unnest(k) FROM keyed ORDER BY id").kind != .None)
}

// bool_and, bool_or and every, grouped and over the whole table.
@(test)
test_the_boolean_aggregates :: proc(t: ^testing.T) {
	store := drivers_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE votes (g INT, v BOOLEAN)")
	run_done(t, store, "INSERT INTO votes VALUES (1, true), (1, false), (2, true), (2, NULL), (3, NULL)")
	rows := run_temp(t, store, "SELECT g, bool_and(v), bool_or(v), every(v) FROM votes GROUP BY g ORDER BY g")
	if testing.expect_value(t, len(rows.rows), 3) {
		testing.expect(t, !rows.rows[0][1].b && rows.rows[0][2].b && !rows.rows[0][3].b, "group 1")
		testing.expect(t, rows.rows[1][1].b && rows.rows[1][2].b, "group 2 skips the NULL")
		testing.expect(t, rows.rows[2][1].kind == .Null, "a group of NULLs answers NULL")
	}
	testing.expect(t, !scalar(t, store, "SELECT bool_and(v) FROM votes").b)
	testing.expect(t, scalar(t, store, "SELECT bool_or(v) FROM votes").b)
}

// A cast to an enum's name reads the label, and DROP TYPE takes the enum
// away once no column uses it. SQLAlchemy writes both.
@(test)
test_a_cast_to_an_enum_and_drop_type :: proc(t: ^testing.T) {
	store := drivers_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TYPE mood AS ENUM ('sad', 'ok')")
	testing.expect_value(t, scalar(t, store, "SELECT 'ok'::mood").s, "ok")
	testing.expect_value(t, scalar(t, store, "SELECT CAST('sad' AS mood)").s, "sad")
	testing.expect(t, run_error(t, store, "SELECT 'angry'::mood").kind != .None, "a label the enum has not")
	testing.expect(t, run_error(t, store, "SELECT 'ok'::no_such_type").kind != .None, "a type nobody made")
	run_done(t, store, "CREATE TABLE person (m mood)")
	testing.expect(t, run_error(t, store, "DROP TYPE mood").kind != .None, "a column uses it")
	run_done(t, store, "DROP TABLE person")
	run_done(t, store, "DROP TYPE mood")
	testing.expect(t, run_error(t, store, "SELECT 'ok'::mood").kind != .None, "dropped")
	testing.expect(t, run_error(t, store, "DROP TYPE mood").kind != .None)
	run_done(t, store, "DROP TYPE IF EXISTS mood")
	run_done(t, store, "CREATE TYPE mood AS ENUM ('again')")
	testing.expect_value(t, scalar(t, store, "SELECT 'again'::mood").s, "again")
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

// What SQLAlchemy's reflection asks the catalog, beyond pg_catalog_test.
@(test)
test_the_catalog_answers_sqlalchemy :: proc(t: ^testing.T) {
	store := drivers_store(t)
	if store == nil do return
	defer db.store_close(store)
	testing.expect_value(t, scalar(t, store, "SHOW TRANSACTION ISOLATION LEVEL").s, "serializable")
	testing.expect_value(t, scalar(t, store, "SELECT to_regtype('integer')").i, i64(23))
	testing.expect_value(t, scalar(t, store, "SELECT to_regtype('hstore')").kind, db.Value_Kind.Null)
	testing.expect_value(t, scalar(t, store, "SELECT to_regclass('nothing')").kind, db.Value_Kind.Null)
	testing.expect_value(t, scalar(t, store, "SELECT CAST('pg_catalog.pg_constraint' AS REGCLASS)").i, i64(2606))
	run_done(t, store, "CREATE TABLE users (id INT, name VARCHAR(50), PRIMARY KEY (id), UNIQUE (name))")
	testing.expect_value(t, scalar(t, store, "SELECT CAST(CAST(oid AS REGCLASS) AS TEXT) FROM pg_catalog.pg_class WHERE relname = 'users'").s, "users")
	// A column named with its schema, its table and itself.
	testing.expect_value(t, scalar(t, store, "SELECT pg_catalog.pg_class.relkind FROM pg_catalog.pg_class WHERE pg_catalog.pg_class.relname = 'users'").s, "r")
	// A table's own UNIQUE (name) is a constraint, named as PostgreSQL names it.
	rows := run_temp(t, store, "SELECT conname, contype FROM pg_catalog.pg_constraint WHERE conrelid = 'users'::regclass ORDER BY conname")
	if testing.expect_value(t, len(rows.rows), 2) {
		testing.expect_value(t, rows.rows[0][0].s, "users_name_key")
		testing.expect_value(t, rows.rows[0][1].s, "u")
	}
	testing.expect_value(t, scalar(t, store, "SELECT relname FROM pg_catalog.pg_class WHERE relkind = 'i' AND relname LIKE '%name%'").s, "users_name_key")
	testing.expect_value(t, len(run_temp(t, store, "SELECT opcname FROM pg_catalog.pg_opclass WHERE NOT opcdefault").rows), 0)
}
