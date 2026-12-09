package tests

import "core:testing"

// A BEFORE INSERT trigger runs before the row's constraints are checked, as in
// SQLite (DE-01): a row that INSERT OR IGNORE then skips (NOT NULL, CHECK,
// UNIQUE) has had its trigger run, and the trigger's own writes stay. A rowid
// chosen for the row is not chosen yet there: NEW.rowid and NEW of an INTEGER
// PRIMARY KEY are -1 (DE-03). A REPLACE runs the trigger once, before the row
// it replaces goes. What SQLite 3.45 logs for the same statements.
@(test)
test_a_before_trigger_runs_before_the_constraints :: proc(t: ^testing.T) {
	store := fresh_db(t, "before_order")
	if store == nil do return
	defer cleanup_db(store, "before_order")
	for sql in ([]string {
		"CREATE TABLE log (seq INTEGER PRIMARY KEY, w TEXT)",
		"CREATE TABLE t (id INTEGER PRIMARY KEY, a NOT NULL, b CHECK (b > 0), u UNIQUE)",
		"CREATE TABLE r (a, b)",
		"CREATE TRIGGER tb BEFORE INSERT ON t BEGIN INSERT INTO log (w) VALUES ('tb ' || coalesce(NEW.id, 'null') || ' ' || NEW.rowid); END",
		"CREATE TRIGGER rb BEFORE INSERT ON r BEGIN INSERT INTO log (w) VALUES ('rb ' || NEW.rowid); END",
		"INSERT OR IGNORE INTO t (a, b, u) VALUES (NULL, 1, 'x')",
		"INSERT OR IGNORE INTO t (a, b, u) VALUES (1, -1, 'x')",
		"INSERT INTO t (a, b, u) VALUES (1, 1, 'x')",
		"INSERT OR IGNORE INTO t (a, b, u) VALUES (1, 1, 'x')",
		"INSERT INTO t (id, a, b, u) VALUES (10, 1, 1, 'y')",
		"INSERT INTO r VALUES (1, 2)",
		"INSERT INTO r (rowid, a) VALUES (9, 1)",
		"INSERT OR REPLACE INTO t (id, a, b, u) VALUES (20, 1, 1, 'y')",
	}) {
		run_done(t, store, sql)
	}
	testing.expect_value(t, scalar(t, store, "SELECT group_concat(w, ',') FROM (SELECT w FROM log ORDER BY seq)").s, "tb -1 -1,tb -1 -1,tb -1 -1,tb -1 -1,tb 10 10,rb -1,rb 9,tb 20 20")
	testing.expect_value(t, scalar(t, store, "SELECT group_concat(id || u, ',') FROM (SELECT id, u FROM t ORDER BY id)").s, "1x,20y")
}
