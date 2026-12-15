package tests

import "core:testing"

import db "../engine"

@(private = "file")
pg_store :: proc(t: ^testing.T) -> ^db.Store {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return nil
	return store
}

// PostgreSQL's string, regular expression and comparison functions answer
// as PostgreSQL's do, with the syntax that spells some of them with
// keywords.
@(test)
test_postgresql_string_functions_and_operators :: proc(t: ^testing.T) {
	store := pg_store(t)
	if store == nil do return
	defer db.store_close(store)
	text :: proc(t: ^testing.T, store: ^db.Store, sql: string, want: string, loc := #caller_location) {
		got := scalar(t, store, sql)
		testing.expectf(t, got.kind == .String && got.s == want, "%s: got %v, want %q", sql, got, want, loc = loc)
	}
	truth :: proc(t: ^testing.T, store: ^db.Store, sql: string, want: bool, loc := #caller_location) {
		got := scalar(t, store, sql)
		testing.expectf(t, got.kind == .Bool && got.b == want, "%s: got %v, want %v", sql, got, want, loc = loc)
	}
	testing.expect_value(t, scalar(t, store, "SELECT greatest(1, NULL, 3)").i, i64(3))
	testing.expect_value(t, scalar(t, store, "SELECT least(4, NULL, 2)").i, i64(2))
	testing.expect_value(t, scalar(t, store, "SELECT least(NULL, NULL)").kind, db.Value_Kind.Null)
	text(t, store, "SELECT md5('a')", "0cc175b9c0f1b6a831c399e269772661")
	text(t, store, "SELECT split_part('a,b,c', ',', 2)", "b")
	text(t, store, "SELECT split_part('a,b,c', ',', -1)", "c")
	text(t, store, "SELECT split_part('a,b,c', ',', 9)", "")
	text(t, store, "SELECT left('héllo', 2)", "hé")
	text(t, store, "SELECT left('hello', -2)", "hel")
	text(t, store, "SELECT right('hello', 2)", "lo")
	text(t, store, "SELECT right('hello', -2)", "llo")
	text(t, store, "SELECT repeat('ab', 3)", "ababab")
	testing.expect_value(t, scalar(t, store, "SELECT strpos('héllo', 'l')").i, i64(3))
	text(t, store, "SELECT lpad('7', 3, '0')", "007")
	text(t, store, "SELECT rpad('ab', 5, 'xy')", "abxyx")
	text(t, store, "SELECT lpad('hello', 2)", "he")
	text(t, store, "SELECT initcap('hello wORLD')", "Hello World")
	text(t, store, "SELECT reverse('abc')", "cba")
	text(t, store, "SELECT translate('12345', '143', 'ax')", "a2x5")
	text(t, store, "SELECT chr(65)", "A")
	testing.expect_value(t, scalar(t, store, "SELECT ascii('A')").i, i64(65))
	truth(t, store, "SELECT starts_with('alphabet', 'alph')", true)
	// Regular expressions.
	text(t, store, "SELECT regexp_replace('a1b22', '[0-9]+', '#', 'g')", "a#b#")
	text(t, store, "SELECT regexp_replace('a1b22', '[0-9]+', '#')", "a#b22")
	text(t, store, "SELECT regexp_replace('John Smith', '(\\w+) (\\w+)', '\\2, \\1')", "Smith, John")
	text(t, store, "SELECT regexp_replace('ABC', 'b', 'x', 'gi')", "AxC")
	truth(t, store, "SELECT 'abc' ~ 'b'", true)
	truth(t, store, "SELECT 'abc' ~ 'B'", false)
	truth(t, store, "SELECT 'abc' ~* 'B'", true)
	truth(t, store, "SELECT 'abc' !~ 'z'", true)
	truth(t, store, "SELECT 'abc' !~* 'A'", false)
	truth(t, store, "SELECT regexp_like('abc', '^a.c$')", true)
	truth(t, store, "SELECT 'abc' SIMILAR TO 'a%'", true)
	truth(t, store, "SELECT 'abc' SIMILAR TO 'b%'", false)
	truth(t, store, "SELECT 'abc' NOT SIMILAR TO '(a|z)bc'", false)
	truth(t, store, "SELECT 'a.c' SIMILAR TO 'a.c'", true)
	truth(t, store, "SELECT 'abc' SIMILAR TO 'a.c'", false)
	testing.expect(t, run_error(t, store, "SELECT 'a' ~ '('").kind != .None)
	// The keyword forms.
	testing.expect_value(t, scalar(t, store, "SELECT position('b' IN 'abc')").i, i64(2))
	text(t, store, "SELECT substring('abcdef' FROM 2 FOR 3)", "bcd")
	text(t, store, "SELECT substring('abcdef' FROM 3)", "cdef")
	text(t, store, "SELECT substring('abcdef' FOR 2)", "ab")
	text(t, store, "SELECT trim(BOTH 'x' FROM 'xaxx')", "a")
	text(t, store, "SELECT trim(LEADING FROM '  a ')", "a ")
	text(t, store, "SELECT trim(TRAILING 'x' FROM 'xax')", "xa")
	text(t, store, "SELECT trim('  a  ')", "a")
	truth(t, store, "SELECT 2 BETWEEN SYMMETRIC 3 AND 1", true)
	truth(t, store, "SELECT 2 NOT BETWEEN SYMMETRIC 3 AND 1", false)
	testing.expect_value(t, scalar(t, store, "SELECT 2 BETWEEN SYMMETRIC NULL AND 1").kind, db.Value_Kind.Null)
	uuid := scalar(t, store, "SELECT gen_random_uuid()")
	testing.expect_value(t, uuid.kind, db.Value_Kind.Uuid)
	testing.expect_value(t, uuid.uuid[6] >> 4, u8(4))
	// The rows of a query: OFFSET n ROWS, FETCH FIRST, LIMIT ALL, FOR UPDATE,
	// and a derived table's column names.
	run_done(t, store, "CREATE TABLE f (x INT)")
	run_done(t, store, "INSERT INTO f VALUES (1), (2), (3), (4), (5)")
	window := run_temp(t, store, "SELECT x FROM f ORDER BY x OFFSET 1 ROWS FETCH FIRST 2 ROWS ONLY")
	if testing.expect_value(t, len(window.rows), 2) {
		testing.expect_value(t, window.rows[0][0].i, i64(2))
		testing.expect_value(t, window.rows[1][0].i, i64(3))
	}
	testing.expect_value(t, len(run_temp(t, store, "SELECT x FROM f FETCH NEXT ROW ONLY").rows), 1)
	testing.expect_value(t, len(run_temp(t, store, "SELECT x FROM f LIMIT ALL").rows), 5)
	testing.expect_value(t, len(run_temp(t, store, "SELECT x FROM f WHERE x > 3 FOR UPDATE").rows), 2)
	testing.expect_value(t, len(run_temp(t, store, "SELECT x FROM f FOR NO KEY UPDATE OF f SKIP LOCKED").rows), 5)
	testing.expect_value(t, scalar(t, store, "SELECT sum(y) FROM (VALUES (1), (2)) v(y)").i, i64(3))
	// bytea's hex text, read and printed.
	blob := scalar(t, store, "SELECT CAST('\\x00ff' AS BYTEA)")
	if testing.expect_value(t, blob.kind, db.Value_Kind.Bytes) && testing.expect_value(t, len(blob.bytes), 2) {
		testing.expect_value(t, blob.bytes[1], u8(255))
		testing.expect_value(t, db.pg_text_value(blob, context.temp_allocator), "\\x00ff")
	}
	testing.expect(t, run_error(t, store, "SELECT CAST('\\xzz' AS BYTEA)").kind != .None)
	// Advisory locks: a session takes a key as many times as it unlocks it.
	run_done(t, store, "SELECT pg_advisory_lock(7)")
	truth(t, store, "SELECT pg_try_advisory_lock(7)", true)
	truth(t, store, "SELECT pg_advisory_unlock(7)", true)
	truth(t, store, "SELECT pg_advisory_unlock(7)", true)
	truth(t, store, "SELECT pg_advisory_unlock(7)", false)
	other_session: db.Session
	db.session_init(&other_session, store)
	defer db.session_destroy(&other_session)
	other := &other_session
	run_done(t, store, "SELECT pg_advisory_lock(1, 2)")
	held_elsewhere, held_err := db.sql_execute_in(other, "SELECT pg_try_advisory_lock(1, 2)")
	if testing.expectf(t, held_err.kind == .None, "other session: %s", held_err.message) {
		testing.expect_value(t, held_elsewhere.rows[0][0].b, false)
	}
	db.sql_result_destroy(&held_elsewhere)
	db.error_free(&held_err)
	run_done(t, store, "SELECT pg_advisory_unlock_all()")
	testing.expect_value(t, scalar(t, store, "SELECT q.b FROM (SELECT 1 AS a, 7 AS z) AS q(a, b)").i, i64(7))
}

