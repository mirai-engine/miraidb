package tests

import "core:strings"
import "core:testing"

import db "../engine"

// A table's number in its store (Table_Schema.table_id, D3) is dense, is
// never given twice while the process runs, and stays with the table through
// a copy, an ALTER and a rename: PostgreSQL's catalog derives the oid from it.
@(test)
test_a_table_keeps_its_number_through_copies_alters_and_renames :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	id_of :: proc(store: ^db.Store, name: string) -> u32 {
		table, found := store.tables[name]
		return found ? table.schema.table_id : 0
	}
	run_done(t, store, "CREATE TABLE a (id INTEGER PRIMARY KEY, v TEXT)")
	run_done(t, store, "CREATE TABLE b (id INTEGER PRIMARY KEY)")
	first := id_of(store, "a")
	testing.expect(t, first != 0)
	testing.expect_value(t, id_of(store, "b"), first + 1)
	// A reader holds the table, so the next commit writes a copy.
	reader := db.tx_begin_read(store)
	run_done(t, store, "INSERT INTO a VALUES (1, 'one')")
	held, _ := db.tx_table(reader, "a")
	testing.expect(t, held != store.tables["a"])
	testing.expect_value(t, held.schema.table_id, first)
	testing.expect_value(t, id_of(store, "a"), first)
	db.tx_end(reader)
	run_done(t, store, "ALTER TABLE a ADD COLUMN w INTEGER")
	testing.expect_value(t, id_of(store, "a"), first)
	run_done(t, store, "ALTER TABLE a RENAME TO renamed")
	testing.expect_value(t, id_of(store, "renamed"), first)
	// A table dropped gives its number to nobody.
	run_done(t, store, "DROP TABLE b")
	run_done(t, store, "CREATE TABLE c (id INTEGER PRIMARY KEY)")
	testing.expect_value(t, id_of(store, "c"), first + 2)

	// A reopen numbers the tables again in the order the log made them; an
	// ALTER the log replays keeps the number of the table it replaces.
	durable := fresh_db(t, "table_ids")
	if durable == nil do return
	run_done(t, durable, "CREATE TABLE x (id INTEGER PRIMARY KEY)")
	run_done(t, durable, "CREATE TABLE y (id INTEGER PRIMARY KEY)")
	run_done(t, durable, "ALTER TABLE x ADD COLUMN v TEXT")
	before_x, before_y := id_of(durable, "x"), id_of(durable, "y")
	db.store_close(durable)
	reopened, reopen_err := db.store_open("_test_table_ids", {persistent = true, durable = false})
	if !testing.expectf(t, db.error_ok(reopen_err), "reopen: %s", reopen_err.message) do return
	testing.expect_value(t, id_of(reopened, "x"), before_x)
	testing.expect_value(t, id_of(reopened, "y"), before_y)
	cleanup_db(reopened, "table_ids")
}

