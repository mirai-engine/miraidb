package engine

import "core:strings"

// PostgreSQL's access statements over the engine's grants and policies
// (DE-107, decided 2026-12-16: PostgreSQL's syntax; only a superuser or the
// table's owner creates roles and policies).
//
// The superuser is the host: the embedder, or a server's client when the
// server runs with --allow-host. A client the server does not trust may grant
// and revoke on a table it owns, and create, alter and drop the policies of
// one, as an owner does in PostgreSQL; roles, memberships and default
// privileges are the superuser's.
//
//   roles        `_role` rows: (r, '') says the role exists, (g, 'role:r')
//                that r is a member of g, (g, <identity>) that a caller is;
//                attributes (LOGIN, SUPERUSER...) in `_pg_object` (kind
//                role). A PASSWORD is read and kept nowhere: the wire proves
//                the server's password, and logging in as a role is Fase 6.
//   grants       `_grant` rows, one per role, table and privilege. A column
//                privilege, `select(a)`, grants nothing on the table.
//   SET ROLE r   the session's checks are r's, the host's too, as in
//                PostgreSQL; a client may take only a role its identity holds.
//   policies     `_policy` rows. Over the wire a policy is PostgreSQL's: it
//                binds its roles (pg_role_in) and leaves the table's owner and
//                the superuser out unless FORCE (pg_policy_exempt); its FOR
//                picks USING or WITH CHECK. Unlike PostgreSQL a policy holds
//                as soon as it exists, row level security enabled or not.

PG_ROLE_PREFIX :: "role:"

// pg_current_role is the role SET ROLE took, or "".
pg_current_role :: proc(session: ^Session) -> string {
	// Read in place: every read of a table asks this, and most sessions keep
	// no variable at all.
	if session == nil || session.variables == nil do return ""
	value, found := session.variables["role"]
	if !found || value.kind != .String || strings.equal_fold(value.s, "none") do return ""
	return value.s
}

// pg_superuser is the host with no SET ROLE in force.
@(private)
pg_superuser :: proc(tx: ^Tx) -> bool {
	return !client_untrusted(tx.store) && len(pg_current_role(tx_session(tx))) == 0
}

// pg_may_administer is the superuser, or a client that owns the table.
@(private)
pg_may_administer :: proc(tx: ^Tx, table: string) -> bool {
	if pg_superuser(tx) do return true
	if len(table) == 0 || len(pg_current_role(tx_session(tx))) > 0 do return false
	identity := identity_text(session_identity(tx_session(tx)))
	defer delete(identity)
	return table_owned_by(tx, table, identity)
}

// pg_access_ensure makes the catalogs the access statements write, as the
// engine's own statements: a client that may write a row there (its own
// table's grant) may not create the table itself. The scope ends with this
// procedure, so it widens nothing the caller decides after.
@(private)
pg_access_ensure :: proc(tx: ^Tx, roles_only := false) -> Error {
	catalog_scope()
	if err := roles_ensure_tables(tx); err.kind != .None do return err
	if roles_only do return ERROR_NONE
	if err := policies_ensure_table(tx); err.kind != .None do return err
	return pg_objects_ensure(tx)
}

@(private)
pg_access_refusal :: proc(what: string) -> Error {
	return errf(.Permission_Denied, "permission denied: %s needs a superuser or the table's owner", what)
}

@(private)
pg_access_rows :: proc(tx: ^Tx, sql: string, params: []Value) -> (int, Error) {
	result, err := pg_quiet_execute(tx, sql, params)
	if err.kind != .None do return 0, err
	defer sql_result_destroy(&result)
	return len(result.rows), ERROR_NONE
}

