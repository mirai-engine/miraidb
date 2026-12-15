package tests

import "core:testing"

import db "../engine"

@(private = "file")
grammar_store :: proc(t: ^testing.T) -> ^db.Store {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return nil
	return store
}

// The upsert's DO UPDATE ... WHERE leaves a row it is not true for as it is,
// and an INSERT ... SELECT takes an ON CONFLICT clause too (DE-80).
@(test)
test_an_upsert_takes_a_where_and_a_select :: proc(t: ^testing.T) {
	store := grammar_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE up (k INTEGER PRIMARY KEY, v INT, n INT DEFAULT 0)")
	run_done(t, store, "INSERT INTO up VALUES (1, 10, 0)")
	run_done(t, store, "INSERT INTO up VALUES (1, 20, 0) ON CONFLICT (k) DO UPDATE SET v = excluded.v, n = n + 1 WHERE excluded.v > v")
	run_done(t, store, "INSERT INTO up VALUES (1, 5, 0) ON CONFLICT (k) DO UPDATE SET v = excluded.v, n = n + 1 WHERE excluded.v > v")
	testing.expect_value(t, scalar(t, store, "SELECT v FROM up").i, i64(20))
	testing.expect_value(t, scalar(t, store, "SELECT n FROM up").i, i64(1))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM up").i, i64(1))
	run_done(t, store, "INSERT INTO up SELECT 1, 30, 0 WHERE true ON CONFLICT (k) DO UPDATE SET v = excluded.v")
	testing.expect_value(t, scalar(t, store, "SELECT v FROM up").i, i64(30))
	run_done(t, store, "INSERT INTO up SELECT 1, 40, 0 WHERE true ON CONFLICT DO NOTHING")
	testing.expect_value(t, scalar(t, store, "SELECT v FROM up").i, i64(30))
}

// INSERT ... DEFAULT VALUES writes one row of defaults (DE-80).
@(test)
test_insert_default_values :: proc(t: ^testing.T) {
	store := grammar_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE dv (a INTEGER PRIMARY KEY, b TEXT DEFAULT 'x', c INT DEFAULT 7)")
	run_done(t, store, "INSERT INTO dv DEFAULT VALUES")
	run_done(t, store, "INSERT INTO dv DEFAULT VALUES")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM dv WHERE b = 'x' AND c = 7").i, i64(2))
	testing.expect_value(t, scalar(t, store, "SELECT max(a) FROM dv").i, i64(2))
	returned := run_temp(t, store, "INSERT INTO dv DEFAULT VALUES RETURNING a")
	if testing.expect_value(t, len(returned.rows), 1) do testing.expect_value(t, returned.rows[0][0].i, i64(3))
}

// `->` and `->>` with a negative slot count from the end of an array
// (DE-80).
@(test)
test_json_arrow_counts_back_from_a_negative_slot :: proc(t: ^testing.T) {
	store := grammar_store(t)
	if store == nil do return
	defer db.store_close(store)
	testing.expect_value(t, scalar(t, store, "SELECT '[1,2,3]' ->> -1").i, i64(3))
	testing.expect_value(t, scalar(t, store, "SELECT '[1,2,3]' -> -2").s, "2")
	testing.expect_value(t, scalar(t, store, "SELECT '{\"a\":[4,5]}' -> '$.a' ->> -1").i, i64(5))
	testing.expect_value(t, scalar(t, store, "SELECT '[1,2,3]' ->> -4").kind, db.Value_Kind.Null)
}

// Joins in parentheses read as the flat join they mean (DE-80); one after an
// outer join is refused rather than read wrong.
@(test)
test_parenthesized_joins :: proc(t: ^testing.T) {
	store := grammar_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE ja (x INT)")
	run_done(t, store, "CREATE TABLE jb (x INT, y INT)")
	run_done(t, store, "CREATE TABLE jc (y INT, z INT)")
	run_done(t, store, "INSERT INTO ja VALUES (1), (2)")
	run_done(t, store, "INSERT INTO jb VALUES (1, 10), (2, 20)")
	run_done(t, store, "INSERT INTO jc VALUES (10, 100)")
	testing.expect_value(t, scalar(t, store, "SELECT jc.z FROM (ja JOIN jb ON ja.x = jb.x) JOIN jc ON jc.y = jb.y").i, i64(100))
	testing.expect_value(t, scalar(t, store, "SELECT ja.x FROM ja JOIN (jb JOIN jc ON jb.y = jc.y) ON ja.x = jb.x").i, i64(1))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM ((ja JOIN jb ON ja.x = jb.x))").i, i64(2))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM (SELECT x FROM ja)").i, i64(2))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM ((SELECT x FROM ja))").i, i64(2))
	testing.expect(t, run_error(t, store, "SELECT 1 FROM ja LEFT JOIN (jb JOIN jc ON jb.y = jc.y) ON ja.x = jb.x").kind != .None)
}

// ON DELETE and ON UPDATE SET NULL and SET DEFAULT (DE-82): the children's
// key columns become NULL, or their defaults, and a default that names no
// parent fails the key.
@(test)
test_foreign_key_set_null_and_set_default :: proc(t: ^testing.T) {
	store := grammar_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE par (id INTEGER PRIMARY KEY)")
	run_done(t, store, "INSERT INTO par VALUES (1), (2), (9)")
	run_done(t, store, "CREATE TABLE kid_n (p INT REFERENCES par (id) ON DELETE SET NULL ON UPDATE SET NULL)")
	run_done(t, store, "CREATE TABLE kid_d (p INT DEFAULT 9 REFERENCES par (id) ON DELETE SET DEFAULT ON UPDATE NO ACTION)")
	run_done(t, store, "INSERT INTO kid_n VALUES (1), (2)")
	run_done(t, store, "INSERT INTO kid_d VALUES (1)")
	run_done(t, store, "DELETE FROM par WHERE id = 1")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM kid_n WHERE p IS NULL").i, i64(1))
	testing.expect_value(t, scalar(t, store, "SELECT p FROM kid_d").i, i64(9))
	run_done(t, store, "UPDATE par SET id = 3 WHERE id = 2")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM kid_n WHERE p IS NULL").i, i64(2))
	// The default names no parent once 9 goes: the delete fails.
	testing.expect(t, run_error(t, store, "DELETE FROM par WHERE id = 9").kind != .None)
	testing.expect_value(t, scalar(t, store, "SELECT on_delete FROM pragma_foreign_key_list('kid_n')").s, "SET NULL")
	testing.expect_value(t, scalar(t, store, "SELECT on_delete FROM pragma_foreign_key_list('kid_d')").s, "SET DEFAULT")
	testing.expect_value(t, scalar(t, store, "SELECT delete_rule FROM information_schema.referential_constraints WHERE constraint_name = 'kid_n_p_fkey'").s, "SET NULL")
}
