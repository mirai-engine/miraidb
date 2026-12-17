package tests

import "core:strings"
import "core:testing"

import db "../engine"

// Exact decimals (D10, DE-109): PostgreSQL's numeric, its scale and rounding,
// its division, and the type registry the kind was added through.

@(private = "file")
text_of_value :: proc(v: db.Value) -> string {
	return db.value_format(v, context.temp_allocator)
}

@(private = "file")
expect_text :: proc(t: ^testing.T, store: ^db.Store, sql: string, want: string, loc := #caller_location) {
	got := scalar(t, store, sql)
	testing.expectf(t, text_of_value(got) == want, "%s: got %v %s, want %s", sql, got.kind, text_of_value(got), want, loc = loc)
}

@(private = "file")
expect_row :: proc(t: ^testing.T, store: ^db.Store, sql: string, want: []string, loc := #caller_location) {
	result := run_temp(t, store, sql, loc)
	if !testing.expectf(t, len(result.rows) == 1 && len(result.rows[0]) == len(want), "%s: %d rows", sql, len(result.rows), loc = loc) do return
	for value, i in result.rows[0] {
		testing.expectf(t, text_of_value(value) == want[i], "%s, column %d: got %s, want %s", sql, i, text_of_value(value), want[i], loc = loc)
	}
}

// A literal with a point is numeric on a PostgreSQL connection, as in
// PostgreSQL: its arithmetic is exact and a quotient has select_div_scale's
// digits. Elsewhere it stays a real.
@(test)
test_decimal_literals_and_arithmetic :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	testing.expect_value(t, scalar(t, store, "SELECT 1.5").kind, db.Value_Kind.Float)
	store.default_session.postgres = true
	testing.expect_value(t, scalar(t, store, "SELECT 1.5").kind, db.Value_Kind.Decimal)
	expect_row(t, store, "SELECT 7 / 2, 7 % 2, 7.0 / 2", {"3", "1", "3.5000000000000000"})
	expect_row(t, store, "SELECT 0.1 + 0.2, 10.0 / 3, 1 / 3.0, -2.5 * 2, 1.5 - 2", {"0.3", "3.3333333333333333", "0.33333333333333333333", "-5.0", "-0.5"})
	expect_row(t, store, "SELECT 123456789.123 / 1000, 2::numeric / 3, 1.25 % 0.4, 1e2, 1.5e-3", {"123456.789123000000", "0.66666666666666666667", "0.05", "100", "0.0015"})
	expect_row(t, store, "SELECT 0.1 + 0.2 = 0.3, 1.0 = 1, 1.10 = 1.1, 2 < 2.5, -1.25 < -1.2", {"true", "true", "true", "true", "true"})
	expect_row(t, store, "SELECT round(2.345, 2), round(-2.5), round(149.5, -2), floor(-1.5), ceil(1.2), abs(-1.50)", {"2.35", "-3", "100", "-2", "2", "1.50"})
	expect_row(t, store, "SELECT 2.5::int, (-2.5)::int, 1.5::float8, '12.30'::numeric, '3.14'::numeric(4,1)", {"3", "-3", "1.5", "12.30", "3.1"})
	expect_row(t, store, "SELECT 100000000000000000000.5 * 2", {"200000000000000000001.0"})
	// Equal first digits make the quotient's weight one less (20 decimals); a
	// tie at the last digit rounds away from zero; a product has both scales.
	expect_row(t, store, "SELECT 7.0 / 7, 123456789012345678901 / 2::numeric, 1.5 * 1.5, round(1.5, 3)", {"1.00000000000000000000", "61728394506172839451", "2.25", "1.500"})
	// Past what a double tells apart, decimals still compare exactly.
	expect_row(t, store, "SELECT 1.00000000000000000001 > 1, 1.00000000000000000001 = 1.00000000000000000002", {"true", "false"})
	testing.expect_value(t, run_error(t, store, "SELECT 1.5 / 0").kind, db.Error_Kind.Invalid_Argument)
	testing.expect(t, strings.contains(run_error(t, store, "SELECT 9999999999999999999999999999999999.9999 * 10000").message, "overflows numeric"))
}

