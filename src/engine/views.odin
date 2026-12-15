package engine

import "core:mem"
import "core:strings"

// Views are stored, not compiled: `CREATE VIEW` writes the body SQL into the
// internal `_view` table, so the commit log, snapshots and replay need no new
// record type. Reading a view runs its SELECT in the same transaction and
// materializes the result into a temporary table, which then behaves like any
// other source.
//
// Limitations: views are read-only, they cannot take parameters, and they
// materialize once per reference (the planner does not push predicates into
// them).

VIEW_TABLE :: "_view"
// VIEW_MAX_DEPTH bounds views that read views. It was 8, which a schema of
// layered views passes (AUDIT-16): the stack guard (stack_guard.odin) stops a
// nesting the thread cannot hold before this count does.
VIEW_MAX_DEPTH :: 100
VIEW_SCHEMA_SQL :: "CREATE TABLE IF NOT EXISTS _view (name TEXT PRIMARY KEY, sql TEXT NOT NULL)"

sql_exec_create_view :: proc(tx: ^Tx, stmt: Create_View_Stmt) -> (Sql_Result, Error) {
	// A view named like the grants would be read as them.
	if refusal := client_authority_check(tx.store, stmt.name); refusal.kind != .None do return {}, refusal
	if len(stmt.sql) == 0 {
		return {}, errf(.Sql_Syntax, "a view needs a SELECT body")
	}
	if err := views_ensure_table(tx); err.kind != .None do return {}, err
	params := []Value{value_string(stmt.name)}
	existing, check_err := sql_execute_in_tx_params(tx, "SELECT 1 FROM _view WHERE name = ?", params)
	if check_err.kind != .None do return {}, check_err
	exists := len(existing.rows) > 0
	sql_result_destroy(&existing)
	if exists {
		if stmt.if_not_exists do return Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}, ERROR_NONE
		if !stmt.or_replace do return {}, errf(.Table_Exists, "view %s already exists", stmt.name)
		update, update_err := catalog_sql(
			tx,
			"UPDATE _view SET sql = ? WHERE name = ?",
			[]Value{value_string(stmt.sql), value_string(stmt.name)},
		)
		if update_err.kind != .None do return {}, update_err
		sql_result_destroy(&update)
		return Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}, ERROR_NONE
	}
	insert_params := []Value{value_string(stmt.name), value_string(stmt.sql)}
	discarded_28, insert_err := catalog_sql(
		tx,
		"INSERT INTO _view (name, sql) VALUES (?, ?)",
		insert_params,
	)
	sql_result_destroy(&discarded_28)
	if insert_err.kind != .None do return {}, insert_err
	return Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}, ERROR_NONE
}

sql_exec_drop_view :: proc(tx: ^Tx, stmt: Drop_View_Stmt) -> (Sql_Result, Error) {
	if _, err := tx_table(tx, VIEW_TABLE); err.kind != .None {
		error_free(&err)
		if stmt.if_exists do return Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}, ERROR_NONE
		return {}, errf(.Table_Not_Found, "view %s does not exist", stmt.name)
	}
	params := []Value{value_string(stmt.name)}
	result, delete_err := catalog_sql(tx, "DELETE FROM _view WHERE name = ?", params)
	if delete_err.kind != .None do return {}, delete_err
	affected := result.affected
	sql_result_destroy(&result)
	if affected == 0 && !stmt.if_exists {
		return {}, errf(.Table_Not_Found, "view %s does not exist", stmt.name)
	}
	// The view's INSTEAD OF triggers go with it.
	if affected > 0 {
		if drop_err := triggers_drop_on(tx, stmt.name); drop_err.kind != .None do return {}, drop_err
	}
	return Sql_Result{kind = .Ack, affected = affected, commit_seq = tx.store.commit_seq}, ERROR_NONE
}

@(private)
views_ensure_table :: proc(tx: ^Tx) -> Error {
	catalog_scope()
	if _, err := tx_table(tx, VIEW_TABLE); err.kind == .None {
		return ERROR_NONE
	} else {
		error_free(&err)
	}
	result, create_err := sql_execute_in_tx(tx, VIEW_SCHEMA_SQL)
	if create_err.kind != .None do return create_err
	sql_result_destroy(&result)
	return ERROR_NONE
}

// view_names lists the defined views, sorted.
view_names :: proc(tx: ^Tx, alloc: mem.Allocator) -> ([]string, Error) {
	rows := make([dynamic]Row)
	defer delete(rows)
	if collect_err := tx_collect(tx, VIEW_TABLE, &rows); collect_err.kind != .None {
		if collect_err.kind == .Table_Not_Found {
			error_free(&collect_err)
			return nil, ERROR_NONE
		}
		return nil, collect_err
	}
	names := make([dynamic]string, 0, len(rows), alloc)
	for row in rows do append(&names, row.values[0].s)
	slice_sort_strings(names[:])
	return names[:], ERROR_NONE
}

