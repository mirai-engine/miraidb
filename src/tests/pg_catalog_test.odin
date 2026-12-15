package tests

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
