package tests

import "core:strings"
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

// Joins in parentheses read as the flat join they mean (DE-80); one after a
// RIGHT or FULL join is refused rather than read wrong.
// test_a_group_of_joins_after_a_left_join reads the one after a LEFT JOIN.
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
	testing.expect(t, run_error(t, store, "SELECT 1 FROM ja RIGHT JOIN (jb JOIN jc ON jb.y = jc.y) ON ja.x = jb.x").kind != .None)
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

// Several ON CONFLICT clauses are tried in order: the first whose target the
// row collides on answers it, and only the last may name no target (DE-80).
// The rows are SQLite's.
@(test)
test_several_on_conflict_clauses :: proc(t: ^testing.T) {
	store := grammar_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE mu (a INTEGER PRIMARY KEY, b TEXT UNIQUE, n INT)")
	run_done(t, store, "INSERT INTO mu VALUES (1, 'x', 0), (2, 'y', 0)")
	run_done(t, store, "INSERT INTO mu VALUES (1, 'z', 5), (3, 'y', 7), (4, 'w', 9) ON CONFLICT(a) DO UPDATE SET n = n + 100 ON CONFLICT(b) DO UPDATE SET n = n + 1000 ON CONFLICT DO NOTHING")
	testing.expect_value(t, scalar(t, store, "SELECT group_concat(a || b || n, ' ') FROM (SELECT * FROM mu ORDER BY a)").s, "1x100 2y1000 4w9")
	// Both keys collide: the clause written first answers.
	run_done(t, store, "INSERT INTO mu VALUES (1, 'y', 5) ON CONFLICT(b) DO UPDATE SET n = n + 1 ON CONFLICT(a) DO UPDATE SET n = n + 2")
	testing.expect_value(t, scalar(t, store, "SELECT n FROM mu WHERE a = 2").i, i64(1001))
	testing.expect_value(t, scalar(t, store, "SELECT n FROM mu WHERE a = 1").i, i64(100))
	run_done(t, store, "INSERT INTO mu VALUES (1, 'y', 5) ON CONFLICT(a) DO UPDATE SET n = n + 2 ON CONFLICT(b) DO UPDATE SET n = n + 1")
	testing.expect_value(t, scalar(t, store, "SELECT n FROM mu WHERE a = 1").i, i64(102))
	// A collision no clause names is the error it was.
	testing.expect_value(t, run_error(t, store, "INSERT INTO mu VALUES (9, 'y', 5) ON CONFLICT(a) DO NOTHING").kind, db.Error_Kind.Duplicate_Unique)
	testing.expect_value(t, run_error(t, store, "INSERT INTO mu VALUES (9, 'y', 5) ON CONFLICT DO NOTHING ON CONFLICT(a) DO NOTHING").kind, db.Error_Kind.Sql_Syntax)
}

// EXCLUDE takes rows out of a window frame: the row, its peers and the row,
// or its peers alone (DE-80). The sums are SQLite's.
@(test)
test_window_frame_exclude :: proc(t: ^testing.T) {
	store := grammar_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE wx (x INT)")
	run_done(t, store, "INSERT INTO wx VALUES (1), (2), (2), (3)")
	sums :: proc(t: ^testing.T, store: ^db.Store, exclude: string) -> string {
		rows := strings.concatenate({"SELECT group_concat(r || ':' || coalesce(g, 'n'), ' ') FROM (SELECT sum(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE ", exclude, ") AS r, sum(x) OVER (ORDER BY x RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW EXCLUDE ", exclude, ") AS g FROM wx)"}, context.temp_allocator)
		return scalar(t, store, rows).s
	}
	testing.expect_value(t, sums(t, store, "NO OTHERS"), "3:1 5:5 7:5 5:8")
	testing.expect_value(t, sums(t, store, "CURRENT ROW"), "2:n 3:3 5:3 2:5")
	testing.expect_value(t, sums(t, store, "GROUP"), "2:n 1:1 3:1 2:5")
	testing.expect_value(t, sums(t, store, "TIES"), "3:1 3:3 5:3 5:8")
	testing.expect_value(t, scalar(t, store, "SELECT group_concat(f, ' ') FROM (SELECT first_value(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW) AS f FROM wx)").s, "2 1 2 2")
	// Without an ORDER BY every row is a peer: GROUP leaves none.
	testing.expect_value(t, scalar(t, store, "SELECT max(c) FROM (SELECT count(*) OVER (ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE GROUP) AS c FROM wx)").i, i64(0))
	testing.expect(t, run_error(t, store, "SELECT sum(x) OVER (ORDER BY x ROWS 1 PRECEDING EXCLUDE OTHERS) FROM wx").kind != .None)
}

