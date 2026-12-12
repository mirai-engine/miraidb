package engine

import "core:fmt"
import "core:strings"

// Row-level security is declarative data: `_policy` holds one row per policy
// with the visibility predicate (`USING`) and the write predicate (`CHECK`) as
// SQL text. Enforcement parses a predicate once per statement and evaluates it
// against the bound row, so policies run through the same expression evaluator
// as user queries and can call `current_identity()`.
//
// Several policies on one table are combined with AND. Policies never apply to
// the internal tables (their names start with `_`).

POLICY_TABLE :: "_policy"
POLICY_SCHEMA_SQL :: `
	CREATE TABLE IF NOT EXISTS _policy (
		name TEXT PRIMARY KEY,
		table_name TEXT NOT NULL,
		using_sql TEXT NOT NULL DEFAULT '',
		check_sql TEXT NOT NULL DEFAULT ''
	)`

// Policy_Set owns the parsed predicates and the query arenas behind them.
Policy_Set :: struct {
	using_exprs: [dynamic]^Expr,
	check_exprs: [dynamic]^Expr,
	// trees are the predicates' parses, kept by the store for the generation
	// (tree_parse) and given back by policy_set_destroy, through `tx`, the
	// transaction that took them.
	trees:       [dynamic]Kept_Tree,
	tx:          ^Tx,
}

sql_exec_create_policy :: proc(tx: ^Tx, stmt: Create_Policy_Stmt) -> (Sql_Result, Error) {
	if client_untrusted(tx.store) do return {}, client_authority_refusal("CREATE POLICY")
	catalog_scope()
	if len(stmt.using_sql) == 0 && len(stmt.check_sql) == 0 {
		return {}, errf(.Sql_Syntax, "a policy needs USING, CHECK or both")
	}
	if _, table_err := tx_table(tx, stmt.table); table_err.kind != .None {
		return {}, table_err
	}
	if validate_err := policy_validate(tx, stmt.table, stmt.using_sql); validate_err.kind != .None {
		return {}, validate_err
	}
	if validate_err := policy_validate(tx, stmt.table, stmt.check_sql); validate_err.kind != .None {
		return {}, validate_err
	}
	if err := policies_ensure_table(tx); err.kind != .None do return {}, err
	existing, check_err := sql_execute_in_tx_params(
		tx,
		"SELECT 1 FROM _policy WHERE name = ?",
		[]Value{value_string(stmt.name)},
	)
	if check_err.kind != .None do return {}, check_err
	found := len(existing.rows) > 0
	sql_result_destroy(&existing)
	if found {
		return {}, errf(.Table_Exists, "policy %s already exists", stmt.name)
	}
	params := []Value{
		value_string(stmt.name),
		value_string(stmt.table),
		value_string(stmt.using_sql),
		value_string(stmt.check_sql),
	}
	if _, insert_err := sql_execute_in_tx_params(
		tx,
		"INSERT INTO _policy (name, table_name, using_sql, check_sql) VALUES (?, ?, ?, ?)",
		params,
	); insert_err.kind != .None {
		return {}, insert_err
	}
	return Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}, ERROR_NONE
}

sql_exec_drop_policy :: proc(tx: ^Tx, stmt: Drop_Policy_Stmt) -> (Sql_Result, Error) {
	if client_untrusted(tx.store) do return {}, client_authority_refusal("DROP POLICY")
	catalog_scope()
	if _, err := tx_table(tx, POLICY_TABLE); err.kind != .None {
		error_free(&err)
		if stmt.if_exists do return Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}, ERROR_NONE
		return {}, errf(.Table_Not_Found, "policy %s does not exist", stmt.name)
	}
	result, delete_err := sql_execute_in_tx_params(
		tx,
		"DELETE FROM _policy WHERE name = ?",
		[]Value{value_string(stmt.name)},
	)
	if delete_err.kind != .None do return {}, delete_err
	affected := result.affected
	sql_result_destroy(&result)
	if affected == 0 && !stmt.if_exists {
		return {}, errf(.Table_Not_Found, "policy %s does not exist", stmt.name)
	}
	return Sql_Result{kind = .Ack, affected = affected, commit_seq = tx.store.commit_seq}, ERROR_NONE
}

// policies_drop_on removes the policies of a table that is dropped: they
// stayed, and held the next table of that name.
@(private)
policies_drop_on :: proc(tx: ^Tx, table_name: string) -> Error {
	// The client dropped its own table; the policies that named it are the
	// engine's to remove.
	// Its owner and its grants go with it too: a table made later under the
	// name starts as nobody's and granted nothing.
	catalog_scope()
	for table in ([]string{POLICY_TABLE, GRANT_TABLE, OWNER_TABLE}) {
		if tx_table_probe(tx, table) == nil do continue
		sql := fmt.tprintf("DELETE FROM %s WHERE lower(table_name) = lower(?)", table)
		result, err := sql_execute_in_tx_params(tx, sql, []Value{value_string(table_name)})
		if err.kind != .None do return err
		sql_result_destroy(&result)
	}
	return ERROR_NONE
}

@(private)
policies_ensure_table :: proc(tx: ^Tx) -> Error {
	if _, err := tx_table(tx, POLICY_TABLE); err.kind == .None {
		return ERROR_NONE
	} else {
		error_free(&err)
	}
	result, create_err := sql_execute_in_tx(tx, POLICY_SCHEMA_SQL)
	if create_err.kind != .None do return create_err
	sql_result_destroy(&result)
	return ERROR_NONE
}

@(private)
policy_validate :: proc(tx: ^Tx, table, sql: string) -> Error {
	if len(sql) == 0 do return ERROR_NONE
	set: Policy_Set
	defer policy_set_destroy(&set)
	_, err := policy_parse(tx, table, sql, &set)
	return err
}