// pg_role_exists says a role was created (or is one the engine's own GRANT
// names, which also live in `_role`).
pg_role_exists :: proc(tx: ^Tx, role: string) -> bool {
	if strings.equal_fold(role, "public") do return true
	if tx_table_probe(tx, ROLE_TABLE) == nil do return false
	n, err := pg_access_rows(tx, "SELECT 1 FROM _role WHERE role = ? LIMIT 1", []Value{value_string(role)})
	if err.kind != .None {
		error_free(&err)
		return false
	}
	return n > 0
}

// pg_role_member says `member` is `role` or holds it through memberships, up
// to a depth that ends any cycle.
pg_role_member :: proc(tx: ^Tx, member, role: string) -> bool {
	if strings.equal_fold(member, role) || strings.equal_fold(role, "public") do return true
	if tx_table_probe(tx, ROLE_TABLE) == nil do return false
	frontier := make([dynamic]string, 0, 4, context.temp_allocator)
	append(&frontier, member)
	for _ in 0 ..< 8 {
		next := make([dynamic]string, 0, 4, context.temp_allocator)
		for name in frontier {
			result, err := pg_quiet_execute(tx, "SELECT role FROM _role WHERE identity = ?", []Value{value_string(strings.concatenate({PG_ROLE_PREFIX, name}, context.temp_allocator))})
			if err.kind != .None {
				error_free(&err)
				continue
			}
			for row in result.rows {
				granted := strings.clone(value_to_text(row[0]), context.temp_allocator)
				if strings.equal_fold(granted, role) {
					sql_result_destroy(&result)
					return true
				}
				append(&next, granted)
			}
			sql_result_destroy(&result)
		}
		if len(next) == 0 do return false
		frontier = next
	}
	return false
}

// pg_role_allows answers whether a role may do `action` on a table: a grant
// to it, to a role it holds, or to PUBLIC.
pg_role_allows :: proc(tx: ^Tx, role, table, action: string) -> bool {
	if tx_table_probe(tx, GRANT_TABLE) == nil do return false
	result, err := pg_quiet_execute(tx, "SELECT role FROM _grant WHERE (table_name = ? OR table_name = '*') AND (action = ? OR action = 'all' OR action = '*')", []Value{value_string(table), value_string(strings.to_lower(action, context.temp_allocator))})
	if err.kind != .None {
		error_free(&err)
		return false
	}
	defer sql_result_destroy(&result)
	for row in result.rows {
		if pg_role_member(tx, role, value_to_text(row[0])) do return true
	}
	return false
}

// pg_role_take_check says whether the running client may take the role `name`
// as its current role: the role exists, and a client the server does not trust
// takes only one its identity holds; the superuser takes any. The session
// variable `role` decides grants and policies, so every way of writing it asks
// here: SET ROLE, SET LOCAL ROLE, SET role = ... and set_config('role', ...)
// (DE-123). Dropping a role (NONE) needs no check.
pg_role_take_check :: proc(tx: ^Tx, name: string) -> Error {
	if name == "none" do return ERROR_NONE
	if !pg_role_exists(tx, name) do return errf(.Invalid_Argument, "role \"%s\" does not exist", name)
	if !client_untrusted(tx.store) do return ERROR_NONE
	identity := identity_text(session_identity(tx_session(tx)))
	defer delete(identity)
	holds, err := pg_access_rows(tx, "SELECT 1 FROM _role WHERE role = ? AND (identity = ? OR identity = '*')", []Value{value_string(name), value_string(identity)})
	if err.kind != .None do return err
	if holds == 0 do return errf(.Permission_Denied, "permission denied to set role \"%s\"", name)
	return ERROR_NONE
}

