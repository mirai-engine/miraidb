package engine

// Roles and permissions are catalog data next to the row policies:
//
//	_role  (role, identity)          who has a role; '*' means every caller
//	_grant (role, table_name, action) what a role may write
//
// Writes are checked against `_grant` only when the table exists, so a database
// that never grants anything pays one map lookup per statement. Reads stay the
// job of row policies, which can call `has_role()` for the same roles.

import "core:fmt"
import "core:strings"
import "core:sync"

ROLE_TABLE :: "_role"
GRANT_TABLE :: "_grant"
OWNER_TABLE :: "_owner"

// --- What a server's client may not reach -----------------------------------
//
// A store without host access serves clients it does not trust (the server's
// default). A statement runs as the identity a token authenticated, so a client
// must not reach what decides identities and rights:
//
// - the credentials: `_token` (the token digests) and `_meta`, which holds the
//   key that signs every token and JWT: reading it is minting any identity;
// - the authority: creating, writing, altering or dropping `_role`, `_grant`,
//   `_policy` or the credentials, and GRANT, REVOKE and policy DDL;
// - SET identity, which names any identity without a token.
//
// The engine reaches those tables for itself (a token check, the rows GRANT
// writes, the policies of a dropped table) inside catalog_scope, which counts
// per thread: a statement the client wrote never runs inside one, even when a
// trigger or a view runs it on the client's behalf.

@(thread_local, private)
catalog_depth: int

@(private, deferred_none = catalog_scope_end)
catalog_scope :: proc() {
	catalog_depth += 1
}

@(private)
catalog_scope_end :: proc() {
	catalog_depth -= 1
}

// client_untrusted reports a statement a client wrote, on a store that does not
// trust its clients.
@(private)
client_untrusted :: proc(store: ^Store) -> bool {
	return store != nil && !store.host_access && catalog_depth == 0
}

// credential_table names a table a client may not even read.
@(private)
credential_table :: proc(name: string) -> bool {
	return strings.equal_fold(name, TOKEN_TABLE) || strings.equal_fold(name, META_TABLE)
}

// authority_table names a table a client may not create, write or drop: every
// table whose name starts with `_` is the engine's. The grants and the owners
// were the only ones listed, and a client wrote `_triggers` to run its own SQL
// as another identity, rewrote `_view` and dropped `_triggers` (AUDIT-16 NET-2).
// The engine keeps these catalogs in step with a statement through
// catalog_sql and catalog_row, which are not the client's writes.
@(private)
authority_table :: proc(name: string) -> bool {
	return engine_table(name)
}

// catalog_sql runs SQL the engine wrote to keep one of its `_` catalogs in
// step with a statement the caller was allowed to run.
@(private)
catalog_sql :: proc(tx: ^Tx, sql: string, params: []Value = nil) -> (Sql_Result, Error) {
	catalog_scope()
	return sql_execute_in_tx_params(tx, sql, params)
}

// catalog_row is catalog_sql for one row.
@(private)
catalog_row :: proc(tx: ^Tx, table: string, values: []Value) -> (Row_Id, Error) {
	catalog_scope()
	return tx_insert(tx, table, values)
}

// client_authority_refusal is the one answer a client gets for reaching the
// authority: it changes nothing and says how a deployment trusts its clients.
@(private)
client_authority_refusal :: proc(what: string) -> Error {
	return errf(
		.Permission_Denied,
		"%s is the host's: a client may not change it (start the server with --allow-host to trust every client)",
		what,
	)
}

// client_credential_refusal answers a client that names a credential table.
@(private)
client_credential_refusal :: proc(name: string) -> Error {
	return errf(.Permission_Denied, "%s holds the server's credentials: a client may not read it", name)
}

// client_authority_check refuses a client's create, write, alter or drop of an
// authority table.
@(private)
client_authority_check :: proc(store: ^Store, name: string) -> Error {
	if !client_untrusted(store) || !authority_table(name) do return ERROR_NONE
	return client_authority_refusal(name)
}

ROLE_SCHEMA_SQL :: `
	CREATE TABLE IF NOT EXISTS _role (
		role TEXT NOT NULL,
		identity TEXT NOT NULL
	)`