// Dates and intervals: typed literals, extract, date_trunc and to_char, and
// the text PostgreSQL prints for a timestamp and an interval.
@(test)
test_postgresql_dates_and_intervals :: proc(t: ^testing.T) {
	store := pg_store(t)
	if store == nil do return
	defer db.store_close(store)
	stamp := scalar(t, store, "SELECT TIMESTAMP '2020-01-02 03:04:05.25'")
	testing.expect_value(t, stamp.kind, db.Value_Kind.Timestamp)
	testing.expect_value(t, db.pg_timestamp_text(stamp.i, context.temp_allocator), "2020-01-02 03:04:05.25")
	truncated := scalar(t, store, "SELECT date_trunc('day', TIMESTAMP '2020-01-02 03:04:05')")
	testing.expect_value(t, db.pg_timestamp_text(truncated.i, context.temp_allocator), "2020-01-02 00:00:00")
	month := scalar(t, store, "SELECT date_trunc('month', '2020-03-17 10:00:00')")
	testing.expect_value(t, db.pg_timestamp_text(month.i, context.temp_allocator), "2020-03-01 00:00:00")
	testing.expect_value(t, scalar(t, store, "SELECT extract(year FROM TIMESTAMP '2020-01-02 03:04:05')").i, i64(2020))
	testing.expect_value(t, scalar(t, store, "SELECT extract(dow FROM TIMESTAMP '2020-01-02 00:00:00')").i, i64(4))
	testing.expect_value(t, scalar(t, store, "SELECT date_part('hour', TIMESTAMP '2020-01-02 03:04:05')").i, i64(3))
	testing.expect_value(t, scalar(t, store, "SELECT to_char(TIMESTAMP '2020-01-02 15:04:05', 'YYYY-MM-DD HH24:MI:SS')").s, "2020-01-02 15:04:05")
	testing.expect_value(t, scalar(t, store, "SELECT to_char(TIMESTAMP '2020-01-02 15:04:05', 'Dy, DD Mon YYYY HH12 PM')").s, "Thu, 02 Jan 2020 03 PM")
	span := scalar(t, store, "SELECT INTERVAL '1 day' + INTERVAL '2 hours'")
	testing.expect_value(t, span.kind, db.Value_Kind.Duration)
	testing.expect_value(t, db.pg_interval_text(span.i, context.temp_allocator), "1 day 02:00:00")
	testing.expect_value(t, db.pg_interval_text(scalar(t, store, "SELECT INTERVAL '90 minutes'").i, context.temp_allocator), "01:30:00")
	testing.expect_value(t, db.pg_interval_text(scalar(t, store, "SELECT INTERVAL '3 days'").i, context.temp_allocator), "3 days")
	testing.expect_value(t, scalar(t, store, "SELECT extract(hour FROM INTERVAL '1 day 05:00:00')").i, i64(5))
	// A zone at the end of the text is applied.
	zoned := scalar(t, store, "SELECT CAST('2020-01-02 03:00:00+02' AS TIMESTAMP)")
	testing.expect_value(t, db.pg_timestamp_text(zoned.i, context.temp_allocator), "2020-01-02 01:00:00")
	testing.expect(t, run_error(t, store, "SELECT CAST('2020-13-02' AS TIMESTAMP)").kind != .None)
	// The wire prints them that way.
	testing.expect_value(t, db.pg_text_value(stamp, context.temp_allocator), "2020-01-02 03:04:05.25")
	testing.expect_value(t, db.pg_text_value(span, context.temp_allocator), "1 day 02:00:00")
}