// A negative LIMIT is no limit and a negative OFFSET is 0, as SQLite reads
// them; a PostgreSQL connection refuses both, as PostgreSQL does (DE-80).
@(test)
test_negative_limit_and_offset :: proc(t: ^testing.T) {
	store := grammar_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE lx (x INT)")
	run_done(t, store, "INSERT INTO lx VALUES (1), (2), (3), (4)")
	testing.expect_value(t, len(run_temp(t, store, "SELECT x FROM lx LIMIT -1").rows), 4)
	testing.expect_value(t, len(run_temp(t, store, "SELECT x FROM lx LIMIT -5 OFFSET 1").rows), 3)
	testing.expect_value(t, scalar(t, store, "SELECT x FROM lx ORDER BY x LIMIT 1 OFFSET -3").i, i64(1))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM (SELECT x FROM lx ORDER BY x DESC LIMIT -1)").i, i64(4))
	store.default_session.postgres = true
	testing.expect(t, run_error(t, store, "SELECT x FROM lx LIMIT -1").kind != .None)
	testing.expect(t, run_error(t, store, "SELECT x FROM lx OFFSET -1").kind != .None)
}

// A subquery may open with its own WITH, in FROM, as a value, after IN and
// EXISTS; its CTEs are its own (DE-80, DE-77).
@(test)
test_with_inside_a_subquery :: proc(t: ^testing.T) {
	store := grammar_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE wq (x INT)")
	run_done(t, store, "INSERT INTO wq VALUES (1), (2), (2), (3)")
	testing.expect_value(t, scalar(t, store, "SELECT * FROM (WITH w AS (SELECT 5 AS q) SELECT q FROM w)").i, i64(5))
	testing.expect_value(t, scalar(t, store, "SELECT (WITH c AS (SELECT max(x) AS m FROM wq) SELECT m FROM c)").i, i64(3))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM wq WHERE x IN (WITH d AS (SELECT 2) SELECT * FROM d) AND EXISTS (WITH e AS (SELECT 1) SELECT * FROM e)").i, i64(2))
	// The inner w is not the outer one.
	testing.expect_value(t, scalar(t, store, "WITH w AS (SELECT 1 AS a) SELECT i.a * 10 + w.a FROM (WITH w AS (SELECT 2 AS a) SELECT a FROM w) AS i, w").i, i64(21))
	run_done(t, store, "INSERT INTO wq SELECT i FROM (WITH RECURSIVE n(i) AS (SELECT 10 UNION ALL SELECT i + 1 FROM n WHERE i < 12) SELECT i FROM n)")
	testing.expect_value(t, scalar(t, store, "SELECT sum(x) FROM wq").i, i64(41))
	// Its CTE is gone after it: a later statement does not see it.
	testing.expect(t, run_error(t, store, "SELECT * FROM w").kind != .None)
}