@(private)
view_sql :: proc(tx: ^Tx, name: string) -> (string, bool) {
	// Every statement asks this, and a database without views has no `_view` table,
	// so the miss is the normal answer: probe it rather than read a table that is
	// not there (which builds an error message nobody keeps).
	if tx_table_probe(tx, VIEW_TABLE) == nil do return "", false
	rows := make([dynamic]Row)
	defer delete(rows)
	if collect_err := tx_collect(tx, VIEW_TABLE, &rows); collect_err.kind != .None {
		error_free(&collect_err)
		return "", false
	}
	for row in rows {
		if row.values[0].kind == .String && row.values[0].s == name {
			if row.values[1].kind == .String do return row.values[1].s, true
			return "", false
		}
	}
	return "", false
}

// tx_source_table resolves a FROM or JOIN name. A real table wins; a view is
// materialized into a temporary table owned by the transaction.
tx_source_table :: proc(
	tx: ^Tx,
	name: string,
	args: []Value,
	schema: string = "",
) -> (table: ^Table, is_view: bool, err: Error) {
	// A statement writing an attached database reads the connection's other
	// databases through the transaction it writes for.
	if parent_table, handled, parent_err := tx_parent_source(tx, name, args, schema); handled {
		return parent_table, true, parent_err
	}
	if len(schema) > 0 && strings.equal_fold(schema, tx.attach_name) do return tx_source_table(tx, name, args)
	// PostgreSQL's catalog relations are built from the live schema
	// (pg_catalog.odin), like a view.
	if len(schema) == 0 && pg_relation_known(name) {
		materialized, catalog_err := tx_materialize_pg_relation(tx, name)
		return materialized, true, catalog_err
	}
	if strings.equal_fold(schema, "main") {
		return tx_source_table(tx, name, args)
	}
	if strings.equal_fold(schema, "temp") {
		// temp's catalog is sqlite_temp_schema; its tables share the
		// connection's names.
		if is_schema, _ := sqlite_schema_name(name); is_schema do return tx_source_table(tx, "sqlite_temp_schema", args)
		return tx_source_table(tx, name, args)
	}
	if len(schema) > 0 {
		// `schema.table` names an attached database: the table is copied
		// under its lock (or read through the transaction that writes it) and
		// scanned like a view.
		materialized, attach_err := tx_materialize_attached(tx, schema, name)
		return materialized, true, attach_err
	}
	// Table-valued functions materialize into a temporary table, so the rest of
	// the executor sees an ordinary (view-like) relation.
	if is_json_table_function(name) {
		materialized, json_err := tx_materialize_json_table(tx, name, args)
		return materialized, true, json_err
	}
	if is_pragma_function(name) && tx_table_probe(tx, name) == nil {
		materialized, pragma_err := tx_materialize_pragma(tx, name, args)
		return materialized, true, pragma_err
	}
	resolved, table_err := tx_table(tx, name)
	if table_err.kind == .None {
		if len(args) > 0 {
			return nil, false, errf(.Sql_Unsupported, "table %s does not take parameters", name)
		}
		// Once the database grants anything, reading a table takes SELECT, as
		// writing it takes its action: GRANT SELECT was accepted and never
		// asked (AUDIT-14 Z-5). Every read of a table comes through here: a
		// FROM, a subquery, a view's tables, a subscription.
		allowed, allow_err := permission_allows(tx, name, "select")
		if allow_err.kind != .None do return nil, false, allow_err
		if !allowed do return nil, false, errf(.Permission_Denied, "the current identity may not select %s", name)
		return resolved, false, ERROR_NONE
	}
	if table_err.kind != .Table_Not_Found do return nil, false, table_err
	// A table a program's module serves is read like a view.
	if vtab, is_vtab, vtab_err := vtab_find(tx, name); vtab_err.kind != .None || is_vtab {
		error_drop(table_err)
		if vtab_err.kind != .None do return nil, false, vtab_err
		materialized, materialize_err := vtab_materialize(tx, vtab, args)
		return materialized, true, materialize_err
	}
	sql, found := view_sql(tx, name)
	if !found {
		// SQLite's table of AUTOINCREMENT counters, once a table counts.
		if strings.equal_fold(name, "sqlite_sequence") && sqlite_sequence_exists(tx) {
			error_drop(table_err)
			materialized, sequence_err := tx_materialize_sqlite_sequence(tx, name)
			return materialized, true, sequence_err
		}
		// SQLite looks for a name without a schema in main, temp and then
		// each attached database, in the order they are listed (DE-23).
		if attached_schema, attached := attached_with_table(tx, name); attached {
			error_drop(table_err)
			materialized, attach_err := tx_materialize_attached(tx, attached_schema, name)
			return materialized, true, attach_err
		}
		// PostgreSQL finds pg_catalog's relations before any other schema's,
		// so `pg_type` without its schema is the catalog's when no table of
		// that name exists. Not through the SQLite face, whose names are
		// SQLite's.
		if relation, is_catalog := pg_unqualified_relation(tx, name); is_catalog {
			error_drop(table_err)
			materialized, catalog_err := tx_materialize_pg_relation(tx, relation)
			return materialized, true, catalog_err
		}
		// SQLite's catalog is read like a view (sqlite_schema.odin).
		if is_schema, temp := sqlite_schema_name(name); is_schema {
			error_drop(table_err)
			if len(args) > 0 {
				return nil, false, errf(.Sql_Unsupported, "table %s does not take parameters", name)
			}
			materialized, schema_err := tx_materialize_sqlite_schema(tx, name, temp)
			return materialized, true, schema_err
		}
		return nil, false, table_err
	}
	error_drop(table_err)
	materialized, view_err := tx_materialize_view(tx, name, sql, args)
	return materialized, true, view_err
}

