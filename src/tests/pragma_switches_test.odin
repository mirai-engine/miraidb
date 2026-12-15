package tests

import "core:testing"

import db "../engine"

@(private = "file")
switch_int :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) -> i64 {
	stmt := db.embed_prepare(conn, sql)
	if !testing.expectf(t, stmt != nil, "prepare %s", sql, loc = loc) do return -1
	defer db.embed_finalize(stmt)
	has_row, err := db.embed_step(stmt)
	defer db.error_free(&err)
	if !testing.expectf(t, has_row && err.kind == .None, "%s: %s", sql, err.message, loc = loc) do return -1
	return db.embed_column_int(stmt, 0)
}

@(private = "file")
switch_exec :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) {
	err := db.embed_exec(conn, sql)
	testing.expectf(t, err.kind == .None, "%s: %s", sql, err.message, loc = loc)
	db.error_free(&err)
}

@(private = "file")
switch_fails :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) {
	err := db.embed_exec(conn, sql)
	testing.expectf(t, err.kind != .None, "%s ran", sql, loc = loc)
	db.error_free(&err)
}

// SQLite's per-connection switches the migrators set (DE-88): each is read
// back and does what SQLite's does, on this connection only.
@(test)
test_connection_switches_do_what_sqlite_does :: proc(t: ^testing.T) {
	conn, open_err := db.embed_open(":memory:")
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	switch_exec(t, conn, "CREATE TABLE t (a INT CHECK (a > 0))")

	// query_only refuses every write and no read.
	testing.expect_value(t, switch_int(t, conn, "PRAGMA query_only"), i64(0))
	switch_exec(t, conn, "PRAGMA query_only = ON")
	testing.expect_value(t, switch_int(t, conn, "PRAGMA query_only"), i64(1))
	switch_fails(t, conn, "INSERT INTO t VALUES (1)")
	switch_fails(t, conn, "CREATE TABLE u (a INT)")
	testing.expect_value(t, switch_int(t, conn, "SELECT count(*) FROM t"), i64(0))
	switch_exec(t, conn, "PRAGMA query_only = 0")
	switch_exec(t, conn, "INSERT INTO t VALUES (1)")

	// ignore_check_constraints lets a row the CHECK refuses in.
	switch_fails(t, conn, "INSERT INTO t VALUES (-1)")
	switch_exec(t, conn, "PRAGMA ignore_check_constraints = ON")
	switch_exec(t, conn, "INSERT INTO t VALUES (-1)")
	switch_exec(t, conn, "PRAGMA ignore_check_constraints = OFF")
	switch_fails(t, conn, "INSERT INTO t VALUES (-2)")

	// case_sensitive_like: LIKE tells ASCII case apart.
	testing.expect_value(t, switch_int(t, conn, "SELECT 'a' LIKE 'A'"), i64(1))
	switch_exec(t, conn, "PRAGMA case_sensitive_like = ON")
	testing.expect_value(t, switch_int(t, conn, "SELECT 'a' LIKE 'A'"), i64(0))
	testing.expect_value(t, switch_int(t, conn, "SELECT 'a' LIKE 'a'"), i64(1))
	switch_exec(t, conn, "PRAGMA case_sensitive_like = OFF")

	// recursive_triggers lets a trigger fire again inside its own chain.
	switch_exec(t, conn, "CREATE TABLE r (n INT)")
	switch_exec(t, conn, "CREATE TRIGGER grow AFTER INSERT ON r WHEN NEW.n < 5 BEGIN INSERT INTO r VALUES (NEW.n + 1); END")
	switch_exec(t, conn, "INSERT INTO r VALUES (1)")
	testing.expect_value(t, switch_int(t, conn, "SELECT count(*) FROM r"), i64(2))
	switch_exec(t, conn, "DELETE FROM r")
	switch_exec(t, conn, "PRAGMA recursive_triggers = ON")
	testing.expect_value(t, switch_int(t, conn, "PRAGMA recursive_triggers"), i64(1))
	switch_exec(t, conn, "INSERT INTO r VALUES (1)")
	testing.expect_value(t, switch_int(t, conn, "SELECT count(*) FROM r"), i64(5))

	// defer_foreign_keys checks every key at COMMIT.
	switch_exec(t, conn, "CREATE TABLE p (id INTEGER PRIMARY KEY)")
	switch_exec(t, conn, "CREATE TABLE c (p INT REFERENCES p (id))")
	switch_fails(t, conn, "INSERT INTO c VALUES (7)")
	switch_exec(t, conn, "PRAGMA defer_foreign_keys = ON")
	switch_exec(t, conn, "BEGIN")
	switch_exec(t, conn, "INSERT INTO c VALUES (7)")
	switch_exec(t, conn, "INSERT INTO p VALUES (7)")
	switch_exec(t, conn, "COMMIT")
	switch_exec(t, conn, "BEGIN")
	switch_exec(t, conn, "INSERT INTO c VALUES (8)")
	switch_fails(t, conn, "COMMIT")
	// The failed COMMIT leaves the transaction open, as SQLite does (DE-110):
	// a parent for the row lets it commit.
	switch_exec(t, conn, "INSERT INTO p VALUES (8)")
	switch_exec(t, conn, "COMMIT")
	switch_exec(t, conn, "PRAGMA defer_foreign_keys = OFF")

	// legacy_alter_table leaves a view as written when its table is renamed.
	switch_exec(t, conn, "CREATE TABLE old_name (a INT)")
	switch_exec(t, conn, "CREATE VIEW sees AS SELECT a FROM old_name")
	switch_exec(t, conn, "PRAGMA legacy_alter_table = ON")
	switch_exec(t, conn, "ALTER TABLE old_name RENAME TO new_name")
	switch_fails(t, conn, "SELECT * FROM sees")
	switch_exec(t, conn, "PRAGMA legacy_alter_table = OFF")

	// trusted_schema reads back what it was set to.
	testing.expect_value(t, switch_int(t, conn, "PRAGMA trusted_schema"), i64(1))
	switch_exec(t, conn, "PRAGMA trusted_schema = OFF")
	testing.expect_value(t, switch_int(t, conn, "PRAGMA trusted_schema"), i64(0))
}
