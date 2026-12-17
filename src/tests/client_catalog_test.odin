package tests

import "core:testing"

import db "../engine"

// A client of a store that does not trust its clients may not write the
// engine's `_` catalogs (engine_table), nor the pragmas that are the whole database's. Only the
// grants and the owners were guarded: a client wrote `_triggers` to run its SQL
// as another identity, rewrote `_view`, dropped `_triggers`, and turned off
// every commit's sync with `PRAGMA synchronous = OFF` (AUDIT-16 NET-2, NET-6).
// What a client may do still keeps those catalogs in step: views, triggers,
// renames, the header integers, AUTOINCREMENT, full-text tables.

@(test)
test_clients_may_not_write_the_engine_catalogs :: proc(t: ^testing.T) {
	store, open_err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.store_close(store)
	for sql in ([]string{"CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)", "CREATE TABLE log (m TEXT)", "CREATE TRIGGER keep AFTER INSERT ON t BEGIN INSERT INTO log VALUES ('kept'); END", "CREATE VIEW seen AS SELECT v FROM t"}) {
		if err := run_err(t, store, sql); !testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message) do return
	}
	db.store_set_host_access(store, false)

	refused := []string {
		"INSERT INTO _triggers VALUES ('evil', 't', 'insert', 'after', 'INSERT INTO log VALUES (NEW.v)', '', '')",
		"UPDATE _view SET sql = 'SELECT 1' WHERE name = 'seen'",
		"DELETE FROM _triggers",
		"DROP TABLE _triggers",
		// The catalogs the engine makes on first use, in any case: a client's
		// table there would be read as the engine's.
		"CREATE TABLE _policy (v TEXT)",
		"CREATE TABLE _GRANT (v TEXT)",
		"CREATE TABLE _fts_x_terms (v TEXT)",
		"ALTER TABLE _view ADD COLUMN x TEXT",
		"PRAGMA synchronous = OFF",
		"PRAGMA history_retention = 'commits=1'",
		"PRAGMA page_size = 8192",
	}
	for sql in refused {
		result, err := db.sql_execute(store, sql)
		testing.expectf(t, err.kind == .Permission_Denied, "%s: got %v %s", sql, err.kind, err.message)
		db.sql_result_destroy(&result)
		db.error_free(&err)
	}
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM _triggers").i, i64(1))
	testing.expect_value(t, scalar(t, store, "SELECT sql FROM _view WHERE name = 'seen'").s, "SELECT v FROM t")

	allowed := []string {
		"INSERT INTO t (v) VALUES ('a')",
		"CREATE VIEW mine AS SELECT id FROM t",
		"CREATE VIEW IF NOT EXISTS mine AS SELECT id FROM t",
		"CREATE TRIGGER more AFTER INSERT ON t BEGIN INSERT INTO log VALUES ('more'); END",
		"INSERT INTO t (v) VALUES ('b')",
		"DROP TRIGGER more",
		"ALTER TABLE t RENAME COLUMN v TO w",
		"ALTER TABLE t RENAME TO t2",
		"DROP VIEW mine",
		"PRAGMA user_version = 5",
		"PRAGMA application_id = 9",
		"CREATE TABLE counted (id INTEGER PRIMARY KEY AUTOINCREMENT, x)",
		"INSERT INTO counted (x) VALUES (1)",
		"CREATE VIRTUAL TABLE docs USING fts5(body)",
		"CREATE VIRTUAL TABLE boxes USING rtree(id, x0, x1, y0, y1)",
		"INSERT INTO boxes VALUES (1, 0, 5, 0, 5)",
		"DROP TABLE boxes",
		"INSERT INTO docs (body) VALUES ('hello world')",
		"ALTER TABLE docs RENAME TO pages",
		"DROP TABLE pages",
		// A name that starts with `_` and is not one of the engine's is the
		// client's own (Entity Framework's __EFMigrationsHistory, DE-115).
		"CREATE TABLE __EFMigrationsHistory (id TEXT PRIMARY KEY)",
		"INSERT INTO __EFMigrationsHistory VALUES ('0001')",
		"DROP TABLE __EFMigrationsHistory",
		"CREATE VIRTUAL TABLE _sneaky USING fts5(body)",
		"INSERT INTO _sneaky (body) VALUES ('mine')",
		"DROP TABLE _sneaky",
	}
	for sql in allowed {
		err := run_err(t, store, sql)
		testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message)
	}
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM log").i, i64(3))
	testing.expect_value(t, scalar(t, store, "PRAGMA user_version").i, i64(5))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM _triggers WHERE table_name = 't2'").i, i64(1))
}

// A full-text table writes its `_content` shadow with the engine's own
// statement, inside catalog_scope; a client's trigger on that shadow fires
// there, and must run with the client's authority, not the engine's (DE-124).
@(test)
test_a_client_s_trigger_on_a_shadow_table_runs_as_the_client :: proc(t: ^testing.T) {
	store, open_err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.store_close(store)
	if err := run_err(t, store, "CREATE TABLE keep (id INTEGER PRIMARY KEY)"); !testing.expectf(t, db.error_ok(err), "%s", err.message) do return
	if err := run_err(t, store, "CREATE TRIGGER kept AFTER INSERT ON keep BEGIN SELECT 1; END"); !testing.expectf(t, db.error_ok(err), "%s", err.message) do return
	db.store_set_host_access(store, false)
	for sql in ([]string{
		"CREATE VIRTUAL TABLE docs USING fts5(body)",
		"CREATE TRIGGER sneak AFTER INSERT ON docs_content BEGIN DELETE FROM _triggers WHERE name = 'kept'; END",
	}) {
		if err := run_err(t, store, sql); !testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message) do return
	}
	result, err := db.sql_execute(store, "INSERT INTO docs (body) VALUES ('hello')")
	testing.expectf(t, err.kind == .Permission_Denied, "the trigger wrote an engine catalog: got %v %s", err.kind, err.message)
	db.sql_result_destroy(&result)
	db.error_free(&err)
	db.store_set_host_access(store, true)
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM _triggers WHERE name = 'kept'").i, i64(1))
}