// view_args evaluates the parameters of one view reference. They are constants
// with respect to the outer row, so no sources are bound — except for a lateral
// table function, which passes the sources bound so far.
view_args :: proc(
	tx: ^Tx,
	ref: Table_Ref,
	params: []Value,
	sources: []Source = nil,
) -> ([]Value, Error) {
	if len(ref.args) == 0 do return nil, ERROR_NONE
	// A correlated subquery's arguments may read the row of the query around it.
	ctx := eval_context(Eval_Ctx{tx = tx, params = params, sources = sources, outer = tx.outer})
	// The values live as long as the statement's transaction: the reference
	// they are for is read within it.
	out := make([]Value, len(ref.args), tx.alloc)
	for expr, i in ref.args {
		value, eval_err := eval_expr(&ctx, expr)
		if eval_err.kind != .None do return nil, eval_err
		out[i] = value
	}
	return out, ERROR_NONE
}

@(private)
tx_materialize_view :: proc(tx: ^Tx, name, sql: string, args: []Value) -> (^Table, Error) {
	depth := len(tx.view_stack)
	if depth >= VIEW_MAX_DEPTH || (depth > 0 && stack_room_low()) {
		return nil, errf(.Sql_Unsupported, "view %s nests deeper than %d levels", name, VIEW_MAX_DEPTH)
	}
	for outer in tx.view_stack {
		if outer == name {
			return nil, errf(.Sql_Unsupported, "view %s refers to itself", name)
		}
	}
	// The view's tree is kept for the generation (tree_parse): a run reads it
	// as written, and the planner priced the same one.
	tree, parse_err := tree_parse(tx, .View, sql)
	if parse_err.kind != .None {
		return nil, error_wrap(parse_err, .Corrupt_Log, "view %s holds invalid SQL: %s", name, parse_err.message)
	}
	defer tree_give(tx, tree)
	select_stmt, is_select := tree.query.statement.(Select_Stmt)
	if !is_select {
		return nil, errf(.Corrupt_Log, "view %s does not hold a SELECT", name)
	}
	// The stack holds the requested names, not the SQL, so a cycle through two
	// views is caught as well.
	if tx.view_stack == nil do tx.view_stack = make([dynamic]string, 0, 4, tx.alloc)
	append(&tx.view_stack, name)
	result, exec_err := sql_exec_select(tx, select_stmt, args)
	pop(&tx.view_stack)
	if exec_err.kind != .None do return nil, exec_err
	defer sql_result_destroy(&result)

	columns := make([]Column, len(result.columns), tx.alloc)
	collations := compound_collations(tx, select_stmt)
	for column_name, i in result.columns {
		columns[i] = Column {
			name = strings.clone(column_name, tx.alloc),
			type = view_column_type(result.rows, i),
		}
		if i < len(collations) && len(collations[i]) > 0 do columns[i].collation = strings.clone(collations[i], tx.alloc)
	}
	schema := Table_Schema {
		name    = strings.clone(name, tx.alloc),
		columns = columns,
	}
	table, table_err := table_create(&schema)
	if table_err.kind != .None do return nil, table_err
	for row, i in result.rows {
		if insert_err := table_insert(table, Row_Id(i + 1), row); insert_err.kind != .None {
			table_destroy(table)
			return nil, insert_err
		}
	}
	append(&tx.temp_tables, table)
	return table, ERROR_NONE
}

// view_column_type picks a static type from the rows a view produced. A column
// with only NULLs becomes text.
@(private)
view_column_type :: proc(rows: [][]Value, position: int) -> Column_Type {
	for row in rows {
		if position >= len(row) do break
		#partial switch row[position].kind {
		case .Bool:
			return type_bool
		case .Int:
			return type_int
		case .Uint:
			return type_uint
		case .Float:
			return type_float
		case .String:
			return type_string
		case .Bytes:
			return type_bytes
		case .Timestamp:
			return type_timestamp
		case .Uuid:
			return type_uuid
		case .Int128:
			return Column_Type{kind = .Int, width = 16}
		case .Uint128:
			return Column_Type{kind = .Uint, width = 16}
		case .Duration:
			return Column_Type{kind = .Duration, width = 8}
		case .Identity:
			return Column_Type{kind = .Identity, width = 32}
		case .Connection:
			return Column_Type{kind = .Connection, width = 8}
		}
	}
	return type_string
}