GRANT_SCHEMA_SQL :: `
	CREATE TABLE IF NOT EXISTS _grant (
		role TEXT NOT NULL,
		table_name TEXT NOT NULL,
		action TEXT NOT NULL
	)`

// identity_text is the lowercase hex form roles are granted to.
identity_text :: proc(identity: Identity) -> string {
	builder: strings.Builder
	strings.builder_init(&builder, context.allocator)
	for byte in identity {
		fmt.sbprintf(&builder, "%02x", byte)
	}
	return strings.to_string(builder)
}

@(private)
roles_ensure_tables :: proc(tx: ^Tx) -> Error {
	discarded_18, role_err := sql_execute_in_tx(tx, ROLE_SCHEMA_SQL)
	sql_result_destroy(&discarded_18)
	if role_err.kind != .None do return role_err
	discarded_19, grant_err := sql_execute_in_tx(tx, GRANT_SCHEMA_SQL)
	sql_result_destroy(&discarded_19)
	return grant_err
}

@(private)
roles_row_exists :: proc(tx: ^Tx, sql: string, params: []Value) -> (bool, Error) {
	result, err := sql_execute_in_tx_params(tx, sql, params)
	if err.kind != .None do return false, err
	defer sql_result_destroy(&result)
	return len(result.rows) > 0, ERROR_NONE
}

// sql_exec_grant handles GRANT and REVOKE, which take two shapes:
//
//	GRANT role TO identity          REVOKE role FROM identity
//	GRANT action ON table TO role   REVOKE action ON table FROM role
sql_exec_grant :: proc(tx: ^Tx, stmt: Grant_Stmt) -> (Sql_Result, Error) {
	if client_untrusted(tx.store) do return {}, client_authority_refusal(stmt.revoke ? "REVOKE" : "GRANT")
	catalog_scope()
	if len(stmt.role) == 0 do return {}, errf(.Sql_Syntax, "GRANT needs a role name")
	if ensure_err := roles_ensure_tables(tx); ensure_err.kind != .None {
		return {}, ensure_err
	}
	// This transaction reads the catalog it changes; the store's cache is
	// cleared when the commit applies it.
	tx.grants_changed = true
	if len(stmt.table) == 0 {
		// Role membership.
		if len(stmt.identity) == 0 {
			return {}, errf(.Sql_Syntax, "GRANT needs an identity or an ON table clause")
		}
		identity := strings.trim_space(stmt.identity)
		if stmt.revoke {
			dropped_1, revoke_err := sql_execute_in_tx_params(
				tx,
				"DELETE FROM _role WHERE role = ? AND identity = ?",
				[]Value{value_string(stmt.role), value_string(identity)},
			)
			sql_result_destroy(&dropped_1)
			if revoke_err.kind != .None do return {}, revoke_err
		} else {
			exists, exists_err := roles_row_exists(
				tx,
				"SELECT 1 FROM _role WHERE role = ? AND identity = ?",
				[]Value{value_string(stmt.role), value_string(identity)},
			)
			if exists_err.kind != .None do return {}, exists_err
			if !exists {
				dropped_2, insert_err := sql_execute_in_tx_params(
					tx,
					"INSERT INTO _role (role, identity) VALUES (?, ?)",
					[]Value{value_string(stmt.role), value_string(identity)},
				)
				sql_result_destroy(&dropped_2)
				if insert_err.kind != .None do return {}, insert_err
			}
		}
		return Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}, ERROR_NONE
	}
	// Table permissions.
	if len(stmt.action) == 0 do return {}, errf(.Sql_Syntax, "GRANT ... ON needs an action")
	action := strings.to_lower(stmt.action, context.temp_allocator)
	switch action {
	case "select", "insert", "update", "delete", "all", "*":
	case:
		return {}, errf(.Invalid_Argument, "unknown permission %q", stmt.action)
	}
	if stmt.revoke {
		dropped_3, revoke_err := sql_execute_in_tx_params(
			tx,
			"DELETE FROM _grant WHERE role = ? AND table_name = ? AND action = ?",
			[]Value{value_string(stmt.role), value_string(stmt.table), value_string(action)},
		)
		sql_result_destroy(&dropped_3)
		if revoke_err.kind != .None do return {}, revoke_err
	} else {
		exists, exists_err := roles_row_exists(
			tx,
			"SELECT 1 FROM _grant WHERE role = ? AND table_name = ? AND action = ?",
			[]Value{value_string(stmt.role), value_string(stmt.table), value_string(action)},
		)
		if exists_err.kind != .None do return {}, exists_err
		if !exists {
			dropped_4, insert_err := sql_execute_in_tx_params(
				tx,
				"INSERT INTO _grant (role, table_name, action) VALUES (?, ?, ?)",
				[]Value{value_string(stmt.role), value_string(stmt.table), value_string(action)},
			)
			sql_result_destroy(&dropped_4)
			if insert_err.kind != .None do return {}, insert_err
		}
	}
	return Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}, ERROR_NONE
}