sql_exec_pg_access :: proc(tx: ^Tx, def: ^Pg_Object_Def) -> (Sql_Result, Error) {
	// No catalog_scope here: inside one every caller looks trusted, and who
	// may do what is decided below. The writes go through pg_quiet_run,
	// which opens its own around each one.
	ack := Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}
	#partial switch def.kind {
	case .Role:
		if !pg_superuser(tx) do return {}, errf(.Permission_Denied, "permission denied to %s role", def.op)
		if err := pg_access_ensure(tx); err.kind != .None do return {}, err
		if err := pg_access_ensure(tx); err.kind != .None do return {}, err
		tx.grants_changed = true
		switch def.op {
		case "create":
			if pg_role_exists(tx, def.name) do return {}, errf(.Table_Exists, "role \"%s\" already exists", def.name)
			if err := pg_quiet_run(tx, "INSERT INTO _role (role, identity) VALUES (?, '')", []Value{value_string(def.name)}); err.kind != .None do return {}, err
			if err := pg_role_attributes(tx, def); err.kind != .None do return {}, err
		case "alter":
			if !pg_role_exists(tx, def.name) do return {}, errf(.Invalid_Argument, "role \"%s\" does not exist", def.name)
			if err := pg_role_attributes(tx, def); err.kind != .None do return {}, err
		case "drop":
			for role in def.roles {
				if !pg_role_exists(tx, role) {
					if def.if_not_exists do continue
					return {}, errf(.Invalid_Argument, "role \"%s\" does not exist", role)
				}
				member := strings.concatenate({PG_ROLE_PREFIX, role}, context.temp_allocator)
				if err := pg_quiet_run(tx, "DELETE FROM _role WHERE role = ? OR identity = ?", []Value{value_string(role), value_string(member)}); err.kind != .None do return {}, err
				if err := pg_quiet_run(tx, "DELETE FROM _grant WHERE role = ?", []Value{value_string(role)}); err.kind != .None do return {}, err
				if err := pg_quiet_run(tx, "DELETE FROM _pg_object WHERE kind = 'role' AND name = ?", []Value{value_string(role)}); err.kind != .None do return {}, err
			}
		}
	case .Grant:
		return pg_exec_grant(tx, def)
	case .Policy:
		return pg_exec_policy(tx, def)
	case .Row_Security:
		if _, table_err := tx_table(tx, def.table); table_err.kind != .None do return {}, table_err
		if !pg_may_administer(tx, def.table) do return {}, pg_access_refusal("ALTER TABLE ... ROW LEVEL SECURITY")
		if err := pg_access_ensure(tx); err.kind != .None do return {}, err
		key := strings.to_lower(def.table, context.temp_allocator)
		enabled, forced := pg_row_security(tx, key)
		switch def.op {
		case "enable":
			enabled = true
		case "disable":
			enabled = false
		case "force":
			forced = true
		case "no force":
			forced = false
		}
		if err := pg_quiet_run(tx, "DELETE FROM _pg_object WHERE kind = 'rls' AND name = ?", []Value{value_string(key)}); err.kind != .None do return {}, err
		state := strings.concatenate({enabled ? "enabled" : "", forced ? " forced" : ""}, context.temp_allocator)
		if err := pg_quiet_run(tx, "INSERT INTO _pg_object (kind, name, params) VALUES ('rls', ?, ?)", []Value{value_string(key), value_string(state)}); err.kind != .None do return {}, err
	case .Set_Role:
		session := tx_session(tx)
		// A session's variables live as long as it does, in the store's memory.
		context.allocator = tx.store.alloc
		if def.op == "reset" || def.name == "none" {
			if err := session_set_variable(session, "role", value_string("none")); err.kind != .None do return {}, err
			return ack, ERROR_NONE
		}
		if err := pg_role_take_check(tx, def.name); err.kind != .None do return {}, err
		// SET LOCAL ROLE lasts to the end of its transaction, as SET LOCAL does.
		if def.op == "local" do session_local_save(session, tx, "role")
		if err := session_set_variable(session, "role", value_string(def.name)); err.kind != .None do return {}, err
	}
	return ack, ERROR_NONE
}