// NUMERIC(p, s) rounds to its scale, half away from zero, and refuses a
// whole part wider than p - s; a decimal keeps its scale through a column, an
// index, a sum and an average, and 1.5 and 1.50 are one value to `=`, GROUP
// BY and a UNIQUE index.
@(test)
test_decimal_columns :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	store.default_session.postgres = true
	run_done(t, store, "CREATE TABLE dn (k INT, a NUMERIC(10,2), b NUMERIC)")
	run_done(t, store, "INSERT INTO dn VALUES (1, 1.005, 0.1), (2, -1.005, 0.20), (3, 2, 1e-3)")
	expect_row(t, store, "SELECT a FROM dn WHERE k = 1", {"1.01"})
	expect_row(t, store, "SELECT a FROM dn WHERE k = 2", {"-1.01"})
	expect_row(t, store, "SELECT a, b FROM dn WHERE k = 3", {"2.00", "0.001"})
	expect_row(t, store, "SELECT sum(a), avg(a), sum(b), max(b), min(a) FROM dn", {"2.00", "0.66666666666666666667", "0.301", "0.20", "-1.01"})
	expect_row(t, store, "SELECT avg(k), sum(k) FROM dn", {"2.0000000000000000", "6"})
	testing.expect(t, strings.contains(run_error(t, store, "INSERT INTO dn VALUES (4, 123456789.5, 0)").message, "numeric field overflow"))
	testing.expect_value(t, run_error(t, store, "INSERT INTO dn VALUES (4, 'abc', 0)").kind, db.Error_Kind.Invalid_Type)
	run_done(t, store, "CREATE TABLE du (a NUMERIC)")
	run_done(t, store, "CREATE UNIQUE INDEX du_a ON du (a)")
	run_done(t, store, "INSERT INTO du VALUES (1.5), (-1.2), (-1.25), (0), (1.25), (12)")
	testing.expect_value(t, run_error(t, store, "INSERT INTO du VALUES (1.50)").kind, db.Error_Kind.Duplicate_Unique)
	ordered := run_temp(t, store, "SELECT a FROM du WHERE a > -10 ORDER BY a")
	want := []string{"-1.25", "-1.2", "0", "1.25", "1.5", "12"}
	if testing.expect_value(t, len(ordered.rows), len(want)) {
		for row, i in ordered.rows do testing.expectf(t, text_of_value(row[0]) == want[i], "row %d: %s, want %s", i, text_of_value(row[0]), want[i])
	}
	expect_row(t, store, "SELECT count(*) FROM du WHERE a = 1.50", {"1"})
	expect_row(t, store, "SELECT count(*) FROM (VALUES (1.5), (2.5)) x(a) JOIN (VALUES (1.50), (2.50)) y(b) ON a = b", {"2"})
	expect_row(t, store, "SELECT count(*) FROM (VALUES (1.5), (2.5), (3)) x(a) WHERE a IN (1.50, 2.500)", {"2"})
	expect_row(t, store, "SELECT count(*) FROM (SELECT DISTINCT x FROM (VALUES (1.0), (1.00), (1)) v(x)) d", {"1"})
}

