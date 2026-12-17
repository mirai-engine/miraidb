package tests

import "core:strings"
import "core:testing"

import db "../engine"

// PostgreSQL's access statements over the engine's grants and policies
// (DE-107): only a superuser (the host) or a table's owner creates roles and
// policies, and a role holds what was granted to it and nothing else.

@(private = "file")
access_identity :: proc(seed: u8) -> db.Identity {
	id: db.Identity
	for i in 0 ..< len(id) do id[i] = seed
	return id
}

@(private = "file")
access_rows :: proc(t: ^testing.T, store: ^db.Store, sql: string, want: []string, loc := #caller_location) {
	result := run_temp(t, store, sql, loc)
	got := make([dynamic]string, 0, 4, context.temp_allocator)
	for row in result.rows do for value in row do append(&got, db.value_format(value, context.temp_allocator))
	testing.expectf(t, strings.join(got[:], "|", context.temp_allocator) == strings.join(want, "|", context.temp_allocator), "%s: got %v, want %v", sql, got[:], want, loc = loc)
}

@(private = "file")
access_exec :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) {
	err := db.embed_exec(conn, sql)
	testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message, loc = loc)
	db.error_free(&err)
}

// access_role is the session's current role: the variable SET ROLE writes,
// empty when none is set (RESET ROLE writes "none").
@(private = "file")
access_role_of :: proc(session: ^db.Session) -> string {
	value, found := session.variables["role"]
	if !found || value.kind != .String || value.s == "none" do return ""
	return value.s
}

@(private = "file")
access_role :: proc(conn: ^db.Embed_Conn) -> string {
	return access_role_of(&conn.session)
}

@(private = "file")
access_store :: proc(t: ^testing.T) -> ^db.Store {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return nil
	store.default_session.postgres = true
	return store
}

