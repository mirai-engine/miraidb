package tests

import "core:strings"
import "core:testing"

import db "../engine"

// The rest of PostgreSQL's dialect (DE-109): schemas, domains, functions in SQL
// and PL/pgSQL, DO, partitioned tables, ALTER COLUMN and ADD CONSTRAINT, the
// jsonb operators and builders, WITHIN GROUP and unnest WITH ORDINALITY.

@(private = "file")
pg_rows :: proc(t: ^testing.T, store: ^db.Store, sql: string, want: []string, loc := #caller_location) {
	result := run_temp(t, store, sql, loc)
	got := make([dynamic]string, 0, 4, context.temp_allocator)
	for row in result.rows {
		for value in row do append(&got, db.value_format(value, context.temp_allocator))
	}
	testing.expectf(t, strings.join(got[:], "|", context.temp_allocator) == strings.join(want, "|", context.temp_allocator), "%s: got %v, want %v", sql, got[:], want, loc = loc)
}

@(private = "file")
pg_session_store :: proc(t: ^testing.T) -> ^db.Store {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return nil
	store.default_session.postgres = true
	return store
}

@(test)
test_pg_schemas_domains_and_functions :: proc(t: ^testing.T) {
	store := pg_session_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE SCHEMA app")
	run_done(t, store, "CREATE SCHEMA IF NOT EXISTS app")
	testing.expect_value(t, run_error(t, store, "CREATE SCHEMA app").kind, db.Error_Kind.Table_Exists)
	run_done(t, store, "CREATE TABLE app.t (a INT)")
	run_done(t, store, "INSERT INTO app.t VALUES (1)")
	pg_rows(t, store, "SELECT a FROM app.t", {"1"})
	pg_rows(t, store, "SELECT a FROM t", {"1"})
	// A qualifier that is no schema is still an unknown database.
	testing.expect(t, run_error(t, store, "SELECT a FROM nowhere.t").kind != .None)

	run_done(t, store, "CREATE DOMAIN posint AS INTEGER CHECK (VALUE > 0) NOT NULL")
	run_done(t, store, "CREATE TABLE d (a posint, value_note TEXT)")
	run_done(t, store, "INSERT INTO d VALUES (3, 'value')")
	testing.expect_value(t, run_error(t, store, "INSERT INTO d VALUES (-1, 'x')").kind, db.Error_Kind.Check_Violation)
	testing.expect_value(t, run_error(t, store, "INSERT INTO d VALUES (NULL, 'x')").kind, db.Error_Kind.Not_Null_Violation)

	run_done(t, store, "CREATE FUNCTION add1(x INT) RETURNS INT AS $$ SELECT x + 1; $$ LANGUAGE sql")
	run_done(t, store, "CREATE FUNCTION add2(INT, INT) RETURNS INT LANGUAGE sql IMMUTABLE AS 'SELECT $1 + $2'")
	pg_rows(t, store, "SELECT add1(2), add2(3, 4), add1(a) FROM d", {"3", "7", "4"})
	testing.expect_value(t, run_error(t, store, "CREATE FUNCTION add1(x INT) RETURNS INT AS $$ SELECT x $$ LANGUAGE sql").kind, db.Error_Kind.Table_Exists)
	run_done(t, store, "CREATE OR REPLACE FUNCTION add1(x INT) RETURNS INT AS $$ SELECT x + 10 $$ LANGUAGE sql")
	pg_rows(t, store, "SELECT add1(2)", {"12"})

	run_done(t, store, "CREATE TABLE src (a INT)")
	run_done(t, store, "CREATE TABLE log (a INT)")
	run_done(t, store, "CREATE FUNCTION logit() RETURNS TRIGGER AS $$ BEGIN INSERT INTO log VALUES (NEW.a * 2); PERFORM 1; RETURN NEW; END; $$ LANGUAGE plpgsql")
	run_done(t, store, "CREATE TRIGGER src_log AFTER INSERT ON src FOR EACH ROW EXECUTE FUNCTION logit()")
	run_done(t, store, "INSERT INTO src VALUES (5), (6)")
	pg_rows(t, store, "SELECT a FROM log ORDER BY a", {"10", "12"})
	testing.expect_value(t, run_error(t, store, "CREATE FUNCTION bad() RETURNS TRIGGER AS $$ BEGIN IF true THEN RETURN NEW; END IF; END $$ LANGUAGE plpgsql").kind, db.Error_Kind.Sql_Unsupported)
	run_done(t, store, "DO $$ BEGIN INSERT INTO log VALUES (1); PERFORM 1; END $$")
	pg_rows(t, store, "SELECT count(*) FROM log", {"3"})
}