// pg_role_attributes keeps a role's attributes and the memberships IN ROLE and
// ROLE name.
@(private)
pg_role_attributes :: proc(tx: ^Tx, def: ^Pg_Object_Def) -> Error {
	plain := make([dynamic]string, 0, len(def.attrs), context.temp_allocator)
	for attr in def.attrs {
		switch {
		case strings.has_prefix(attr, "member of "):
			if err := pg_quiet_run(tx, "INSERT INTO _role (role, identity) VALUES (?, ?)", []Value{value_string(attr[len("member of "):]), value_string(strings.concatenate({PG_ROLE_PREFIX, def.name}, context.temp_allocator))}); err.kind != .None do return err
		case strings.has_prefix(attr, "has member "):
			if err := pg_quiet_run(tx, "INSERT INTO _role (role, identity) VALUES (?, ?)", []Value{value_string(def.name), value_string(strings.concatenate({PG_ROLE_PREFIX, attr[len("has member "):]}, context.temp_allocator))}); err.kind != .None do return err
		case:
			append(&plain, attr)
		}
	}
	if err := pg_quiet_run(tx, "DELETE FROM _pg_object WHERE kind = 'role' AND name = ?", []Value{value_string(def.name)}); err.kind != .None do return err
	return pg_quiet_run(tx, "INSERT INTO _pg_object (kind, name, params) VALUES ('role', ?, ?)", []Value{value_string(def.name), value_string(strings.join(plain[:], " ", context.temp_allocator))})
}

// pg_row_security answers ENABLE and FORCE ROW LEVEL SECURITY of a table.
pg_row_security :: proc(tx: ^Tx, table: string) -> (enabled: bool, forced: bool) {
	row, found := pg_object_row(tx, "rls", table)
	if !found do return
	return strings.contains(row[0], "enabled"), strings.contains(row[0], "forced")
}

@(private)
pg_exec_grant :: proc(tx: ^Tx, def: ^Pg_Object_Def) -> (Sql_Result, Error) {
	ack := Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}
	if err := pg_access_ensure(tx, roles_only = true); err.kind != .None do return {}, err
	tx.grants_changed = true
	// PostgreSQL names only roles that exist; the engine's own GRANT made a
	// role by naming it, and keeps doing so outside a PostgreSQL connection.
	if tx_session(tx).postgres {
		for role in def.roles {
			if !pg_role_exists(tx, role) do return {}, errf(.Invalid_Argument, "role \"%s\" does not exist", role)
		}
	}
	revoke := def.op == "revoke"
	// Roles to roles: membership, the superuser's.
	if len(def.targets) == 0 && !def.all_tables {
		if !pg_superuser(tx) do return {}, errf(.Permission_Denied, "permission denied to grant role")
		for granted in def.privileges {
			if !pg_role_exists(tx, granted) do return {}, errf(.Invalid_Argument, "role \"%s\" does not exist", granted)
			for member in def.roles {
				key := strings.concatenate({PG_ROLE_PREFIX, member}, context.temp_allocator)
				if err := pg_quiet_run(tx, "DELETE FROM _role WHERE role = ? AND identity = ?", []Value{value_string(granted), value_string(key)}); err.kind != .None do return {}, err
				if !revoke {
					if err := pg_quiet_run(tx, "INSERT INTO _role (role, identity) VALUES (?, ?)", []Value{value_string(granted), value_string(key)}); err.kind != .None do return {}, err
				}
			}
		}
		return ack, ERROR_NONE
	}
	// ALTER DEFAULT PRIVILEGES: kept, and given to each table created after.
	if def.defaults {
		if !pg_superuser(tx) do return {}, errf(.Permission_Denied, "permission denied to alter default privileges")
		if err := pg_access_ensure(tx); err.kind != .None do return {}, err
		for role in def.roles {
			for privilege in def.privileges {
				key := strings.concatenate({role, " ", privilege}, context.temp_allocator)
				if err := pg_quiet_run(tx, "DELETE FROM _pg_object WHERE kind = 'default grant' AND name = ?", []Value{value_string(key)}); err.kind != .None do return {}, err
				if revoke do continue
				if err := pg_quiet_run(tx, "INSERT INTO _pg_object (kind, name, params, returns) VALUES ('default grant', ?, ?, ?)", []Value{value_string(key), value_string(role), value_string(privilege)}); err.kind != .None do return {}, err
			}
		}
		return ack, ERROR_NONE
	}
	tables := def.targets
	if def.all_tables {
		// Every table there is now, as PostgreSQL's ALL TABLES IN SCHEMA; each
		// is checked below, so an owner of them all may grant on them all.
		names := make([dynamic]string, 0, 8, context.temp_allocator)
		for name in tx_table_names(tx, context.temp_allocator) do if !engine_table(name) do append(&names, name)
		tables = names[:]
	}
	for table in tables {
		if _, table_err := tx_table(tx, table); table_err.kind != .None do return {}, table_err
		if !pg_may_administer(tx, table) do return {}, pg_access_refusal(revoke ? "REVOKE" : "GRANT")
		for privilege in def.privileges {
			action := privilege == "all" ? "all" : privilege
			for role in def.roles {
				params := []Value{value_string(role), value_string(table), value_string(action)}
				if err := pg_quiet_run(tx, "DELETE FROM _grant WHERE role = ? AND table_name = ? AND action = ?", params); err.kind != .None do return {}, err
				if revoke && action == "all" {
					if err := pg_quiet_run(tx, "DELETE FROM _grant WHERE role = ? AND table_name = ?", params[:2]); err.kind != .None do return {}, err
				}
				if revoke do continue
				if err := pg_quiet_run(tx, "INSERT INTO _grant (role, table_name, action) VALUES (?, ?, ?)", params); err.kind != .None do return {}, err
			}
		}
	}
	return ack, ERROR_NONE
}