// The superuser creates roles, grants, memberships and policies; SET ROLE
// takes a role's rights and nothing more, the host's included.
@(test)
test_pg_roles_grants_and_set_role :: proc(t: ^testing.T) {
	store := access_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE ROLE reader LOGIN PASSWORD 'secret'")
	run_done(t, store, "ALTER ROLE reader NOLOGIN")
	testing.expect_value(t, run_error(t, store, "CREATE ROLE reader").kind, db.Error_Kind.Table_Exists)
	run_done(t, store, "CREATE ROLE writer")
	run_done(t, store, "CREATE TABLE doc (a INT)")
	run_done(t, store, "INSERT INTO doc VALUES (-1), (1), (2)")
	run_done(t, store, "GRANT SELECT, INSERT ON doc TO reader")
	run_done(t, store, "REVOKE INSERT ON doc FROM reader")
	access_rows(t, store, "SELECT privilege_type FROM information_schema.role_table_grants WHERE table_name = 'doc' AND grantee = 'reader'", {"SELECT"})
	access_rows(t, store, "SELECT has_table_privilege('reader', 'doc', 'SELECT'), has_table_privilege('reader', 'doc', 'INSERT')", {"true", "false"})
	run_done(t, store, "GRANT reader TO writer")
	access_rows(t, store, "SELECT pg_has_role('writer', 'reader', 'MEMBER'), pg_has_role('reader', 'writer', 'MEMBER')", {"true", "false"})
	// A column privilege grants nothing on the table.
	run_done(t, store, "GRANT SELECT (a) ON doc TO writer")
	run_done(t, store, "CREATE ROLE colr")
	run_done(t, store, "GRANT SELECT (a) ON doc TO colr")
	access_rows(t, store, "SELECT has_table_privilege('colr', 'doc', 'SELECT')", {"false"})
	run_done(t, store, "GRANT SELECT ON doc TO writer WITH GRANT OPTION")

	run_done(t, store, "CREATE ROLE nobody_r")
	run_done(t, store, "SET ROLE nobody_r")
	access_rows(t, store, "SELECT current_user = session_user", {"false"})
	testing.expect_value(t, run_error(t, store, "SELECT * FROM doc").kind, db.Error_Kind.Permission_Denied)
	// A role is not a superuser: it creates no role.
	testing.expect_value(t, run_error(t, store, "CREATE ROLE escalate").kind, db.Error_Kind.Permission_Denied)
	run_done(t, store, "RESET ROLE")
	access_rows(t, store, "SELECT current_user = session_user", {"true"})
	// SET LOCAL ROLE lasts to the end of its transaction.
	{
		conn := db.embed_wrap(store)
		defer db.embed_close(conn)
		conn.session.postgres = true
		access_exec(t, conn, "BEGIN")
		access_exec(t, conn, "SET LOCAL ROLE nobody_r")
		testing.expect_value(t, access_role(conn), "nobody_r")
		access_exec(t, conn, "COMMIT")
		testing.expect_value(t, access_role(conn), "")
	}
	run_done(t, store, "SET ROLE writer")
	access_rows(t, store, "SELECT count(*) FROM doc", {"3"})
	testing.expect_value(t, run_error(t, store, "INSERT INTO doc VALUES (9)").kind, db.Error_Kind.Permission_Denied)
	run_done(t, store, "RESET ROLE")

	// Row level security: a policy binds its role; the superuser passes.
	run_done(t, store, "ALTER TABLE doc ENABLE ROW LEVEL SECURITY")
	run_done(t, store, "CREATE POLICY doc_pos ON doc FOR SELECT TO reader USING (a > 0)")
	access_rows(t, store, "SELECT policyname, cmd, roles FROM pg_catalog.pg_policies WHERE tablename = 'doc'", {"doc_pos", "SELECT", "{reader}"})
	access_rows(t, store, "SELECT count(*) FROM doc", {"3"})
	run_done(t, store, "SET ROLE reader")
	access_rows(t, store, "SELECT count(*) FROM doc", {"2"})
	run_done(t, store, "RESET ROLE")
	run_done(t, store, "ALTER POLICY doc_pos ON doc USING (a > 1)")
	run_done(t, store, "SET ROLE reader")
	access_rows(t, store, "SELECT count(*) FROM doc", {"1"})
	run_done(t, store, "RESET ROLE")
	// What ALTER POLICY leaves out stays: here its USING.
	run_done(t, store, "ALTER POLICY doc_pos ON doc TO reader")
	run_done(t, store, "SET ROLE reader")
	access_rows(t, store, "SELECT count(*) FROM doc", {"1"})
	run_done(t, store, "RESET ROLE")
	// A role the policy does not name sees no row, as in PostgreSQL.
	run_done(t, store, "CREATE ROLE other_r")
	run_done(t, store, "GRANT SELECT ON doc TO other_r")
	run_done(t, store, "SET ROLE other_r")
	access_rows(t, store, "SELECT count(*) FROM doc", {"0"})
	run_done(t, store, "RESET ROLE")
	run_done(t, store, "CREATE TABLE box (a INT)")
	run_done(t, store, "CREATE POLICY box_in ON box FOR INSERT TO writer WITH CHECK (a > 0)")
	run_done(t, store, "GRANT INSERT ON box TO writer")
	run_done(t, store, "SET ROLE writer")
	testing.expect_value(t, run_error(t, store, "INSERT INTO box VALUES (-1)").kind, db.Error_Kind.Permission_Denied)
	run_done(t, store, "INSERT INTO box VALUES (1)")
	run_done(t, store, "RESET ROLE")
	testing.expect(t, run_error(t, store, "DROP POLICY doc_pos ON box").kind != .None)
	run_done(t, store, "DROP POLICY doc_pos ON doc")
	testing.expect(t, run_error(t, store, "DROP POLICY doc_pos ON doc").kind != .None)
	run_done(t, store, "ALTER TABLE doc FORCE ROW LEVEL SECURITY")
	run_done(t, store, "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO reader")
	run_done(t, store, "CREATE TABLE later (a INT)")
	access_rows(t, store, "SELECT has_table_privilege('reader', 'later', 'SELECT')", {"true"})
	run_done(t, store, "GRANT SELECT ON ALL TABLES IN SCHEMA public TO writer")
	access_rows(t, store, "SELECT has_table_privilege('writer', 'box', 'SELECT')", {"true"})
	run_done(t, store, "DROP ROLE nobody_r")
	testing.expect(t, run_error(t, store, "SET ROLE nobody_r").kind != .None)
}