// has_role reports whether the current identity holds a role (directly or
// through the '*' grant).
has_role :: proc(tx: ^Tx, role: string) -> (bool, Error) {
	if tx == nil do return false, ERROR_NONE
	if tx_table_probe(tx, ROLE_TABLE) == nil do return false, ERROR_NONE
	identity := identity_text(session_identity(tx_session(tx)))
	defer delete(identity)
	return roles_row_exists(
		tx,
		"SELECT 1 FROM _role WHERE role = ? AND (identity = ? OR identity = '*')",
		[]Value{value_string(role), value_string(identity)},
	)
}

// grants_active reports whether the database grants anything: until it does,
// every client may do everything, which keeps a database that never asked for
// roles as open as it was.
@(private)
grants_active :: proc(tx: ^Tx) -> bool {
	if !tx_system_table_exists(tx, GRANT_TABLE, &tx.grant_probe) do return false
	state := sync.atomic_load(&tx.store.grants_state)
	if state != 0 && !tx.grants_changed do return state == 2
	active := false
	result, err := sql_execute_in_tx_params(tx, "SELECT 1 FROM _grant LIMIT 1", nil)
	if err.kind == .None {
		active = len(result.rows) > 0
		sql_result_destroy(&result)
	}
	error_free(&err)
	// A transaction that changed the catalog answers for itself alone: its
	// rows are not committed, and a rollback would have left them cached.
	if !tx.grants_changed do sync.atomic_store(&tx.store.grants_state, active ? 2 : 1)
	return active
}

// permission_allows says whether the current identity may write to a table.
// Without a grant catalog every write is allowed, which keeps databases that
// never asked for roles exactly as open as before.
permission_allows :: proc(tx: ^Tx, table_name, action: string) -> (bool, Error) {
	return permission_allows_as(tx, table_name, action, tx != nil && client_untrusted(tx.store))
}

// permission_allows_as is permission_allows for a reader the caller names: a
// client (`untrusted`) or the host. A subscription a client made is checked as
// that client even while the host commits (DE-54).
permission_allows_as :: proc(tx: ^Tx, table_name, action: string, untrusted: bool) -> (bool, Error) {
	if tx == nil do return true, ERROR_NONE
	if len(table_name) == 0 || engine_table(table_name) do return true, ERROR_NONE
	// After SET ROLE the role's grants decide, the host's too, as in
	// PostgreSQL: a role holds what was granted to it and nothing else.
	if role := pg_current_role(tx_session(tx)); len(role) > 0 do return pg_role_allows(tx, role, table_name, action), ERROR_NONE
	// A PostgreSQL connection the server trusts is its superuser, who may do
	// everything (DE-107); the host's own writes keep asking the grants.
	if !untrusted && tx_session(tx).postgres do return true, ERROR_NONE
	if !grants_active(tx) do return true, ERROR_NONE
	// The host reads everything, as PostgreSQL's superuser does; its writes
	// keep asking the grants, as they always have.
	if action == "select" && !untrusted do return true, ERROR_NONE
	identity := identity_text(session_identity(tx_session(tx)))
	defer delete(identity)
	// A table's owner has every right on it, as in PostgreSQL.
	if untrusted && table_owned_by(tx, table_name, identity) do return true, ERROR_NONE
	result, err := sql_execute_in_tx_params(
		tx,
		`
		SELECT 1 FROM _grant g JOIN _role r ON r.role = g.role
		WHERE (g.table_name = ? OR g.table_name = '*')
		  AND (g.action = ? OR g.action = 'all' OR g.action = '*')
		  AND (r.identity = ? OR r.identity = '*')
		LIMIT 1`,
		[]Value{value_string(table_name), value_string(action), value_string(identity)},
	)
	if err.kind != .None do return false, err
	defer sql_result_destroy(&result)
	return len(result.rows) > 0, ERROR_NONE
}