// A group of joins after a LEFT JOIN joins as one inner join, and a left row
// it gives nothing has every table of it NULL (DE-80). The rows are SQLite's.
@(test)
test_a_group_of_joins_after_a_left_join :: proc(t: ^testing.T) {
	store := grammar_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE gp (id INT, k INT)")
	run_done(t, store, "CREATE TABLE gq (id INT, k INT)")
	run_done(t, store, "CREATE TABLE gr (id INT, k INT)")
	run_done(t, store, "CREATE TABLE gs (id INT, k INT)")
	run_done(t, store, "INSERT INTO gp VALUES (1, 1), (2, 2), (3, 3), (4, 1)")
	run_done(t, store, "INSERT INTO gq VALUES (1, 1), (2, 3), (5, 1)")
	run_done(t, store, "INSERT INTO gr VALUES (1, 1), (3, 3), (4, 1)")
	run_done(t, store, "INSERT INTO gs VALUES (7, 1), (8, 2)")
	rows :: proc(t: ^testing.T, store: ^db.Store, sql: string) -> string {
		wrapped := strings.concatenate({"SELECT group_concat(line, ' ') FROM (", sql, ")"}, context.temp_allocator)
		return scalar(t, store, wrapped).s
	}
	testing.expect_value(t, rows(t, store, "SELECT gp.id || '.' || coalesce(gq.id, 'n') || '.' || coalesce(gr.id, 'n') AS line FROM gp LEFT JOIN (gq JOIN gr ON gq.k = gr.k) ON gp.k = gq.k ORDER BY gp.id, gq.id, gr.id"), "1.1.1 1.1.4 1.5.1 1.5.4 2.n.n 3.2.3 4.1.1 4.1.4 4.5.1 4.5.4")
	// The ON after the group and the ON inside it both narrow the group; the
	// left rows keep their order.
	testing.expect_value(t, rows(t, store, "SELECT gp.id || '.' || coalesce(gq.id, 'n') || '.' || coalesce(gr.id, 'n') AS line FROM gp LEFT JOIN (gq JOIN gr ON gq.k = gr.k AND gr.id > 1) ON gp.k = gq.k AND gq.id < 5"), "1.1.4 2.n.n 3.2.3 4.1.4")
	testing.expect_value(t, rows(t, store, "SELECT gp.id || '.' || coalesce(gq.id, 'n') || '.' || coalesce(gr.id, 'n') || '.' || gs.id AS line FROM gp LEFT JOIN (gq JOIN gr ON gq.k = gr.k) ON gp.k = gq.k JOIN gs ON gs.k = gp.k ORDER BY gp.id, gq.id, gr.id"), "1.1.1.7 1.1.4.7 1.5.1.7 1.5.4.7 2.n.n.8 4.1.1.7 4.1.4.7 4.5.1.7 4.5.4.7")
	testing.expect_value(t, rows(t, store, "SELECT gp.id AS line FROM gp LEFT JOIN (gq JOIN gr ON gq.k = gr.k) ON gp.k = gq.k WHERE gr.id IS NULL"), "2")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM gp LEFT JOIN (gq JOIN gr ON gq.k = gr.k JOIN gs ON gs.k = gr.k) ON gp.k = gq.k").i, i64(10))
	// Inside the group gq is never NULL, so ON terms that accept a NULL find
	// nothing more.
	testing.expect_value(t, scalar(t, store, "SELECT count(*) || '/' || sum(gq.id IS NULL) FROM gp LEFT JOIN (gq JOIN gr ON gq.k IS NULL OR gq.k = gr.k) ON gp.k = gq.k OR gq.id IS NULL").s, "10/1")
	// An empty first table of the group gives each left row one row of NULLs,
	// not a NULL row the rest of the group then joins to.
	run_done(t, store, "CREATE TABLE ge (id INT, k INT)")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM gp LEFT JOIN (ge JOIN gr ON ge.k IS NULL OR ge.k = gr.k) ON gp.k = ge.k OR ge.id IS NULL").i, i64(4))
	testing.expect(t, run_error(t, store, "SELECT 1 FROM gp LEFT JOIN (gq LEFT JOIN gr ON gq.k = gr.k) ON gp.k = gq.k").kind != .None)
}