// A client the server does not trust creates no role and no policy, grants
// nothing on a table it does not own and takes no role its identity does not
// hold; on its own table it is the owner, as in PostgreSQL.
@(test)
test_pg_access_refuses_an_untrusted_client :: proc(t: ^testing.T) {
	store := access_store(t)
	if store == nil do return
	defer db.store_close(store)
	run_done(t, store, "CREATE ROLE staff")
	run_done(t, store, "CREATE TABLE host_t (a INT)")
	run_done(t, store, "INSERT INTO host_t VALUES (1)")
	db.session_set_identity(&store.default_session, access_identity(0x5a))
	db.store_set_host_access(store, false)
	for sql in ([]string {
		"CREATE ROLE mine",
		"DROP ROLE staff",
		"ALTER ROLE staff SUPERUSER",
		"GRANT staff TO staff",
		"GRANT SELECT ON host_t TO staff",
		"REVOKE SELECT ON host_t FROM staff",
		"GRANT SELECT ON ALL TABLES IN SCHEMA public TO staff",
		"ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO staff",
		"CREATE POLICY p ON host_t USING (true)",
		"ALTER TABLE host_t DISABLE ROW LEVEL SECURITY",
		"SET ROLE staff",
		// Every other way of writing the current role asks the same (DE-123).
		"SET LOCAL ROLE staff",
		"SET SESSION ROLE staff",
		"SET role = 'staff'",
		"SET \"role\" TO 'staff'",
		"SELECT set_config('role', 'staff', false)",
		"SELECT set_config('ROLE', 'staff', true)",
	}) {
		testing.expectf(t, run_error(t, store, sql).kind == .Permission_Denied, "%s was not refused", sql)
	}
	{
		conn := db.embed_wrap(store)
		defer db.embed_close(conn)
		conn.session.postgres = true
		db.session_set_identity(&conn.session, access_identity(0x5a))
		access_exec(t, conn, "BEGIN")
		for sql in ([]string{"SET LOCAL ROLE staff", "SET LOCAL role = 'staff'", "SET role TO 'staff'", "SELECT set_config('role', 'staff', true)"}) {
			err := db.embed_exec(conn, sql)
			testing.expectf(t, err.kind == .Permission_Denied, "%s in a transaction: got %v %s", sql, err.kind, err.message)
			db.error_free(&err)
		}
		access_exec(t, conn, "ROLLBACK")
		testing.expect_value(t, access_role(conn), "")
	}
	testing.expect_value(t, access_role_of(&store.default_session), "")
	// Its own table: it grants and makes policies there.
	run_done(t, store, "CREATE TABLE own_t (a INT)")
	run_done(t, store, "INSERT INTO own_t VALUES (-1), (1)")
	run_done(t, store, "GRANT SELECT ON own_t TO staff")
	run_done(t, store, "CREATE POLICY own_pos ON own_t USING (a > 0)")
	run_done(t, store, "ALTER TABLE own_t ENABLE ROW LEVEL SECURITY")
	// The owner passes its own policy unless FORCE, as in PostgreSQL.
	access_rows(t, store, "SELECT count(*) FROM own_t", {"2"})
	run_done(t, store, "ALTER TABLE own_t FORCE ROW LEVEL SECURITY")
	access_rows(t, store, "SELECT count(*) FROM own_t", {"1"})
	run_done(t, store, "DROP POLICY own_pos ON own_t")
	db.store_set_host_access(store, true)
}