// tx_check_permission is the write gate: the caller turns a refused action into
// a Permission_Denied error that names the table.
tx_check_permission :: proc(tx: ^Tx, table_name, action: string) -> Error {
	if tx != nil {
		if refusal := client_authority_check(tx.store, table_name); refusal.kind != .None do return refusal
	}
	allowed, err := permission_allows(tx, table_name, action)
	if err.kind != .None do return err
	if allowed do return ERROR_NONE
	return errf(.Permission_Denied, "the current identity may not %s %s", action, table_name)
}

// --- Table owners ------------------------------------------------------------
//
// A table a client creates is its own (`_owner`); a table without a row is the
// host's. Once the database protects anything, by granting or by a row policy
// on the table, a client may alter, rename, drop, index or put a trigger on
// only a table it owns, as in PostgreSQL. Before this any client could rename
// a table out of its policy, or put a trigger on it that copied every row the
// policy hid into a table of its own (AUDIT-14 Z-3, Z-4).

OWNER_SCHEMA_SQL :: `
	CREATE TABLE IF NOT EXISTS _owner (
		table_name TEXT PRIMARY KEY,
		identity TEXT NOT NULL
	)`

// owner_record makes the current identity the owner of a table it creates.
@(private)
owner_record :: proc(tx: ^Tx, table_name: string) -> Error {
	if !client_untrusted(tx.store) || len(table_name) == 0 || engine_table(table_name) do return ERROR_NONE
	identity := identity_text(session_identity(tx_session(tx)))
	defer delete(identity)
	catalog_scope()
	created, create_err := sql_execute_in_tx(tx, OWNER_SCHEMA_SQL)
	sql_result_destroy(&created)
	if create_err.kind != .None do return create_err
	result, err := sql_execute_in_tx_params(
		tx,
		"INSERT OR REPLACE INTO _owner (table_name, identity) VALUES (?, ?)",
		[]Value{value_string(table_name), value_string(identity)},
	)
	sql_result_destroy(&result)
	return err
}

// table_has_policy reports whether a row policy names the table.
@(private)
table_has_policy :: proc(tx: ^Tx, table_name: string) -> bool {
	if tx_table_probe(tx, POLICY_TABLE) == nil do return false
	found, err := roles_row_exists(tx, "SELECT 1 FROM _policy WHERE lower(table_name) = lower(?)", []Value{value_string(table_name)})
	error_free(&err)
	return found
}

// table_owned_by reports whether `identity` (as identity_text writes it) owns
// the table.
@(private)
table_owned_by :: proc(tx: ^Tx, table_name, identity: string) -> bool {
	if tx_table_probe(tx, OWNER_TABLE) == nil do return false
	found, err := roles_row_exists(
		tx,
		"SELECT 1 FROM _owner WHERE lower(table_name) = lower(?) AND identity = ?",
		[]Value{value_string(table_name), value_string(identity)},
	)
	error_free(&err)
	return found
}

// tx_check_ddl is the gate of a client's DDL on an existing table: it answers
// nothing for the host, for a table that does not exist, and while the
// database protects nothing; otherwise only the table's owner passes.
tx_check_ddl :: proc(tx: ^Tx, table_name, what: string) -> Error {
	if tx == nil || !client_untrusted(tx.store) do return ERROR_NONE
	if len(table_name) == 0 || engine_table(table_name) do return ERROR_NONE
	if tx_table_probe(tx, table_name) == nil do return ERROR_NONE
	if !grants_active(tx) && !table_has_policy(tx, table_name) do return ERROR_NONE
	identity := identity_text(session_identity(tx_session(tx)))
	defer delete(identity)
	if table_owned_by(tx, table_name, identity) do return ERROR_NONE
	return errf(.Permission_Denied, "only the owner of %s may %s it", table_name, what)
}
