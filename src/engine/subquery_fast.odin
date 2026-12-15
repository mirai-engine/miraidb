package engine

import "core:slice"

// A correlated subquery runs once per row of the query around it, and a run of
// sql_exec_select pays a statement's fixed costs every time: the plan, the
// source table, the policies, the arena, the projection machinery. For a point
// lookup that was ~4.7 µs a row against 0.77 for the join that answers the
// same (DE-09). The common shape, one table read through an index by a value
// of the outer row, is planned once per statement here and then runs as what
// it is: evaluate the key, look it up, check the WHERE, project.
//
// The shape: one table of the transaction (not a view, a virtual table, a
// system table, an attached database's or a paged one), no join, no GROUP BY,
// HAVING, ORDER BY, LIMIT, OFFSET, DISTINCT, compound, window, aggregate or
// star, no row policy, and an index the planner picks for the WHERE. Anything
// else, or a table this transaction has written (its index does not hold the
// staged rows), runs through sql_exec_select as before. The answer is the one
// sql_exec_select gives: the candidates in row id order, the whole WHERE
// checked on each, the projections evaluated on the rows it keeps.

// Subquery_Plan is what a subquery's first run decided, kept for the
// statement by the select's id (Tx.subquery_plans). `fast` false remembers a
// subquery that does not have the shape, so the check is not made again.
Subquery_Plan :: struct {
	fast:       bool,
	// where_clause identifies the select the plan was made for.
	where_clause: ^Expr,
	generation: u64,
	table:      ^Table,
	access:     Plan_Access,
	// memo is where the subquery's column references remember their slot:
	// the same table every run, so one memo serves the statement.
	memo:       ^map[^Expr]Column_Memo,
}

// subquery_fast answers `stmt` when it has the shape; `handled` false leaves
// it to sql_exec_select. The caller has set the outer frame (subquery_run).
@(private)
subquery_fast :: proc(ctx: ^Eval_Ctx, stmt: ^Select_Stmt) -> (result: Sql_Result, handled: bool, err: Error) {
	tx := ctx.tx
	if stmt.id == 0 || stmt.where_clause == nil do return {}, false, ERROR_NONE
	generation, holds := tx_catalog_generation(tx)
	if !holds do return {}, false, ERROR_NONE
	plan, kept := tx.subquery_plans[stmt.id]
	if !kept || plan.where_clause != stmt.where_clause || plan.generation != generation {
		plan = subquery_plan(tx, stmt, generation)
		if tx.subquery_plans == nil do tx.subquery_plans = make(map[Node_Id]Subquery_Plan, 4, tx.alloc)
		tx.subquery_plans[stmt.id] = plan
	}
	if !plan.fast do return {}, false, ERROR_NONE
	name := stmt.from.name
	// The index does not hold what this transaction staged.
	if _, staged := tx.state.writes[name]; staged do return {}, false, ERROR_NONE
	if _, created := tx.state.created[name]; created do return {}, false, ERROR_NONE
	table := tx_table_probe(tx, name)
	if table == nil || table != plan.table do return {}, false, ERROR_NONE

	outer_scope := tx.select_scope
	tx.select_scope = stmt.id
	defer tx.select_scope = outer_scope
	ids, found := candidates_from_range(tx, plan.access.conjunct, plan.access.conjunct2, table, stmt.from.alias, plan.access.index, ctx.params)
	if !found do return {}, false, ERROR_NONE
	defer delete(ids)
	// sql_exec_select hands the rows over in row id order, or in rowid order
	// when the table's INTEGER PRIMARY KEY is it (DE-24).
	if alias, has_alias := rowid_alias_column(&table.schema); has_alias {
		row_ids_sort_by_rowid(tx, name, ids[:], alias)
	} else if !slice.is_sorted_by(ids[:], proc(a, b: Row_Id) -> bool {return u64(a) < u64(b)}) {
		row_ids_sort(ids[:])
	}

	run := eval_context(Eval_Ctx{tx = tx, params = ctx.params, outer = tx.outer, column_memo = plan.memo})
	sources: [1]Source
	// The rows go straight into the answer: there are at most as many as
	// candidates, and the answer keeps as many as the WHERE let through.
	result = Sql_Result{kind = .Rows}
	result.rows = make([][]Value, len(ids))
	result.row_ids = make([]Row_Id, len(ids))
	kept_rows := 0
	fail :: proc(result: ^Sql_Result, kept: int, err: Error) -> (Sql_Result, bool, Error) {
		result.rows = result.rows[:kept]
		sql_result_destroy(result)
		return {}, true, err
	}
	for id in ids {
		if session_cancelled(tx_session(tx)) do return fail(&result, kept_rows, errf(.Cancelled, "query cancelled"))
		tx.rows_scanned += 1
		row, exists := tx_get(tx, name, id)
		if !exists do continue
		sources[0] = Source{table = table, row = row, alias = stmt.from.alias}
		run.sources = sources[:]
		keep, where_err := eval_expr(&run, stmt.where_clause)
		if where_err.kind != .None do return fail(&result, kept_rows, where_err)
		if !value_is_truthy(keep) do continue
		values := make([]Value, len(stmt.projections))
		for item, i in stmt.projections {
			value, eval_err := eval_expr(&run, item.expr)
			if eval_err.kind != .None {
				free_values(values)
				return fail(&result, kept_rows, eval_err)
			}
			values[i] = value_clone(value, context.allocator)
		}
		result.rows[kept_rows] = values
		result.row_ids[kept_rows] = id
		kept_rows += 1
	}
	result.rows = result.rows[:kept_rows]
	result.row_ids = result.row_ids[:kept_rows]
	// Who reads a subquery's answer counts its columns (a row value IN).
	result.columns = make([]string, len(stmt.projections))
	for row in result.rows {
		for value in row do result.row_bytes += value_wire_size(value)
	}
	if quota := tx_session(tx).max_rows_per_query; quota > 0 && u64(len(result.rows)) > quota {
		sql_result_destroy(&result)
		return {}, true, errf(.Quota_Exceeded, "query returns more than %d rows", quota)
	}
	return result, true, ERROR_NONE
}