// Sequences: CREATE SEQUENCE with its options, nextval, currval, setval,
// lastval; SERIAL and IDENTITY on a column that is not the whole primary key
// count from a sequence of their own, which RESTART IDENTITY starts over and
// DROP TABLE drops; the catalog lists them.
@(test)
test_postgresql_sequences_and_serial_columns :: proc(t: ^testing.T) {
	store := fresh_db(t, "pg_sequences")
	if store == nil do return
	run_done(t, store, "CREATE SEQUENCE s")
	testing.expect_value(t, scalar(t, store, "SELECT nextval('s')").i, i64(1))
	testing.expect_value(t, scalar(t, store, "SELECT nextval('s')").i, i64(2))
	testing.expect_value(t, scalar(t, store, "SELECT currval('s')").i, i64(2))
	testing.expect_value(t, scalar(t, store, "SELECT lastval()").i, i64(2))
	testing.expect_value(t, scalar(t, store, "SELECT setval('s', 10)").i, i64(10))
	testing.expect_value(t, scalar(t, store, "SELECT nextval('s')").i, i64(11))
	run_done(t, store, "SELECT setval('s', 5, false)")
	testing.expect_value(t, scalar(t, store, "SELECT nextval('s'::regclass)").i, i64(5))
	testing.expect(t, run_error(t, store, "CREATE SEQUENCE s").kind != .None)
	run_done(t, store, "CREATE SEQUENCE IF NOT EXISTS s")
	run_done(t, store, "CREATE SEQUENCE down INCREMENT BY -1 START WITH 2 MINVALUE 1 MAXVALUE 2")
	testing.expect_value(t, scalar(t, store, "SELECT nextval('down')").i, i64(2))
	testing.expect_value(t, scalar(t, store, "SELECT nextval('down')").i, i64(1))
	testing.expect(t, run_error(t, store, "SELECT nextval('down')").kind != .None)
	run_done(t, store, "CREATE SEQUENCE ring MAXVALUE 2 CYCLE")
	for want in ([]i64{1, 2, 1}) do testing.expect_value(t, scalar(t, store, "SELECT nextval('ring')").i, want)
	run_done(t, store, "ALTER SEQUENCE ring RESTART WITH 2")
	testing.expect_value(t, scalar(t, store, "SELECT nextval('ring')").i, i64(2))
	testing.expect(t, run_error(t, store, "SELECT nextval('nope')").kind != .None)
	testing.expect(t, run_error(t, store, "SELECT currval('ring2')").kind != .None)
	testing.expect_value(t, scalar(t, store, "SELECT relkind FROM pg_catalog.pg_class WHERE relname = 'ring'").s, "S")
	testing.expect_value(t, scalar(t, store, "SELECT increment_by FROM pg_catalog.pg_sequences WHERE sequencename = 'down'").i, i64(-1))
	run_done(t, store, "DROP SEQUENCE down, ring")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM pg_catalog.pg_sequences").i, i64(1))

	run_done(t, store, "CREATE TABLE ser (a SERIAL, b BIGSERIAL, c INTEGER GENERATED BY DEFAULT AS IDENTITY, v TEXT)")
	run_done(t, store, "INSERT INTO ser (v) VALUES ('x'), ('y')")
	rows := run_temp(t, store, "SELECT a, b, c FROM ser ORDER BY a")
	if testing.expect_value(t, len(rows.rows), 2) {
		for want, i in ([]i64{1, 2}) {
			for column in 0 ..< 3 do testing.expect_value(t, rows.rows[i][column].i, want)
		}
	}
	testing.expect_value(t, scalar(t, store, "SELECT pg_get_serial_sequence('ser', 'b')").s, "public.ser_b_seq")
	testing.expect_value(t, scalar(t, store, "SELECT column_default FROM information_schema.columns WHERE table_name = 'ser' AND column_name = 'a'").s, "nextval('ser_a_seq'::regclass)")
	run_done(t, store, "TRUNCATE ser RESTART IDENTITY")
	run_done(t, store, "INSERT INTO ser (v) VALUES ('z')")
	testing.expect_value(t, scalar(t, store, "SELECT a FROM ser").i, i64(1))
	// A key that is SERIAL keeps the table's counter, as before.
	run_done(t, store, "CREATE TABLE keyed (id SERIAL PRIMARY KEY, v TEXT)")
	run_done(t, store, "INSERT INTO keyed (v) VALUES ('a'), ('b')")
	testing.expect_value(t, scalar(t, store, "SELECT max(id) FROM keyed").i, i64(2))
	testing.expect_value(t, scalar(t, store, "SELECT pg_get_serial_sequence('keyed', 'id')").s, "public.keyed_id_seq")

	// A sequence is durable: a reopen goes on from where it was.
	db.store_close(store)
	reopened, reopen_err := db.store_open("_test_pg_sequences", {persistent = true, durable = false})
	if !testing.expectf(t, db.error_ok(reopen_err), "reopen: %s", reopen_err.message) do return
	testing.expect_value(t, scalar(t, reopened, "SELECT nextval('s')").i, i64(6))
	run_done(t, reopened, "INSERT INTO ser (v) VALUES ('w')")
	testing.expect_value(t, scalar(t, reopened, "SELECT max(a) FROM ser").i, i64(2))
	run_done(t, reopened, "DROP TABLE ser")
	testing.expect_value(t, scalar(t, reopened, "SELECT count(*) FROM pg_catalog.pg_sequences WHERE sequencename LIKE 'ser_%'").i, i64(0))
	cleanup_db(reopened, "pg_sequences")
}

