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

// The same for an UPDATE (DE-01): its BEFORE trigger runs before NOT NULL, CHECK
// and UNIQUE, so a row OR IGNORE then leaves as it was has had it run, and
// UPDATE OR REPLACE runs it once. What SQLite 3.45 logs.
@(test)
test_a_before_update_trigger_runs_before_the_constraints :: proc(t: ^testing.T) {
	store := fresh_db(t, "before_update_order")
	if store == nil do return
	defer cleanup_db(store, "before_update_order")
	for sql in ([]string {
		"CREATE TABLE log (seq INTEGER PRIMARY KEY, w TEXT)",
		"CREATE TABLE t (id INTEGER PRIMARY KEY, a NOT NULL, b CHECK (b > 0), u UNIQUE)",
		"CREATE TRIGGER tbu BEFORE UPDATE ON t BEGIN INSERT INTO log (w) VALUES ('bu ' || OLD.id || '->' || NEW.id || ' ' || coalesce(NEW.a, 'null') || ' ' || NEW.u); END",
		"CREATE TRIGGER tbd BEFORE DELETE ON t BEGIN INSERT INTO log (w) VALUES ('bd ' || OLD.id); END",
		"INSERT INTO t VALUES (1, 1, 1, 'x'), (2, 1, 1, 'y'), (3, 1, 1, 'z')",
		"UPDATE OR IGNORE t SET a = NULL WHERE id = 1",
		"UPDATE OR IGNORE t SET b = -1 WHERE id = 1",
		"UPDATE OR IGNORE t SET u = 'y' WHERE id = 1",
		"UPDATE OR REPLACE t SET u = 'z' WHERE id = 2",
	}) {
		run_done(t, store, sql)
	}
	testing.expect_value(t, scalar(t, store, "SELECT group_concat(w, ',') FROM (SELECT w FROM log ORDER BY seq)").s, "bu 1->1 null x,bu 1->1 1 x,bu 1->1 1 y,bu 2->2 1 z")
	testing.expect_value(t, scalar(t, store, "SELECT group_concat(id || a || b || u, ',') FROM (SELECT * FROM t ORDER BY id)").s, "111x,211z")
}