// VARCHAR(n) refuses a longer text, as PostgreSQL does, and the limit and a
// decimal's scale survive a reopen of the database.
@(test)
test_decimal_and_varchar_survive_reopen :: proc(t: ^testing.T) {
	store := fresh_db(t, "decimal_reopen")
	if store == nil do return
	store.default_session.postgres = true
	run_done(t, store, "CREATE TABLE dr (v VARCHAR(3), n NUMERIC(6,3))")
	run_done(t, store, "INSERT INTO dr VALUES ('abc', 1.5)")
	testing.expect(t, strings.contains(run_error(t, store, "INSERT INTO dr VALUES ('abcd', 1)").message, "value too long"))
	testing.expect(t, strings.contains(run_error(t, store, "UPDATE dr SET v = 'héllo'").message, "value too long"))
	db.store_close(store)
	reopened, err := db.store_open("_test_decimal_reopen", {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(err), "reopen: %s", err.message) do return
	defer cleanup_db(reopened, "decimal_reopen")
	reopened.default_session.postgres = true
	expect_row(t, reopened, "SELECT v, n FROM dr", {"abc", "1.500"})
	run_done(t, reopened, "INSERT INTO dr VALUES ('héé', 2.0005)")
	expect_text(t, reopened, "SELECT n FROM dr WHERE v = 'héé'", "2.001")
	testing.expect(t, strings.contains(run_error(t, reopened, "INSERT INTO dr VALUES ('abcd', 1)").message, "value too long"))
	testing.expect(t, strings.contains(run_error(t, reopened, "INSERT INTO dr VALUES ('a', 1000)").message, "numeric field overflow"))
}

// Every kind of value has its row in the type registry, and the questions the
// engine asks of a kind are answered from it.
@(test)
test_type_registry_names_every_kind :: proc(t: ^testing.T) {
	for kind in db.Value_Kind {
		info := db.type_info(kind)
		testing.expectf(t, len(info.name) > 0, "kind %v has no name", kind)
		testing.expect_value(t, db.value_kind_name(kind), info.name)
	}
	testing.expect(t, db.value_is_numeric(db.value_decimal(15, 1)))
	testing.expect(t, !db.value_is_numeric(db.value_string("1.5")))
	testing.expect_value(t, db.pg_type_oid(db.value_decimal(15, 1)), u32(1700))
	testing.expect_value(t, size_of(db.Value), 24)
	// An index key orders decimals as numbers, byte by byte: a longer negative
	// magnitude first, and 1.5 and 1.50 are one key.
	ascending := []db.Value{db.value_decimal(-1000, 0), db.value_decimal(-125, 2), db.value_decimal(-12, 1), db.value_decimal(-5, 3), db.value_decimal(0, 2), db.value_decimal(5, 3), db.value_decimal(12, 1), db.value_decimal(125, 2), db.value_decimal(1000, 0)}
	key :: proc(v: db.Value) -> string {
		w: db.Byte_Writer
		db.bw_init(&w)
		defer db.bw_destroy(&w)
		db.value_encode_key(&w, v)
		return strings.clone(string(db.bw_bytes(&w)), context.temp_allocator)
	}
	for i in 1 ..< len(ascending) {
		testing.expectf(t, key(ascending[i - 1]) < key(ascending[i]), "key of %s not below %s", text_of_value(ascending[i - 1]), text_of_value(ascending[i]))
	}
	testing.expect_value(t, key(db.value_decimal(15, 1)), key(db.value_decimal(150, 2)))
	// 1.5 and 1.50 are equal, so they hash alike.
	testing.expect_value(t, db.value_hash(db.value_decimal(15, 1)), db.value_hash(db.value_decimal(150, 2)))
}

// TIMESTAMP WITH TIME ZONE (D10): an offset in the input is applied, the value
// is the instant in UTC, and PostgreSQL's wire shows it with its zone; a
// TIMESTAMP without one reads the offset and ignores it, as PostgreSQL does.
@(test)
test_timestamptz_normalises_to_utc :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	store.default_session.postgres = true
	run_done(t, store, "CREATE TABLE tz (a TIMESTAMPTZ, b TIMESTAMP WITH TIME ZONE, c TIMESTAMP, d TIMESTAMP WITHOUT TIME ZONE)")
	run_done(t, store, "INSERT INTO tz VALUES ('2024-01-01 10:00:00+02', '2024-01-01 10:00:00-03:30', '2024-01-01 10:00:00+02', '2024-01-01 10:00:00')")
	row := run_temp(t, store, "SELECT a, b, c, d FROM tz")
	if !testing.expect_value(t, len(row.rows), 1) do return
	texts := []string{"2024-01-01 08:00:00+00", "2024-01-01 13:30:00+00", "2024-01-01 10:00:00", "2024-01-01 10:00:00"}
	oids := []u32{1184, 1184, 1114, 1114}
	for value, i in row.rows[0] {
		testing.expect_value(t, value.kind, db.Value_Kind.Timestamp)
		testing.expect_value(t, db.pg_text_value(value, context.temp_allocator), texts[i])
		testing.expect_value(t, db.pg_type_oid(value), oids[i])
	}
	expect_row(t, store, "SELECT pg_typeof(a), pg_typeof(c), pg_typeof(now()), a = '2024-01-01 08:00:00Z' FROM tz", {"timestamp with time zone", "timestamp without time zone", "timestamp with time zone", "true"})
	expect_row(t, store, "SELECT format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'tz'::regclass AND attname = 'b'", {"timestamp with time zone"})
	// A column with no CREATE text of its own takes the zone from its type.
	testing.expect_value(t, db.pg_kind_oid(db.Column_Type{kind = .Timestamp, width = db.TIMESTAMP_ZONED}), u32(1184))
	testing.expect_value(t, db.pg_kind_oid(db.Column_Type{kind = .Timestamp}), u32(1114))
	testing.expect_value(t, db.pg_kind_oid(db.Column_Type{kind = .Decimal, width = 10, scale = 2}), u32(1700))
	zoned := scalar(t, store, "SELECT '2024-01-01 10:00:00+02'::timestamptz")
	testing.expect_value(t, db.pg_text_value(zoned, context.temp_allocator), "2024-01-01 08:00:00+00")
	plain := scalar(t, store, "SELECT '2024-01-01 10:00:00+02'::timestamp")
	testing.expect_value(t, db.pg_text_value(plain, context.temp_allocator), "2024-01-01 10:00:00")
}