// pg_default_grants_apply gives a table just created the privileges ALTER
// DEFAULT PRIVILEGES named.
pg_default_grants_apply :: proc(tx: ^Tx, table: string) -> Error {
	if tx_table_probe(tx, PG_OBJECT_TABLE) == nil do return ERROR_NONE
	result, err := pg_quiet_execute(tx, "SELECT params, returns FROM _pg_object WHERE kind = 'default grant'", nil)
	if err.kind != .None do return err
	defer sql_result_destroy(&result)
	if len(result.rows) == 0 do return ERROR_NONE
	catalog_scope()
	if ensure_err := pg_access_ensure(tx, roles_only = true); ensure_err.kind != .None do return ensure_err
	tx.grants_changed = true
	for row in result.rows {
		if insert_err := pg_quiet_run(tx, "INSERT INTO _grant (role, table_name, action) VALUES (?, ?, ?)", []Value{row[0], value_string(table), row[1]}); insert_err.kind != .None do return insert_err
	}
	return ERROR_NONE
}

@(private)
pg_exec_policy :: proc(tx: ^Tx, def: ^Pg_Object_Def) -> (Sql_Result, Error) {
	ack := Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}
	if _, table_err := tx_table(tx, def.table); table_err.kind != .None do return {}, table_err
	if !pg_may_administer(tx, def.table) do return {}, pg_access_refusal(strings.concatenate({strings.to_upper(def.op, context.temp_allocator), " POLICY"}, context.temp_allocator))
	if err := pg_access_ensure(tx); err.kind != .None do return {}, err
	if err := pg_access_ensure(tx); err.kind != .None do return {}, err
	existing, find_err := pg_quiet_execute(tx, "SELECT table_name, using_sql, check_sql FROM _policy WHERE name = ?", []Value{value_string(def.name)})
	if find_err.kind != .None do return {}, find_err
	defer sql_result_destroy(&existing)
	found := len(existing.rows) > 0 && strings.equal_fold(value_to_text(existing.rows[0][0]), def.table)
	switch def.op {
	case "drop":
		if !found {
			if def.if_not_exists do return ack, ERROR_NONE
			return {}, errf(.Invalid_Argument, "policy \"%s\" for table \"%s\" does not exist", def.name, def.table)
		}
		if err := pg_quiet_run(tx, "DELETE FROM _policy WHERE name = ?", []Value{value_string(def.name)}); err.kind != .None do return {}, err
		if err := pg_quiet_run(tx, "DELETE FROM _pg_object WHERE kind = 'policy' AND name = ?", []Value{value_string(def.name)}); err.kind != .None do return {}, err
		return ack, ERROR_NONE
	case "create":
		if len(existing.rows) > 0 do return {}, errf(.Table_Exists, "policy \"%s\" for table \"%s\" already exists", def.name, def.table)
		if len(def.using_sql) == 0 && len(def.check_sql) == 0 do return {}, errf(.Sql_Syntax, "a policy needs USING, WITH CHECK or both")
	case "alter":
		if !found do return {}, errf(.Invalid_Argument, "policy \"%s\" for table \"%s\" does not exist", def.name, def.table)
	}
	for text in ([]string{def.using_sql, def.check_sql}) {
		if len(text) > 0 {
			if validate_err := policy_validate(tx, def.table, text); validate_err.kind != .None do return {}, validate_err
		}
	}
	using_sql, check_sql := def.using_sql, def.check_sql
	cmd, roles := def.cmd, def.roles
	if def.op == "alter" {
		// What ALTER POLICY leaves out stays as it was.
		if kept, has := pg_object_row(tx, "policy", def.name); has {
			cmd = kept[1]
			if len(roles) == 0 && len(kept[0]) > 0 do roles = strings.split(kept[0], ",", context.temp_allocator)
			if len(using_sql) == 0 do using_sql = kept[3]
			if len(check_sql) == 0 do check_sql = kept[2]
		}
	}
	postgres := tx_session(tx).postgres
	stored_using, stored_check := using_sql, check_sql
	if postgres {
		// PostgreSQL's rules: FOR picks the clause, ALL and UPDATE check with
		// USING when there is no WITH CHECK, and the policy binds its roles.
		switch cmd {
		case "select", "delete":
			stored_check = ""
		case "insert":
			stored_using = ""
		case:
			if len(stored_check) == 0 do stored_check = stored_using
		}
		stored_using = pg_policy_wrap(def.table, roles, stored_using)
		stored_check = pg_policy_wrap(def.table, roles, stored_check)
	}
	if err := pg_quiet_run(tx, "DELETE FROM _policy WHERE name = ?", []Value{value_string(def.name)}); err.kind != .None do return {}, err
	if err := pg_quiet_run(tx, "INSERT INTO _policy (name, table_name, using_sql, check_sql) VALUES (?, ?, ?, ?)", []Value{value_string(def.name), value_string(def.table), value_string(stored_using), value_string(stored_check)}); err.kind != .None do return {}, err
	if err := pg_quiet_run(tx, "DELETE FROM _pg_object WHERE kind = 'policy' AND name = ?", []Value{value_string(def.name)}); err.kind != .None do return {}, err
	if err := pg_quiet_run(tx, "INSERT INTO _pg_object (kind, name, params, returns, language, body) VALUES ('policy', ?, ?, ?, ?, ?)", []Value{value_string(def.name), value_string(strings.join(roles, ",", context.temp_allocator)), value_string(cmd), value_string(check_sql), value_string(using_sql)}); err.kind != .None do return {}, err
	return ack, ERROR_NONE
}