@(private)
policy_parse :: proc(tx: ^Tx, table, sql: string, set: ^Policy_Set) -> (^Expr, Error) {
	source := strings.concatenate({"SELECT 1 FROM ", table, " WHERE (", sql, ")"})
	defer delete(source)
	tree, parse_err := tree_parse(tx, .Policy, source)
	if parse_err.kind != .None do return nil, parse_err
	set.tx = tx
	append(&set.trees, tree)
	select_stmt, is_select := tree.query.statement.(Select_Stmt)
	if !is_select || select_stmt.where_clause == nil {
		return nil, errf(.Sql_Syntax, "policy %s is not a predicate", sql)
	}
	return select_stmt.where_clause, ERROR_NONE
}

// policies_follow_rename moves what names a table by its name, its policies and
// its grants, to the new name, as PostgreSQL's follow the table itself. Left
// behind, the renamed table had no policy, and a table made later under the
// old name inherited it (AUDIT-14 Z-2).
@(private)
policies_follow_rename :: proc(tx: ^Tx, old_name, new_name: string) -> Error {
	catalog_scope()
	for table in ([]string{POLICY_TABLE, GRANT_TABLE, OWNER_TABLE}) {
		if tx_table_probe(tx, table) == nil do continue
		sql := fmt.tprintf("UPDATE %s SET table_name = ? WHERE lower(table_name) = lower(?)", table)
		result, err := sql_execute_in_tx_params(tx, sql, []Value{value_string(new_name), value_string(old_name)})
		if err.kind != .None do return err
		sql_result_destroy(&result)
	}
	return ERROR_NONE
}

// policy_using_column names a policy on `table` whose predicate reads
// `column`, which an ALTER must not drop or rename from under it: every read
// of the table would fail on the missing column.
@(private)
policy_using_column :: proc(tx: ^Tx, table, column: string) -> (name: string, found: bool, err: Error) {
	if tx_table_probe(tx, POLICY_TABLE) == nil do return
	rows := make([dynamic]Row)
	defer delete(rows)
	if collect_err := tx_collect(tx, POLICY_TABLE, &rows); collect_err.kind != .None do return "", false, collect_err
	for row in rows {
		if row.values[1].kind != .String || !strings.equal_fold(row.values[1].s, table) do continue
		for text in ([]Value{row.values[2], row.values[3]}) {
			if text.kind != .String || len(text.s) == 0 do continue
			if sql_reads_column(text.s, column) do return row.values[0].s, true, ERROR_NONE
		}
	}
	return
}

// sql_reads_column reports whether an expression's text names a column.
@(private)
sql_reads_column :: proc(sql, column: string) -> bool {
	Probe :: struct {
		column: string,
		found:  bool,
	}
	query, expr, err := sql_parse_expression(sql)
	defer query_destroy(&query)
	if err.kind != .None {
		error_free(&err)
		return false
	}
	probe := Probe{column = column}
	expr_walk(expr, proc(node: ^Expr, user: rawptr) -> bool {
		probe := (^Probe)(user)
		if reference, ok := node^.(Column_Expr); ok && strings.equal_fold(reference.name, probe.column) {
			probe.found = true
		}
		return true
	}, &probe)
	return probe.found
}

// policy_load parses every policy that applies to `table`. An absent `_policy`
// table or an unconstrained table yields an empty set.
policy_load :: proc(tx: ^Tx, table: string) -> (Policy_Set, Error) {
	set: Policy_Set
	if strings.has_prefix(table, "_") do return set, ERROR_NONE
	// An absent `_policy` table is the normal case for a database without policies,
	// and `tx_collect` would build an error message to say so on every statement.
	if tx_table_probe(tx, POLICY_TABLE) == nil do return set, ERROR_NONE
	rows := make([dynamic]Row)
	defer delete(rows)
	if collect_err := tx_collect(tx, POLICY_TABLE, &rows); collect_err.kind != .None {
		if collect_err.kind == .Table_Not_Found {
			error_free(&collect_err)
			return set, ERROR_NONE
		}
		return set, collect_err
	}
	for row in rows {
		if row.values[1].kind != .String || row.values[1].s != table do continue
		using_sql := row.values[2].s
		check_sql := row.values[3].s
		if len(using_sql) > 0 {
			expr, parse_err := policy_parse(tx, table, using_sql, &set)
			if parse_err.kind != .None {
				policy_set_destroy(&set)
				return {}, parse_err
			}
			append(&set.using_exprs, expr)
		}
		if len(check_sql) > 0 {
			expr, parse_err := policy_parse(tx, table, check_sql, &set)
			if parse_err.kind != .None {
				policy_set_destroy(&set)
				return {}, parse_err
			}
			append(&set.check_exprs, expr)
		}
	}
	return set, ERROR_NONE
}

// policy_allows evaluates the set against the currently bound sources. An empty
// set allows everything, which is what an UNCONSTRAINED table means.
policy_allows :: proc(set: ^Policy_Set, ctx: ^Eval_Ctx, check: bool) -> (bool, Error) {
	exprs := check ? set.check_exprs : set.using_exprs
	for expr in exprs {
		value, eval_err := eval_expr(ctx, expr)
		if eval_err.kind != .None do return false, eval_err
		if !value_is_truthy(value) do return false, ERROR_NONE
	}
	return true, ERROR_NONE
}

policy_set_destroy :: proc(set: ^Policy_Set) {
	for tree in set.trees do tree_give(set.tx, tree)
	delete(set.trees)
	delete(set.using_exprs)
	delete(set.check_exprs)
}

policy_sets_destroy :: proc(sets: ^[dynamic]Policy_Set) {
	for &set in sets do policy_set_destroy(&set)
	delete(sets^)
}