// PostgreSQL's catalog relations and functions are a projection of the
// engine's schemas: the rows a driver or an ORM reads to reflect a table come
// from the same walk, with the names, oids and type spellings PostgreSQL
// gives them.
@(test)
test_the_postgresql_catalog_projects_the_schema :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE p (id INTEGER PRIMARY KEY, name VARCHAR(20) NOT NULL, price NUMERIC(8,2) DEFAULT 1.5)")
	run_done(t, store, "CREATE TABLE c (p INT REFERENCES p (id) ON DELETE CASCADE, v TEXT UNIQUE, CHECK (length(v) > 0))")
	run_done(t, store, "CREATE INDEX c_v2 ON c (v) WHERE v > 'a'")
	run_done(t, store, "CREATE VIEW pv AS SELECT id FROM p")

	kind :: proc(t: ^testing.T, store: ^db.Store, name: string) -> string {
		return scalar(t, store, strings.concatenate({"SELECT relkind FROM pg_catalog.pg_class WHERE relname = '", name, "'"}, context.temp_allocator)).s
	}
	testing.expect_value(t, kind(t, store, "p"), "r")
	testing.expect_value(t, kind(t, store, "p_pkey"), "i")
	testing.expect_value(t, kind(t, store, "c_v_key"), "i")
	testing.expect_value(t, kind(t, store, "pv"), "v")
	// regclass names a relation by its oid, and back.
	testing.expect_value(t, scalar(t, store, "SELECT 'p'::regclass = (SELECT oid FROM pg_catalog.pg_class WHERE relname = 'p')").b, true)
	testing.expect_value(t, scalar(t, store, "SELECT 'p'::regclass::text").s, "p")
	testing.expect_value(t, scalar(t, store, "SELECT 'public.p'::regclass::oid > 0").b, true)
	missing := run_error(t, store, "SELECT 'nope'::regclass")
	testing.expect_value(t, missing.kind, db.Error_Kind.Table_Not_Found)
	// Columns, with the types they were declared with.
	type_of :: proc(t: ^testing.T, store: ^db.Store, attnum: string) -> string {
		sql := strings.concatenate({"SELECT pg_catalog.format_type(atttypid, atttypmod) FROM pg_catalog.pg_attribute WHERE attrelid = 'p'::regclass AND attnum = ", attnum}, context.temp_allocator)
		return scalar(t, store, sql).s
	}
	testing.expect_value(t, type_of(t, store, "1"), "integer")
	testing.expect_value(t, type_of(t, store, "2"), "character varying(20)")
	testing.expect_value(t, type_of(t, store, "3"), "numeric(8,2)")
	testing.expect_value(t, scalar(t, store, "SELECT attnotnull FROM pg_catalog.pg_attribute WHERE attrelid = 'p'::regclass AND attname = 'name'").b, true)
	testing.expect_value(t, scalar(t, store, "SELECT pg_catalog.pg_get_expr(adbin, adrelid) FROM pg_catalog.pg_attrdef WHERE adrelid = 'p'::regclass").s, "1.5")
	testing.expect_value(t, scalar(t, store, "SELECT data_type FROM information_schema.columns WHERE table_name = 'p' AND column_name = 'name'").s, "character varying")
	testing.expect_value(t, scalar(t, store, "SELECT character_maximum_length FROM information_schema.columns WHERE table_name = 'p' AND column_name = 'name'").i, i64(20))
	// Keys and constraints, named as PostgreSQL names them.
	testing.expect_value(t, scalar(t, store, "SELECT a.attname FROM pg_catalog.pg_index i JOIN pg_catalog.pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey) WHERE i.indrelid = 'p'::regclass AND i.indisprimary").s, "id")
	testing.expect_value(t, scalar(t, store, "SELECT conname FROM pg_catalog.pg_constraint WHERE conrelid = 'c'::regclass AND contype = 'f'").s, "c_p_fkey")
	testing.expect_value(t, scalar(t, store, "SELECT pg_catalog.pg_get_constraintdef(oid) FROM pg_catalog.pg_constraint WHERE conrelid = 'c'::regclass AND contype = 'f'").s, "FOREIGN KEY (p) REFERENCES p(id) ON DELETE CASCADE")
	testing.expect_value(t, scalar(t, store, "SELECT pg_catalog.pg_get_constraintdef(oid) FROM pg_catalog.pg_constraint WHERE conrelid = 'c'::regclass AND contype = 'u'").s, "UNIQUE (v)")
	check := scalar(t, store, "SELECT pg_catalog.pg_get_constraintdef(oid) FROM pg_catalog.pg_constraint WHERE conrelid = 'c'::regclass AND contype = 'c'").s
	testing.expectf(t, strings.has_prefix(check, "CHECK ((") && strings.contains(check, "length(v) > 0"), "check: %s", check)
	testing.expect_value(t, scalar(t, store, "SELECT kcu.column_name FROM information_schema.table_constraints tc JOIN information_schema.key_column_usage kcu ON kcu.constraint_name = tc.constraint_name WHERE tc.table_name = 'p' AND tc.constraint_type = 'PRIMARY KEY'").s, "id")
	testing.expect_value(t, scalar(t, store, "SELECT delete_rule FROM information_schema.referential_constraints WHERE constraint_name = 'c_p_fkey'").s, "CASCADE")
	indexdef := scalar(t, store, "SELECT indexdef FROM pg_catalog.pg_indexes WHERE indexname = 'c_v2'").s
	testing.expectf(t, strings.has_prefix(indexdef, "CREATE INDEX c_v2 ON public.c USING btree (v) WHERE ("), "indexdef: %s", indexdef)
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM information_schema.views WHERE table_name = 'pv'").i, i64(1))
	testing.expect_value(t, scalar(t, store, "SELECT table_type FROM information_schema.tables WHERE table_name = 'pv'").s, "VIEW")
	// Types, by oid, as psycopg reads them.
	testing.expect_value(t, scalar(t, store, "SELECT typarray FROM pg_catalog.pg_type WHERE typname = 'int4'").i, i64(1007))
	testing.expect_value(t, scalar(t, store, "SELECT 'int4'::regtype::text").s, "integer")

	// Without its schema a catalog relation is still found, as PostgreSQL
	// searches pg_catalog first; a program's table of the same name wins.
	testing.expect_value(t, scalar(t, store, "SELECT oid FROM pg_type WHERE typname = 'text'").i, i64(25))
	run_done(t, store, "CREATE TABLE pg_type (x INT)")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM pg_type").i, i64(0))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM pg_catalog.pg_type WHERE typname = 'text'").i, i64(1))
}