// pg_policy_wrap is a policy's clause as PostgreSQL applies it: the table's
// owner and the superuser pass (unless FORCE), a role the policy does not
// name does not, and a named one passes when the clause does.
@(private)
pg_policy_wrap :: proc(table: string, roles: []string, clause: string) -> string {
	if len(clause) == 0 do return ""
	quoted, _ := strings.replace_all(table, "'", "''", context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "pg_policy_exempt('")
	strings.write_string(&b, quoted)
	strings.write_string(&b, "') OR (")
	public := len(roles) == 0
	for role in roles do public ||= strings.equal_fold(role, "public")
	if !public {
		names, _ := strings.replace_all(strings.join(roles, ",", context.temp_allocator), "'", "''", context.temp_allocator)
		strings.write_string(&b, "pg_role_in('")
		strings.write_string(&b, names)
		strings.write_string(&b, "') AND ")
	}
	strings.write_string(&b, "(")
	strings.write_string(&b, clause)
	strings.write_string(&b, "))")
	return strings.to_string(b)
}

// pg_access_call answers the access functions a statement calls.
pg_access_call :: proc(ctx: ^Eval_Ctx, name: string, args: []Value) -> (Value, bool, Error) {
	tx := ctx.tx
	if tx == nil do return {}, false, ERROR_NONE
	session := tx_session(tx)
	switch name {
	case "pg_policy_exempt":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "pg_policy_exempt() takes a table")
		if len(pg_current_role(session)) > 0 do return value_bool(false), true, ERROR_NONE
		if !client_untrusted(tx.store) do return value_bool(true), true, ERROR_NONE
		table := value_to_text(args[0])
		if _, forced := pg_row_security(tx, strings.to_lower(table, context.temp_allocator)); forced do return value_bool(false), true, ERROR_NONE
		identity := identity_text(session_identity(session))
		defer delete(identity)
		return value_bool(table_owned_by(tx, table, identity)), true, ERROR_NONE
	case "pg_role_in":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "pg_role_in() takes roles")
		current := pg_current_role(session)
		for role in strings.split(value_to_text(args[0]), ",", context.temp_allocator) {
			if len(current) > 0 {
				if pg_role_member(tx, current, role) do return value_bool(true), true, ERROR_NONE
			} else if holds, err := has_role(tx, role); err.kind == .None && holds {
				return value_bool(true), true, ERROR_NONE
			} else if err.kind != .None {
				error_free(&err)
			}
		}
		return value_bool(false), true, ERROR_NONE
	case "pg_has_role":
		if len(args) < 2 || len(args) > 3 do return {}, true, errf(.Invalid_Argument, "pg_has_role() takes a role, a role and a mode")
		member, role := strings.to_lower(value_to_text(args[0]), context.temp_allocator), strings.to_lower(value_to_text(args[1]), context.temp_allocator)
		if len(args) == 2 {
			member, role = pg_current_role(session), strings.to_lower(value_to_text(args[0]), context.temp_allocator)
		}
		return value_bool(pg_role_member(tx, member, role)), true, ERROR_NONE
	case "has_table_privilege":
		// has_table_privilege([role,] table, privilege): a role created here is
		// asked its grants; otherwise the caller's own rights.
		if len(args) == 3 && pg_role_exists(tx, value_to_text(args[0])) {
			role := strings.to_lower(value_to_text(args[0]), context.temp_allocator)
			table := strings.trim_prefix(value_to_text(args[1]), "public.")
			allowed := true
			for privilege in strings.split(value_to_text(args[2]), ",", context.temp_allocator) {
				allowed &&= pg_role_allows(tx, role, table, strings.trim_space(privilege))
			}
			return value_bool(allowed), true, ERROR_NONE
		}
		if len(args) == 2 {
			table := strings.trim_prefix(value_to_text(args[0]), "public.")
			allowed := true
			for privilege in strings.split(value_to_text(args[1]), ",", context.temp_allocator) {
				ok, err := permission_allows(tx, table, strings.to_lower(strings.trim_space(privilege), context.temp_allocator))
				if err.kind != .None do return {}, true, err
				allowed &&= ok
			}
			return value_bool(allowed), true, ERROR_NONE
		}
		return value_bool(true), true, ERROR_NONE
	}
	return {}, false, ERROR_NONE
}