// subquery_plan decides whether `stmt` has the shape subquery_fast answers,
// and which index reads it.
@(private)
subquery_plan :: proc(tx: ^Tx, stmt: ^Select_Stmt, generation: u64) -> Subquery_Plan {
	plan := Subquery_Plan{where_clause = stmt.where_clause, generation = generation}
	if (stmt.is_distinct || len(stmt.distinct_on) > 0) || len(stmt.joins) > 0 || len(stmt.group_by) > 0 || stmt.having != nil do return plan
	if len(stmt.order_by) > 0 || stmt.limit != nil || stmt.offset != nil || len(stmt.compound) > 0 do return plan
	from := stmt.from
	if len(from.name) == 0 || from.subquery != nil || len(from.schema) > 0 || len(from.args) > 0 || from.as_of != nil do return plan
	if len(from.indexed_by) > 0 || from.no_index || is_system_table(from.name) do return plan
	if len(stmt.projections) == 0 || expr_is_aggregate(stmt.where_clause) do return plan
	windows := make([dynamic]^Expr, context.temp_allocator)
	for item in stmt.projections {
		if item.star || item.expr == nil || expr_is_aggregate(item.expr) do return plan
		expr_collect_windows(item.expr, &windows)
		if _, window := item.expr^.(Window_Expr); window || len(windows) > 0 do return plan
	}
	table := tx_table_probe(tx, from.name)
	if table == nil || table.paged != nil do return plan
	if guard_err := select_collation_guard(tx, stmt^); guard_err.kind != .None {
		error_free(&guard_err)
		return plan
	}
	policies, policy_err := policy_load(tx, from.name)
	if policy_err.kind != .None {
		error_free(&policy_err)
		return plan
	}
	sets := make([dynamic]Policy_Set)
	append(&sets, policies)
	guarded := len(policies.using_exprs) > 0
	policy_sets_destroy(&sets)
	if guarded do return plan
	access := plan_access(tx.store, table, Table_Ref{name = from.name, alias = from.alias}, stmt.where_clause, nil, estimate = false, bindings = tx.bindings)
	if access.kind != .Index do return plan
	plan.fast = true
	plan.table = table
	plan.access = access
	plan.memo = column_memo_make(tx)
	return plan
}

// Rowid_Keyed is one candidate with the rowid it sorts by.
@(private)
Rowid_Keyed :: struct {
	key:   i64,
	id:    Row_Id,
	index: int,
}

// rowid_of is the rowid of a row whose INTEGER PRIMARY KEY is at `alias`:
// the key's value, or the engine's id when the key holds no integer.
@(private)
rowid_of :: proc(row: Row, alias: int) -> i64 {
	if alias < len(row.values) && row.values[alias].kind == .Int do return row.values[alias].i
	return i64(row.id)
}

// row_ids_sort_by_rowid orders candidate ids by the rowid their rows hold.
@(private)
row_ids_sort_by_rowid :: proc(tx: ^Tx, name: string, ids: []Row_Id, alias: int) {
	if len(ids) < 2 do return
	keyed := make([]Rowid_Keyed, len(ids), context.temp_allocator)
	sorted := true
	for id, i in ids {
		key := i64(id)
		if row, exists := tx_get(tx, name, id); exists do key = rowid_of(row, alias)
		keyed[i] = Rowid_Keyed{key = key, id = id}
		if i > 0 && keyed[i - 1].key > key do sorted = false
	}
	if sorted do return
	slice.sort_by(keyed, proc(a, b: Rowid_Keyed) -> bool { return a.key < b.key })
	for k, i in keyed do ids[i] = k.id
}

// partials_sort_by_rowid orders a scan's rows by their rowid, when the table's
// INTEGER PRIMARY KEY is it.
@(private)
partials_sort_by_rowid :: proc(partials: [][]Source, alias: int) {
	if len(partials) < 2 do return
	// Checking is one pass and allocates nothing; most scans are in order.
	previous := rowid_of(partials[0][0].row, alias)
	sorted := true
	for i in 1 ..< len(partials) {
		key := rowid_of(partials[i][0].row, alias)
		if key < previous {
			sorted = false
			break
		}
		previous = key
	}
	if sorted do return
	keyed := make([]Rowid_Keyed, len(partials), context.temp_allocator)
	for partial, i in partials do keyed[i] = Rowid_Keyed{key = rowid_of(partial[0].row, alias), index = i}
	slice.sort_by(keyed, proc(a, b: Rowid_Keyed) -> bool { return a.key < b.key })
	moved := make([][]Source, len(partials), context.temp_allocator)
	for k, i in keyed do moved[i] = partials[k.index]
	copy(partials, moved)
}