@(test)
test_pg_alter_partition_and_ordered_sets :: proc(t: ^testing.T) {
	store := pg_session_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE p (a INT, b INT) PARTITION BY RANGE (a)")
	run_done(t, store, "INSERT INTO p VALUES (1, 2)")
	run_done(t, store, "ALTER TABLE p ALTER COLUMN b SET DEFAULT 7")
	run_done(t, store, "INSERT INTO p (a) VALUES (2)")
	pg_rows(t, store, "SELECT b FROM p WHERE a = 2", {"7"})
	run_done(t, store, "ALTER TABLE p ALTER COLUMN b DROP DEFAULT")
	run_done(t, store, "INSERT INTO p (a) VALUES (3)")
	pg_rows(t, store, "SELECT count(*) FROM p WHERE b IS NULL", {"1"})
	testing.expect_value(t, run_error(t, store, "ALTER TABLE p ALTER COLUMN b SET NOT NULL").kind, db.Error_Kind.Not_Null_Violation)
	run_done(t, store, "DELETE FROM p WHERE b IS NULL")
	run_done(t, store, "ALTER TABLE p ALTER COLUMN b SET NOT NULL")
	pg_rows(t, store, "SELECT \"notnull\" FROM pragma_table_info('p') WHERE name = 'b'", {"1"})
	testing.expect_value(t, run_error(t, store, "INSERT INTO p (a) VALUES (4)").kind, db.Error_Kind.Not_Null_Violation)
	run_done(t, store, "ALTER TABLE p ALTER COLUMN b DROP NOT NULL")
	run_done(t, store, "INSERT INTO p (a) VALUES (4)")
	run_done(t, store, "ALTER TABLE p ADD CONSTRAINT p_pk PRIMARY KEY (a)")
	testing.expect_value(t, run_error(t, store, "INSERT INTO p VALUES (1, 1)").kind, db.Error_Kind.Duplicate_Unique)
	pg_rows(t, store, "SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY x) FROM (VALUES (1), (2), (3), (4)) v(x)", {"2.5"})
	pg_rows(t, store, "SELECT * FROM unnest(ARRAY[10, 20]) WITH ORDINALITY", {"10", "1", "20", "2"})
	pg_rows(t, store, "SELECT u FROM unnest(ARRAY[3, 4]) u", {"3", "4"})
	// The alias of generate_series names its column, as in PostgreSQL.
	pg_rows(t, store, "SELECT x FROM generate_series(1, 5) x ORDER BY x OFFSET 1 ROWS FETCH FIRST 2 ROWS ONLY", {"2", "3"})
	pg_rows(t, store, "SELECT value FROM generate_series(1, 2)", {"1", "2"})
}

@(test)
test_pg_jsonb_operators_and_builders :: proc(t: ^testing.T) {
	store := pg_session_store(t)
	if store == nil do return
	defer db.store_close(store)
	pg_rows(t, store, "SELECT '{\"a\":{\"b\":1}}'::jsonb #> '{a,b}', '{\"a\":{\"b\":\"x\"}}'::jsonb #>> '{a,b}', '{\"a\":[5,6]}'::jsonb #> '{a,1}'", {"1", "x", "6"})
	pg_rows(t, store, "SELECT '{\"a\":1}'::jsonb ? 'a', '{\"a\":1}'::jsonb ? 'b', '[\"x\"]'::jsonb ? 'x'", {"true", "false", "true"})
	pg_rows(t, store, "SELECT '{\"a\":1,\"b\":{\"c\":2}}'::jsonb @> '{\"b\":{\"c\":2}}', '{\"a\":1}'::jsonb @> '{\"a\":2}', '[1,2,3]'::jsonb @> '[3,1]'", {"true", "false", "true"})
	pg_rows(t, store, "SELECT jsonb_build_object('bb', 1, 'a', 'x', 'a', 2), json_build_object('b', 1, 'a', 2)", {"{\"a\": 2, \"bb\": 1}", "{\"b\": 1, \"a\": 2}"})
	pg_rows(t, store, "SELECT jsonb_agg(x), json_agg(x) FROM (VALUES (1), (2)) v(x)", {"[1, 2]", "[1, 2]"})
	// A bare `?` that follows no operand is still a parameter.
	result, err := db.sql_execute_params(store, "SELECT ? + 1", []db.Value{db.value_int(1)})
	defer db.sql_result_destroy(&result)
	if testing.expectf(t, db.error_ok(err), "parameter: %s", err.message) do testing.expect_value(t, result.rows[0][0].i, i64(2))
	db.error_free(&err)
}