// COMMENT ON keeps a comment on a relation or a column, which
// obj_description, col_description and pg_description read; IS NULL takes it
// away.
@(test)
test_postgresql_comments :: proc(t: ^testing.T) {
	store := pg_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE note (a INT, b TEXT)")
	run_done(t, store, "COMMENT ON TABLE note IS 'a table'")
	run_done(t, store, "COMMENT ON COLUMN note.b IS 'a column'")
	testing.expect_value(t, scalar(t, store, "SELECT obj_description('note'::regclass, 'pg_class')").s, "a table")
	testing.expect_value(t, scalar(t, store, "SELECT pg_catalog.col_description('note'::regclass, 2)").s, "a column")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM pg_catalog.pg_description WHERE objoid = 'note'::regclass").i, i64(2))
	run_done(t, store, "COMMENT ON TABLE note IS 'again'")
	testing.expect_value(t, scalar(t, store, "SELECT obj_description('note'::regclass)").s, "again")
	run_done(t, store, "COMMENT ON TABLE note IS NULL")
	testing.expect_value(t, scalar(t, store, "SELECT obj_description('note'::regclass, 'pg_class')").kind, db.Value_Kind.Null)
	testing.expect(t, run_error(t, store, "COMMENT ON TABLE missing IS 'x'").kind != .None)
}