// A SQLite database keeps SQLite's names: no unqualified pg_ relation and no
// PostgreSQL catalog function.
@(test)
test_a_sqlite_database_has_no_postgresql_catalog_names :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	store.sqlite_rules = true
	testing.expect(t, run_error(t, store, "SELECT * FROM pg_type").kind != .None)
	testing.expect(t, run_error(t, store, "SELECT format_type(23, -1)").kind != .None)
	testing.expect_value(t, scalar(t, store, "SELECT version()").s, db.ENGINE_VERSION_TEXT)
}

// PostgreSQL's settings answer SHOW and current_setting() with what the
// session SET, or the default; RESET goes back to it.
@(test)
test_postgresql_settings_read_back_what_set_wrote :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	shown := run_temp(t, store, "SHOW standard_conforming_strings")
	testing.expect_value(t, len(shown.columns), 1)
	if len(shown.columns) == 1 do testing.expect_value(t, shown.columns[0], "standard_conforming_strings")
	if testing.expect_value(t, len(shown.rows), 1) do testing.expect_value(t, shown.rows[0][0].s, "on")
	testing.expect_value(t, scalar(t, store, "SELECT current_setting('server_version_num')::int >= 120000").b, true)
	run_done(t, store, "SET search_path TO \"$user\", public")
	testing.expect_value(t, scalar(t, store, "SHOW search_path").s, "\"$user\", public")
	run_done(t, store, "SET search_path = public")
	testing.expect_value(t, scalar(t, store, "SELECT current_setting('search_path')").s, "public")
	testing.expect_value(t, scalar(t, store, "SELECT setting FROM pg_catalog.pg_settings WHERE name = 'search_path'").s, "public")
	run_done(t, store, "RESET search_path")
	testing.expect_value(t, scalar(t, store, "SHOW search_path").s, "\"$user\", public")
	run_done(t, store, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED")
	testing.expect_value(t, scalar(t, store, "SHOW transaction_isolation").s, "read committed")
	run_done(t, store, "SET TIME ZONE 'UTC'")
	testing.expect_value(t, scalar(t, store, "SELECT current_setting('TimeZone')").s, "UTC")
	testing.expect(t, run_error(t, store, "SELECT current_setting('no_such_setting')").kind != .None)
	testing.expect_value(t, scalar(t, store, "SELECT current_setting('no_such_setting', true)").kind, db.Value_Kind.Null)
	testing.expect(t, strings.has_prefix(scalar(t, store, "SELECT version()").s, "PostgreSQL 14.0 "))
	// A variable of the engine's own keeps its two columns.
	run_done(t, store, "SET answer = 41 + 1")
	answer := run_temp(t, store, "SHOW answer")
	testing.expect_value(t, len(answer.columns), 2)
}