// DROP TABLE ... CASCADE drops the views that read the table, and the views
// that read those.
@(test)
test_drop_table_cascade_drops_its_views :: proc(t: ^testing.T) {
	store := pg_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE base (a INT)")
	run_done(t, store, "CREATE TABLE other (a INT)")
	run_done(t, store, "CREATE VIEW v1 AS SELECT a FROM base")
	run_done(t, store, "CREATE VIEW v2 AS SELECT a FROM v1")
	run_done(t, store, "CREATE VIEW keep AS SELECT a FROM other")
	run_done(t, store, "DROP TABLE base CASCADE")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM information_schema.views").i, i64(1))
	testing.expect_value(t, scalar(t, store, "SELECT table_name FROM information_schema.views").s, "keep")
}

// DISTINCT ON keeps the first row of each group, in the ORDER BY's order;
// PREPARE keeps a statement that EXECUTE runs with its arguments as $1, $2.
@(test)
test_postgresql_distinct_on_and_prepared_statements :: proc(t: ^testing.T) {
	store := pg_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE q6 (a INT, b INT)")
	run_done(t, store, "INSERT INTO q6 VALUES (1, 2), (1, 1), (2, 5), (2, 3)")
	first := run_temp(t, store, "SELECT DISTINCT ON (a) a, b FROM q6 ORDER BY a, b")
	if testing.expect_value(t, len(first.rows), 2) {
		testing.expect_value(t, first.rows[0][1].i, i64(1))
		testing.expect_value(t, first.rows[1][1].i, i64(3))
	}
	last := run_temp(t, store, "SELECT DISTINCT ON (q6.a) a, b FROM q6 ORDER BY a, b DESC")
	if testing.expect_value(t, len(last.rows), 2) do testing.expect_value(t, last.rows[0][1].i, i64(2))
	testing.expect(t, run_error(t, store, "SELECT DISTINCT ON (b) a FROM q6").kind != .None)
	run_done(t, store, "PREPARE add_one (INT) AS SELECT $1 + 1")
	testing.expect_value(t, scalar(t, store, "EXECUTE add_one (2)").i, i64(3))
	testing.expect_value(t, scalar(t, store, "EXECUTE add_one (41)").i, i64(42))
	testing.expect(t, run_error(t, store, "PREPARE add_one AS SELECT 1").kind != .None)
	run_done(t, store, "PREPARE put AS INSERT INTO q6 VALUES ($1, $2)")
	run_done(t, store, "EXECUTE put (9, 9)")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM q6 WHERE a = 9").i, i64(1))
	run_done(t, store, "DEALLOCATE add_one")
	testing.expect(t, run_error(t, store, "EXECUTE add_one (1)").kind != .None)
	run_done(t, store, "DEALLOCATE ALL")
	testing.expect(t, run_error(t, store, "EXECUTE put (1, 1)").kind != .None)
}

// An enum is a text type whose values are its labels: another value is
// refused, and the catalog lists the type and its labels in order.
@(test)
test_postgresql_enums :: proc(t: ^testing.T) {
	store := pg_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')")
	run_done(t, store, "CREATE TABLE person (name TEXT, m mood)")
	run_done(t, store, "INSERT INTO person VALUES ('a', 'ok'), ('b', NULL)")
	testing.expect_value(t, scalar(t, store, "SELECT m FROM person WHERE name = 'a'").s, "ok")
	testing.expect(t, run_error(t, store, "INSERT INTO person VALUES ('c', 'angry')").kind != .None)
	testing.expect(t, run_error(t, store, "UPDATE person SET m = 'meh' WHERE name = 'a'").kind != .None)
	labels := run_temp(t, store, "SELECT e.enumlabel FROM pg_catalog.pg_enum e JOIN pg_catalog.pg_type t ON t.oid = e.enumtypid WHERE t.typname = 'mood' ORDER BY e.enumsortorder")
	if testing.expect_value(t, len(labels.rows), 3) {
		testing.expect_value(t, labels.rows[0][0].s, "sad")
		testing.expect_value(t, labels.rows[2][0].s, "happy")
	}
	testing.expect_value(t, scalar(t, store, "SELECT pg_catalog.format_type(atttypid, atttypmod) FROM pg_catalog.pg_attribute WHERE attrelid = 'person'::regclass AND attname = 'm'").s, "mood")
	testing.expect_value(t, scalar(t, store, "SELECT data_type FROM information_schema.columns WHERE table_name = 'person' AND column_name = 'm'").s, "USER-DEFINED")
	testing.expect(t, run_error(t, store, "CREATE TYPE twice AS ENUM ('a', 'a')").kind != .None)
}

// A PostgreSQL connection orders NULL last ascending and first descending,
// as PostgreSQL does, unless the clause says; any other keeps SQLite's.
@(test)
test_a_postgresql_connection_orders_null_as_postgresql :: proc(t: ^testing.T) {
	store := pg_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE nn (a INT)")
	run_done(t, store, "CREATE INDEX nn_a ON nn (a)")
	run_done(t, store, "INSERT INTO nn VALUES (2), (NULL), (1)")
	first_of :: proc(t: ^testing.T, store: ^db.Store, sql: string) -> db.Value_Kind {
		rows := run_temp(t, store, sql)
		if len(rows.rows) == 0 do return .Default
		return rows.rows[0][0].kind
	}
	testing.expect_value(t, first_of(t, store, "SELECT a FROM nn ORDER BY a"), db.Value_Kind.Null)
	store.default_session.postgres = true
	testing.expect_value(t, first_of(t, store, "SELECT a FROM nn ORDER BY a"), db.Value_Kind.Int)
	testing.expect_value(t, first_of(t, store, "SELECT a FROM nn ORDER BY a DESC"), db.Value_Kind.Null)
	testing.expect_value(t, first_of(t, store, "SELECT a FROM nn ORDER BY a NULLS FIRST"), db.Value_Kind.Null)
	last := run_temp(t, store, "SELECT a FROM nn ORDER BY a")
	if testing.expect_value(t, len(last.rows), 3) do testing.expect_value(t, last.rows[2][0].kind, db.Value_Kind.Null)
}
