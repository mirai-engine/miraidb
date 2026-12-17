package engine

import "core:fmt"
import "core:slice"
import "core:mem"
import "core:strings"

// Column_Memo is the column a reference names in a table's schema.
Column_Memo :: struct {
	schema: ^Table_Schema,
	index:  int,
}

// qualifier_names says whether a qualifier names a source: by its alias when it
// has one, by its table's name otherwise. A table given an alias is known by
// the alias alone, in SQLite and in PostgreSQL: `FROM q AS r` hides q, so a
// subquery that reads q under another name still reaches the enclosing query's
// q by that name. Every place that matches a qualifier asks this.
qualifier_names :: proc(qualifier, name, alias: string) -> bool {
	if len(alias) > 0 do return strings.equal_fold(qualifier, alias)
	return strings.equal_fold(qualifier, name)
}

// single_source_column finds the column a reference names when the context has
// one source, which is what a single-table statement evaluates its WHERE and
// projection with: there is no ambiguity to settle and no USING to share, so
// the name is looked up once per statement and remembered (column_memo, keyed
// by the reference and checked against the source's schema). Anything else
// answers false and the caller looks the name up as before. The memo is the
// statement's, made once where the statement starts (column_memo_make): a
// context made per row shares it and never makes its own, which would cost an
// allocation per row that lives as long as the transaction.
@(private)
single_source_column :: proc(ctx: ^Eval_Ctx, key: ^Expr, column: Column_Expr) -> (source: ^Source, index: int, ok: bool) {
	if len(ctx.sources) != 1 || ctx.tx == nil do return nil, -1, false
	source = &ctx.sources[0]
	if source.table == nil || source.hidden_unqualified do return nil, -1, false
	schema := &source.table.schema
	if ctx.column_memo != nil {
		if memo, found := ctx.column_memo[key]; found && memo.schema == schema do return source, memo.index, true
	}
	if len(column.table) > 0 {
		matches := qualifier_names(column.table, schema.name, source.alias)
		if !matches do return nil, -1, false
	}
	found: bool
	index, found = schema_column_index(schema, column.name)
	if !found do return nil, -1, false
	if ctx.column_memo != nil do ctx.column_memo[key] = Column_Memo{schema = schema, index = index}
	return source, index, true
}

// column_memo_make is a statement's column memo, in the transaction's arena.
@(private)
column_memo_make :: proc(tx: ^Tx) -> ^map[^Expr]Column_Memo {
	memo := new(map[^Expr]Column_Memo, tx.alloc)
	memo^ = make(map[^Expr]Column_Memo, 8, tx.alloc)
	return memo
}

// quota_reached reports whether `produced` rows are already past the store's row
// quota. It is checked where rows are produced, not when the result is finished,
// because a quota read after the fact cannot prevent the spike it exists to cap.
@(private)
quota_reached :: proc(tx: ^Tx, produced: int) -> bool {
	if tx == nil do return false
	quota := tx_session(tx).max_rows_per_query
	return quota > 0 && u64(produced) > quota
}

// select_output_may_shrink reports whether the projection can emit fewer rows
// than the rows it reads: DISTINCT, GROUP BY/HAVING, an aggregate and a window
// all decide rows after the join. When none of them is present every kept row is
// an output row, so the row quota may fire while the join is still building,
// which is where the memory spike is (D23).
select_output_may_shrink :: proc(stmt: Select_Stmt) -> bool {
	if (stmt.is_distinct || len(stmt.distinct_on) > 0) || len(stmt.group_by) > 0 || stmt.having != nil do return true
	for item in stmt.projections {
		if item.star || item.expr == nil do continue
		if expr_is_aggregate(item.expr) do return true
		// Anywhere, not only at the top: `sum(v) OVER () + 1` needs every row just
		// as `sum(v) OVER ()` does, and a pushed-down LIMIT would stop the scan and
		// let the window answer from the rows it was allowed to read.
		if expr_has_window(item.expr) do return true
	}
	return false
}

// Outer_Frame is one level of a query written inside another: the sources of the
// statement the subquery belongs to. A correlated subquery, and a LATERAL
// subquery, read a column there when its own sources do not have it.
Outer_Frame :: struct {
	sources: []Source,
	next:    ^Outer_Frame,
	// scope is the select these are the sources of (Select_Stmt.id; 0 when
	// unknown), and positions where its plan runs each FROM item: a column of
	// an enclosing query is linked to its select (Column_Binding.scope), and
	// read from the frame of that select.
	scope:     Node_Id,
	positions: []int,
}

// eval_context is how every evaluation context is made: it is given the
// fields its caller sets and takes the time from the statement, so one
// statement has one now however many contexts it makes (one per row in some
// paths). It is the one place that builds an Eval_Ctx.
eval_context :: proc(fields: Eval_Ctx) -> Eval_Ctx {
	ctx := fields
	ctx.now_us = statement_now(fields.tx)
	if fields.tx != nil {
		if ctx.bindings == nil do ctx.bindings = fields.tx.bindings
		if ctx.scope == 0 do ctx.scope = fields.tx.select_scope
	}
	return ctx
}

// statement_now is the time of the statement `tx` runs: read once, then kept.
// Without a transaction (an index's expression, a SET) it is the clock's.
statement_now :: proc(tx: ^Tx) -> i64 {
	if tx == nil do return now_microseconds()
	if tx.statement_now_us == 0 do tx.statement_now_us = now_microseconds()
	return tx.statement_now_us
}

Eval_Ctx :: struct {
	// column_memo remembers, for a column reference, which column of the one
	// source it names (single_source_column), so a row does not look the name
	// up again: comparing every column's name, for every reference of every row,
	// was most of a filtered scan.
	column_memo: ^map[^Expr]Column_Memo,
	// bindings are the statement's links (Tx.bindings), and positions where
	// the plan runs each FROM item (Plan_Order.positions; nil when it runs
	// them as written): column_bound reads a linked reference through both.
	bindings:    ^Statement_Bindings,
	// scope is the select whose sources `sources` are (Tx.select_scope), the
	// tag of the frame a subquery run from here pushes.
	scope:       Node_Id,
	positions:   []int,
	// using_names are the columns the query's JOIN ... USING (or NATURAL
	// JOIN) shares: an unqualified one is the join's, not ambiguous.
	using_names: []string,
	// having_aliases are the projections a HAVING may name by their alias,
	// as SQLite allows: a name no source has is looked up there.
	having_aliases: []Select_Item,
	// order_err is the first error an ORDER BY expression raised while the sort
	// keys were built; the statement returns it instead of sorting.
	order_err: Error,
	tx:      ^Tx,
	sources: []Source,
	group:   [][]Source,
	grouped: bool,
	// grouping_missing marks the GROUP BY entries the current grouping set left
	// out, in the order of `group_by`, and grouping_exprs are those entries. A
	// projection column that is one of them reads NULL, and GROUPING() answers the
	// mask; both are empty outside a grouped row.
	grouping_missing: []bool,
	grouping_exprs:   []^Expr,
	params:  []Value,
	now_us:  i64,
	// stream is set only while a streaming scan evaluates its final projection:
	// an aggregate then answers from its running accumulator instead of walking
	// a materialized group.
	stream: ^Agg_Stream,
	// window_values and window_slots are set while a projection that contains a
	// window is evaluated after the windows were filled: the node maps to the slot
	// that holds its answer, so `sum(n) OVER () + 1` reads the answer instead of
	// refusing. Both are nil everywhere else.
	window_values: []Value,
	window_slots:  map[^Expr]int,
	// outer is the stack of frames the query is written inside, innermost first.
	outer: ^Outer_Frame,
	// depth is how deep the evaluation is. The parser refuses a tree deeper than
	// MAX_EXPRESSION_DEPTH, so this only fires for a tree that arrived another way
	// (a stored view, a generated column, a policy); it is here so the failure is
	// an error instead of an overflow.
	depth:  int,
	// host_slots are the order key slots a host collation leaves to fill once
	// every row is known (collations.odin).
	host_slots: ^[dynamic]Host_Order_Slot,
	// index_store is the store an index expression evaluated outside a
	// transaction (index_eval) takes the program's functions from.
	index_store: ^Store,
}

// eval_function_store is the store whose program functions a call may reach.
@(private)
eval_function_store :: proc(ctx: ^Eval_Ctx) -> ^Store {
	if ctx.tx != nil do return ctx.tx.store
	return ctx.index_store
}

// eval_function_session is the connection whose own functions a call may
// reach before its store's: the transaction's, or the running statement's.
eval_function_session :: proc(ctx: ^Eval_Ctx, store: ^Store) -> ^Session {
	if ctx.tx != nil do return tx_session(ctx.tx)
	return lookup_session(store)
}

// rowid_alias_name reports SQLite's three spellings of a rowid, none of which is
// a column of the table unless the schema says so.
@(private)
rowid_alias_name :: proc(name: string) -> bool {
	return strings.equal_fold(name, "rowid") ||
		strings.equal_fold(name, "_rowid_") ||
		strings.equal_fold(name, "oid")
}

// rowid_value answers a rowid alias for one source. A single-column INTEGER
// PRIMARY KEY is the rowid in SQLite, and `last_insert_rowid` already makes that
// choice here, so `rowid` answers that column's value when there is one.
// Otherwise it is the engine's row id, which starts at zero where SQLite starts
// at one (docs/sqlite.md declares the difference). A source with no stored row
// behind it -- a join, an aggregate, SELECT without FROM -- has no rowid.
@(private)
rowid_value :: proc(source: Source) -> (Value, bool) {
	if source.table == nil do return {}, false
	// The row an outer join makes up for a side without a match has no
	// values, and its rowid is NULL like its columns (it read 0).
	if len(source.row.values) == 0 && len(source.table.schema.columns) > 0 && !source.table.schema.without_rowid do return value_null(), true
	return schema_rowid_value(&source.table.schema, source.row)
}

// schema_rowid_value is rowid_value for a row of a table with `schema`: a
// trigger's NEW and OLD rows have a schema and no source.
schema_rowid_value :: proc(schema: ^Table_Schema, row: Row) -> (Value, bool) {
	if row.id == NO_ROW_ID do return {}, false
	// A WITHOUT ROWID table has no row id to name.
	if schema.without_rowid do return {}, false
	// A BEFORE INSERT trigger's row whose rowid is not chosen yet (DE-03).
	if row.id == ROW_ID_NOT_CHOSEN do return value_int(-1), true
	if len(schema.primary_key) == 1 {
		key := schema.primary_key[0]
		if key >= 0 && key < len(schema.columns) && schema.columns[key].type.kind == .Int {
			if key < len(row.values) {
				if key_value, ok := value_to_i64(row.values[key]); ok {
					return value_int(key_value), true
				}
			}
		}
	}
	return value_int(i64(row.id)), true
}


// sql_run_query executes a plain query or one prefixed with common table
// expressions, which are materialized for the life of the statement.
sql_run_query :: proc(tx: ^Tx, statement: Statement, params: []Value, query: ^Query = nil) -> (Sql_Result, Error) {
	// A name that is not there is refused before a row is read (D37).
	statement := statement
	outer_bindings := tx.bindings
	defer tx.bindings = outer_bindings
	// The subqueries a query answers once are its own (Tx.subquery_results).
	saved_results := tx.subquery_results
	tx.subquery_results = nil
	defer {
		subquery_results_drop(tx)
		tx.subquery_results = saved_results
	}
	if resolve_err := statement_resolve(tx, &statement, query); resolve_err.kind != .None do return {}, resolve_err
	if select_stmt, ok := statement.(Select_Stmt); ok {
		return sql_exec_select(tx, select_stmt, params)
	}
	with_stmt, is_with := statement.(With_Stmt)
	if !is_with do return {}, errf(.Sql_Unsupported, "not a query")
	// A CTE's name lasts for its statement: inside a transaction the next
	// statement must see the table of that name again, not this query.
	scope := cte_scope_begin(tx)
	defer cte_scope_end(tx, &scope)
	// A query that only filters and projects the rows of its one recursive
	// CTE, with a LIMIT, reads a prefix of it: the recursion stops once that
	// prefix gives the LIMIT's rows, as SQLite's, which hands the rows over
	// as it makes them. It ran to RECURSION_LIMIT first, and a recursion that
	// does not end answered "interrupted" whatever the LIMIT (SQL-12, DE-65).
	if with_stmt.recursive && len(with_stmt.ctes) == 1 && cte_prefix_query(with_stmt.select_stmt, with_stmt.ctes[0].name) {
		cte := with_stmt.ctes[0]
		if cte.select_stmt.compound != nil && len(cte.select_stmt.compound) == 1 {
			probe := Cte_Prefix_Probe{outer = with_stmt.select_stmt, params = params, next_check = 16}
			table, cte_err := tx_materialize_recursive_cte(tx, cte, params, &probe)
			if cte_err.kind != .None {
				sql_result_destroy(&probe.result)
				return {}, cte_err
			}
			if probe.done do return probe.result, ERROR_NONE
			cte_scope_bind(tx, &scope, cte.name, table)
			return sql_exec_select(tx, with_stmt.select_stmt, params)
		}
	}
	for cte in with_stmt.ctes {
		table, cte_err := tx_materialize_cte(tx, cte, params, with_stmt.recursive)
		if cte_err.kind != .None do return {}, cte_err
		cte_scope_bind(tx, &scope, cte.name, table)
	}
	return sql_exec_select(tx, with_stmt.select_stmt, params)
}

// Cte_Prefix_Probe is the outer query a recursive CTE runs, now and then, on
// the rows it made so far: `done` once it answered the LIMIT's rows, with
// that answer in `result`.
@(private)
Cte_Prefix_Probe :: struct {
	outer:      Select_Stmt,
	params:     []Value,
	next_check: int,
	result:     Sql_Result,
	done:       bool,
}

// cte_prefix_query says the query reads `name` alone, row by row, with a
// LIMIT: a prefix of the CTE's rows gives a prefix of its answer. No ORDER
// BY, grouping, aggregate, DISTINCT, window, join, compound or subquery.
@(private)
cte_prefix_query :: proc(stmt: Select_Stmt, name: string) -> bool {
	if stmt.limit == nil || (stmt.is_distinct || len(stmt.distinct_on) > 0) || len(stmt.order_by) > 0 || len(stmt.group_by) > 0 || stmt.having != nil do return false
	if len(stmt.joins) > 0 || len(stmt.compound) > 0 || stmt.from.subquery != nil || len(stmt.from.args) > 0 || stmt.from.as_of != nil do return false
	if len(stmt.from.schema) > 0 || !strings.equal_fold(stmt.from.name, name) do return false
	plain :: proc(expr: ^Expr, user: rawptr) -> bool {
		bad := cast(^bool)user
		#partial switch e in expr^ {
		case Subquery_Expr, Window_Expr:
			bad^ = true
		case In_Expr:
			if e.subquery != nil do bad^ = true
		case Call_Expr:
			if expr_is_aggregate(expr) do bad^ = true
		}
		return !bad^
	}
	bad := false
	for item in stmt.projections {
		if item.expr != nil do expr_walk(item.expr, plain, &bad)
	}
	expr_walk(stmt.where_clause, plain, &bad)
	expr_walk(stmt.limit, plain, &bad)
	expr_walk(stmt.offset, plain, &bad)
	return !bad
}

@(private)
select_has_derived_join :: proc(stmt: Select_Stmt) -> bool {
	for join in stmt.joins {
		if join.table.subquery != nil && !join.table.lateral do return true
	}
	return false
}

// Cte_Scope remembers what each name a statement bound in `cte_tables` meant
// before, so the end of the statement puts it back.
Cte_Scope :: struct {
	names:    [dynamic]string,
	previous: [dynamic]^Table,
}

@(private)
cte_scope_begin :: proc(tx: ^Tx) -> Cte_Scope {
	return Cte_Scope{names = make([dynamic]string, 0, 2, tx.alloc), previous = make([dynamic]^Table, 0, 2, tx.alloc)}
}

@(private)
cte_scope_bind :: proc(tx: ^Tx, scope: ^Cte_Scope, name: string, table: ^Table) {
	key := strings.clone(name, tx.alloc)
	append(&scope.names, key)
	append(&scope.previous, tx.cte_tables[key] or_else nil)
	tx.cte_tables[key] = table
}

@(private)
cte_scope_end :: proc(tx: ^Tx, scope: ^Cte_Scope) {
	for i := len(scope.names) - 1; i >= 0; i -= 1 {
		if scope.previous[i] != nil {
			tx.cte_tables[scope.names[i]] = scope.previous[i]
		} else {
			delete_key(&tx.cte_tables, scope.names[i])
		}
	}
}

// tx_materialize_cte evaluates a common table expression into a temporary table
// the statement can read, the same way a view is materialized.
@(private)
tx_materialize_cte :: proc(tx: ^Tx, cte: Cte, params: []Value, recursive: bool) -> (^Table, Error) {
	if recursive && len(cte.select_stmt.compound) == 1 {
		return tx_materialize_recursive_cte(tx, cte, params, nil)
	}
	result, exec_err := sql_exec_select(tx, cte.select_stmt, params)
	if exec_err.kind != .None do return nil, exec_err
	defer sql_result_destroy(&result)
	return materialize_result_table(tx, cte.name, cte.columns, &result, compound_collations(tx, cte.select_stmt))
}

// materialize_result_table turns a query result into a temporary table the rest of
// the statement can read, with the column names the statement gave it.
@(private)
materialize_result_table :: proc(
	tx: ^Tx,
	name: string,
	override: []string,
	result: ^Sql_Result,
	collations: []string = nil,
) -> (^Table, Error) {
	columns := make([]Column, len(result.columns), tx.alloc)
	for column_name, i in result.columns {
		column := column_name
		if i < len(override) do column = override[i]
		columns[i] = Column {
			name = strings.clone(column, tx.alloc),
			type = view_column_type(result.rows, i),
		}
		// A column keeps the collation its select gave it, as SQLite's
		// subquery and view columns do (compound_collations).
		if i < len(collations) && len(collations[i]) > 0 do columns[i].collation = strings.clone(collations[i], tx.alloc)
	}
	schema := Table_Schema {
		name    = strings.clone(name, tx.alloc),
		columns = columns,
		derived = true,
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

// tx_materialize_lateral runs a LATERAL subquery with one row of the sources to
// its left bound, and answers it as a table.
@(private)
tx_materialize_lateral :: proc(
	tx: ^Tx,
	ref: Table_Ref,
	params: []Value,
	partial: []Source,
) -> (^Table, Error) {
	frame := Outer_Frame{sources = partial, next = tx.outer}
	saved := tx.outer
	tx.outer = &frame
	result, exec_err := sql_exec_select(tx, ref.subquery^, params)
	tx.outer = saved
	if exec_err.kind != .None do return nil, exec_err
	defer sql_result_destroy(&result)
	return materialize_result_table(tx, ref.name, ref.columns, &result)
}

// clone_row_values copies a row onto the caller's allocator.
@(private)
clone_row_values :: proc(values: []Value, alloc: mem.Allocator) -> []Value {
	out := make([]Value, len(values), alloc)
	for value, i in values do out[i] = value_clone(value, alloc)
	return out
}

// compound_collations is the collation each column of a select (a compound
// one included) compares its rows with under SQLite's rules: the leftmost
// term's that has one, an explicit COLLATE or the declared collation of the
// column it names (multiSelectCollSeq). Under the engine's rules, and for a
// column without one, it is "".
@(private)
compound_collations :: proc(tx: ^Tx, stmt: Select_Stmt) -> []string {
	if !sqlite_rules_on() do return nil
	collations := make([]string, len(stmt.projections), context.temp_allocator)
	take :: proc(tx: ^Tx, collations: []string, select: Select_Stmt) {
		for item, i in select.projections {
			if i >= len(collations) || len(collations[i]) > 0 || item.expr == nil || item.star do continue
			if name, ok := collate_name(item.expr); ok {
				collations[i] = name
				continue
			}
			// A CAST keeps its operand's collation, as SQLite's does.
			expr := item.expr
			for {
				cast_expr, is_cast := expr^.(Cast_Expr)
				if !is_cast || cast_expr.operand == nil do break
				expr = cast_expr.operand
			}
			column, is_column := expr^.(Column_Expr)
			if !is_column do continue
			refs := make([dynamic]Table_Ref, 0, 1 + len(select.joins), context.temp_allocator)
			append(&refs, select.from)
			for join in select.joins do append(&refs, join.table)
			found_in_subquery := false
			for ref in refs {
				// A column of a subquery in FROM has a collation in SQLite even
				// when nothing names one: its own, or BINARY. So a leftmost term
				// that reads it decides the compound's comparison, and a later
				// COLLATE does not (DE-83).
				if ref.subquery != nil {
					if len(column.table) > 0 && !qualifier_names(column.table, ref.alias, ref.alias) do continue
					inner := compound_collations(tx, ref.subquery^)
					for projection, k in ref.subquery.projections {
						if projection.star || projection.expr == nil do continue
						name := projection.alias
						if len(name) == 0 {
							inner_column, inner_is_column := projection.expr^.(Column_Expr)
							if !inner_is_column do continue
							name = inner_column.name
						}
						if !strings.equal_fold(name, column.name) do continue
						collations[i] = k < len(inner) && len(inner[k]) > 0 ? inner[k] : "BINARY"
						found_in_subquery = true
						break
					}
					if found_in_subquery do break
					continue
				}
				if len(ref.name) == 0 do continue
				if len(column.table) > 0 && !qualifier_names(column.table, ref.name, ref.alias) do continue
				table := tx_table_probe(tx, ref.name)
				if table == nil do continue
				index, found := schema_column_index(&table.schema, column.name)
				if !found do continue
				// A column has a collation even when none is declared: BINARY,
				// SQLite's default. So a leftmost term that reads a column
				// decides the comparison and a later COLLATE does not (DE-83).
				collations[i] = table.schema.columns[index].collation
				if len(collations[i]) == 0 do collations[i] = "BINARY"
				break
			}
		}
	}
	take(tx, collations, stmt)
	for part in stmt.compound do take(tx, collations, part.select_stmt)
	return collations
}

// compound_key is the key two rows of a compound query are the same row by:
// each text folded by its column's collation (NOCASE, RTRIM).
@(private)
compound_key :: proc(row: []Value, collations: []string) -> string {
	if len(collations) == 0 do return encode_output_key(row)
	folded := make([]Value, len(row), context.temp_allocator)
	for value, i in row {
		folded[i] = value
		if i < len(collations) && len(collations[i]) > 0 do folded[i] = collate_ordered_value(value, collations[i])
	}
	return encode_output_key(folded)
}

// compound_apply joins the rows of one more term to the result so far. Every
// operator but UNION ALL answers distinct rows, the same row by its columns'
// collations; the result keeps the order in which its rows first appeared.
// Under SQLite's rules a UNION keeps the last of two rows its index takes as
// one (each insert replaces), the first otherwise.
@(private)
compound_apply :: proc(rows: ^[dynamic][]Value, term: [][]Value, op: Compound_Op, collations: []string = nil) {
	if op == .Union_All {
		for row in term do append(rows, clone_row_values(row, context.allocator))
		return
	}
	last_wins := len(collations) > 0
	in_term := make(map[string]bool)
	defer {
		for key in in_term do delete(key)
		delete(in_term)
	}
	if op != .Union {
		for row in term {
			key := compound_key(row, collations)
			if key in in_term {
				delete(key)
				continue
			}
			in_term[key] = true
		}
	}
	// seen maps each kept row's key to its place in `kept`.
	seen := make(map[string]int)
	defer {
		for key in seen do delete(key)
		delete(seen)
	}
	kept := make([dynamic][]Value, 0, len(rows))
	for row in rows {
		key := compound_key(row, collations)
		at, repeated := seen[key]
		keep := !repeated
		switch op {
		case .Intersect:
			keep = keep && key in in_term
		case .Except:
			keep = keep && !(key in in_term)
		case .Union, .Union_All:
		}
		if keep {
			seen[key] = len(kept)
			append(&kept, row)
		} else if repeated && last_wins && op != .Intersect && (op != .Except || !(key in in_term)) {
			delete(key)
			free_values(kept[at])
			kept[at] = row
		} else {
			delete(key)
			free_values(row)
		}
	}
	if op == .Union {
		for row in term {
			key := compound_key(row, collations)
			if at, repeated := seen[key]; repeated {
				delete(key)
				if last_wins {
					free_values(kept[at])
					kept[at] = clone_row_values(row, context.allocator)
				}
				continue
			}
			seen[key] = len(kept)
			append(&kept, clone_row_values(row, context.allocator))
		}
	}
	delete(rows^)
	rows^ = kept
}

// sqlite_compound_sort puts distinct compound rows in the order SQLite's
// temporary index holds them: column by column, NULL first, then numbers by
// value, texts by the column's collation (the first COLLATE a term writes),
// then blobs by their bytes.
@(private)
sqlite_compound_sort :: proc(store: ^Store, rows: [][]Value, collations: []string) {
	Ctx :: struct {
		store:      ^Store,
		collations: []string,
	}
	class :: proc(v: Value) -> int {
		#partial switch v.kind {
		case .Null:
			return 0
		case .Int, .Uint, .Float, .Bool, .Int128, .Uint128:
			return 1
		case .Bytes:
			return 3
		}
		return 2
	}
	compare :: proc(a, b: []Value, ctx: ^Ctx) -> int {
		for i in 0 ..< min(len(a), len(b)) {
			left, right := a[i], b[i]
			left_class, right_class := class(left), class(right)
			if left_class != right_class do return left_class < right_class ? -1 : 1
			switch left_class {
			case 1:
				if left.kind == .Int && right.kind == .Int {
					if left.i != right.i do return left.i < right.i ? -1 : 1
					continue
				}
				x, _ := value_to_f64(left)
				y, _ := value_to_f64(right)
				if x != y do return x < y ? -1 : 1
			case 2:
				if left.kind != .String || right.kind != .String {
					order, _ := value_compare(left, right)
					if order != .Equal do return order == .Less ? -1 : 1
					continue
				}
				collation := i < len(ctx.collations) ? ctx.collations[i] : ""
				if len(collation) > 0 {
					if compared, known := collation_compare(ctx.store, collation, left.s, right.s); known {
						if compared != 0 do return compared
						continue
					}
				}
				if order := text_compare(left.s, right.s); order != 0 do return order
			case 3:
				if order := text_compare(string(left.bytes), string(right.bytes)); order != 0 do return order
			}
		}
		return 0
	}
	ctx := Ctx{store = store, collations = collations}
	context.user_ptr = &ctx
	slice.stable_sort_by(rows, proc(a, b: []Value) -> bool {
		return compare(a, b, (^Ctx)(context.user_ptr)) < 0
	})
}

// sql_exec_compound evaluates a compound query left to right, as SQLite does:
// `a UNION b` keeps the distinct rows of both, `a UNION ALL b` appends b,
// `a INTERSECT b` keeps the distinct rows of a that b has, and `a EXCEPT b` the
// distinct rows of a that b lacks. The tail clauses (ORDER BY, LIMIT, OFFSET)
// apply to the result. When a tail exists the rows pass through a temporary
// table, which lets the ordinary select path order them.
@(private)
sql_exec_compound :: proc(tx: ^Tx, stmt: Select_Stmt, params: []Value) -> (Sql_Result, Error) {
	base := stmt
	base.compound = nil
	base.order_by = nil
	base.limit = nil
	base.offset = nil
	base.is_distinct = false
	first, first_err := sql_exec_select(tx, base, params)
	if first_err.kind != .None do return {}, first_err
	defer sql_result_destroy(&first)
	if len(first.columns) == 0 do return {}, errf(.Internal, "compound query without columns")

	rows := make([dynamic][]Value, 0, len(first.rows))
	defer {
		for row in rows do free_values(row)
		delete(rows)
	}
	for row in first.rows do append(&rows, clone_row_values(row, context.allocator))
	collations := compound_collations(tx, stmt)

	for part in stmt.compound {
		term := part.select_stmt
		term.compound = nil
		term.order_by = nil
		term.limit = nil
		term.offset = nil
		term.is_distinct = false
		result, term_err := sql_exec_select(tx, term, params)
		if term_err.kind != .None do return {}, term_err
		if len(result.columns) != len(first.columns) {
			sql_result_destroy(&result)
			return {}, errf(
				.Invalid_Argument,
				"each term of a compound query must return %d columns",
				len(first.columns),
			)
		}
		compound_apply(&rows, result.rows, part.op, collations)
		sql_result_destroy(&result)
		// SQLite answers a UNION, INTERSECT or EXCEPT from the temporary index
		// it builds, so in that index's order; a UNION ALL after it appends.
		if part.op != .Union_All && sqlite_rules_on() do sqlite_compound_sort(tx.store, rows[:], collations)
	}

	if len(stmt.order_by) == 0 && stmt.limit == nil && stmt.offset == nil {
		result := Sql_Result{kind = .Rows}
		result.columns = make([]string, len(first.columns))
		for name, i in first.columns do result.columns[i] = strings.clone(name, context.allocator)
		result.rows = make([][]Value, len(rows))
		copy(result.rows, rows[:])
		resize(&rows, 0)
		return result, ERROR_NONE
	}

	// Tail clauses: materialize the merged rows, then let the select path order
	// and cut them by reading the temporary table.
	name := fmt.aprintf("_union_%d", len(tx.temp_tables), allocator = tx.alloc)
	columns := make([]Column, len(first.columns), tx.alloc)
	for column_name, i in first.columns {
		// Two columns may share a name (`SELECT NULL, NULL`): the table's
		// columns are kept apart, and the answer takes the names back below.
		unique := column_name
		for other in first.columns[:i] {
			if strings.equal_fold(other, column_name) {
				unique = fmt.aprintf("%s:%d", column_name, i + 1, allocator = tx.alloc)
				break
			}
		}
		columns[i] = Column {
			name = strings.clone(unique, tx.alloc),
			type = view_column_type(rows[:], i),
		}
		// The ORDER BY after a compound sorts a column by its collation.
		if i < len(collations) && len(collations[i]) > 0 do columns[i].collation = strings.clone(collations[i], tx.alloc)
	}
	table, table_err := table_create(&Table_Schema{name = name, columns = columns})
	if table_err.kind != .None do return {}, table_err
	for row, i in rows {
		if insert_err := table_insert(table, Row_Id(i + 1), row); insert_err.kind != .None {
			table_destroy(table)
			return {}, insert_err
		}
	}
	append(&tx.temp_tables, table)
	tx.cte_tables[name] = table
	outer := Select_Stmt {
		projections = make([]Select_Item, 1, tx.alloc),
		from        = Table_Ref{name = name},
		order_by    = stmt.order_by,
		limit       = stmt.limit,
		offset      = stmt.offset,
	}
	outer.projections[0] = Select_Item{star = true}
	result, outer_err := sql_exec_select(tx, outer, params)
	if outer_err.kind != .None do return result, outer_err
	for column, i in first.columns {
		if i >= len(result.columns) || result.columns[i] == column do continue
		delete(result.columns[i])
		result.columns[i] = strings.clone(column)
	}
	return result, ERROR_NONE
}

// cte_prefix_enough says the outer query answered as many rows as its LIMIT
// asks for.
@(private)
cte_prefix_enough :: proc(tx: ^Tx, probe: ^Cte_Prefix_Probe, rows: int) -> bool {
	ctx := eval_context(Eval_Ctx{tx = tx, params = probe.params})
	value, value_err := eval_expr(&ctx, probe.outer.limit)
	if value_err.kind != .None {
		error_free(&value_err)
		return false
	}
	limit, ok := value_to_i64(value)
	// A negative LIMIT is none: the whole CTE is read.
	return ok && limit >= 0 && i64(rows) >= limit
}

// RECURSION_LIMIT bounds WITH RECURSIVE: a query that never stops adding rows
// fails after taking that many rows from its queue instead of running forever.
// SQLite has no bound. A connection can lower it (Session.recursion_limit). It was a
// variable of the package that a test lowered to 25 for a moment, and a
// recursive query of another test on another thread failed at 25 steps.
RECURSION_LIMIT :: 1_000_000

// Recursive_Queued is a row waiting in a recursive query's queue, with its
// ORDER BY key when the query has one.
@(private)
Recursive_Queued :: struct {
	values: []Value,
	key:    []u8,
}

// tx_materialize_recursive_cte evaluates `base UNION [ALL] step` as SQLite does
// (https://sqlite.org/lang_with.html): the base's rows go into a queue; each
// row taken from it is added to the answer, and the step runs with the CTE's
// name reading that one row, its rows going into the queue. UNION queues a row
// only once; UNION ALL keeps every row. An ORDER BY makes the queue take the
// smallest row first, and LIMIT and OFFSET count the rows taken, so a LIMIT
// stops a recursion that would not end. The step used to read every row
// accumulated so far, at every step: counting to 3000 read 4.5 million rows
// (50 s), and UNION ALL dropped its duplicates.
@(private)
tx_materialize_recursive_cte :: proc(tx: ^Tx, cte: Cte, params: []Value, probe: ^Cte_Prefix_Probe) -> (^Table, Error) {
	base := cte.select_stmt
	parts := base.compound
	order_by := base.order_by
	limit_expr := base.limit
	offset_expr := base.offset
	base.compound = nil
	base.order_by = nil
	base.limit = nil
	base.offset = nil
	union_all := parts[0].op == .Union_All || parts[0].all
	limit, offset := -1, 0
	ctx := eval_context(Eval_Ctx{tx = tx, params = params})
	if limit_expr != nil {
		value, value_err := eval_expr(&ctx, limit_expr)
		if value_err.kind != .None do return nil, value_err
		parsed, ok := value_to_i64(value)
		if !ok do return nil, errf(.Invalid_Argument, "LIMIT must be an integer")
		// A negative LIMIT is no limit, as in SQLite.
		if parsed >= 0 do limit = int(parsed)
	}
	if offset_expr != nil {
		value, value_err := eval_expr(&ctx, offset_expr)
		if value_err.kind != .None do return nil, value_err
		parsed, ok := value_to_i64(value)
		if !ok do return nil, errf(.Invalid_Argument, "OFFSET must be an integer")
		if parsed > 0 do offset = int(parsed)
	}

	first, first_err := sql_exec_select(tx, base, params)
	if first_err.kind != .None do return nil, first_err
	defer sql_result_destroy(&first)
	if len(first.columns) == 0 do return nil, errf(.Internal, "recursive query without columns")

	columns := make([]Column, len(first.columns), tx.alloc)
	names := make([]string, len(first.columns), tx.alloc)
	for column_name, i in first.columns {
		name := column_name
		if i < len(cte.columns) do name = cte.columns[i]
		names[i] = name
		columns[i] = Column {
			name = strings.clone(name, tx.alloc),
			type = view_column_type(first.rows, i),
		}
	}
	table, table_err := table_create(&Table_Schema {
		name    = strings.clone(cte.name, tx.alloc),
		columns = columns,
		derived = true,
	})
	if table_err.kind != .None do return nil, table_err
	append(&tx.temp_tables, table)
	// The step reads the row taken from the queue through the CTE's name: a
	// table of one row, emptied for each.
	current, current_err := table_create(&Table_Schema {
		name    = strings.clone(cte.name, tx.alloc),
		columns = columns,
	})
	if current_err.kind != .None do return nil, current_err
	append(&tx.temp_tables, current)
	key := strings.clone(cte.name, tx.alloc)
	tx.cte_tables[key] = current
	defer tx.cte_tables[key] = table

	seen := make(map[string]bool)
	queue := make([dynamic]Recursive_Queued)
	head := 0
	defer {
		for k in seen do delete(k)
		delete(seen)
		for queued in queue[head:] {
			free_values(queued.values)
			delete(queued.key)
		}
		delete(queue)
	}
	sequence := Row_Id(0)
	enqueue :: proc(
		ctx: ^Eval_Ctx,
		queue: ^[dynamic]Recursive_Queued,
		seen: ^map[string]bool,
		union_all: bool,
		order_by: []Order_Item,
		names: []string,
		sequence: ^Row_Id,
		values: []Value,
	) {
		if !union_all {
			row_key := encode_output_key(values)
			if row_key in seen^ {
				delete(row_key)
				return
			}
			seen^[row_key] = true
		}
		sequence^ += 1
		queued := Recursive_Queued{values = clone_values(values)}
		// Rows of the same key leave in the order they came: the sequence is
		// the key's last part.
		if len(order_by) > 0 do queued.key = build_order_key(ctx, order_by, nil, queued.values, names, sequence^)
		append(queue, queued)
	}
	for row in first.rows do enqueue(&ctx, &queue, &seen, union_all, order_by, names, &sequence, row)
	if ctx.order_err.kind != .None do return nil, ctx.order_err

	term := parts[0].select_stmt
	term.compound = nil
	term.order_by = nil
	term.limit = nil
	term.offset = nil
	recursion_limit := tx.store != nil && tx_session(tx).recursion_limit > 0 ? tx_session(tx).recursion_limit : RECURSION_LIMIT
	taken, added := 0, 0
	for head < len(queue) {
		if limit >= 0 && added >= limit do break
		if taken >= recursion_limit {
			return nil, errf(.Cancelled, "WITH RECURSIVE %s exceeded %d rows", cte.name, recursion_limit)
		}
		if len(order_by) > 0 {
			// The smallest key goes first; it trades places with the head.
			least := head
			for i in head + 1 ..< len(queue) {
				if string(queue[i].key) < string(queue[least].key) do least = i
			}
			queue[head], queue[least] = queue[least], queue[head]
		}
		row := queue[head]
		head += 1
		taken += 1
		defer {
			free_values(row.values)
			delete(row.key)
		}
		if taken > offset {
			if insert_err := table_insert(table, Row_Id(added + 1), row.values); insert_err.kind != .None {
				return nil, insert_err
			}
			added += 1
			// The outer query on the rows so far, at twice as many rows each
			// time: once it gives its LIMIT's rows, the rest cannot change them.
			if probe != nil && added >= probe.next_check {
				probe.next_check *= 2
				tx.cte_tables[key] = table
				answer, answer_err := sql_exec_select(tx, probe.outer, probe.params)
				tx.cte_tables[key] = current
				if answer_err.kind != .None do return nil, answer_err
				if cte_prefix_enough(tx, probe, len(answer.rows)) {
					probe.result = answer
					probe.done = true
					return table, ERROR_NONE
				}
				sql_result_destroy(&answer)
			}
		}
		table_truncate(current)
		if insert_err := table_insert(current, 1, row.values); insert_err.kind != .None do return nil, insert_err
		result, term_err := sql_exec_select(tx, term, params)
		if term_err.kind != .None do return nil, term_err
		for produced in result.rows do enqueue(&ctx, &queue, &seen, union_all, order_by, names, &sequence, produced)
		sql_result_destroy(&result)
		if ctx.order_err.kind != .None do return nil, ctx.order_err
		// The rows already taken are dropped from the front now and then, so a
		// long recursion does not hold its whole history.
		if head >= 1024 && head * 2 >= len(queue) {
			remove_range(&queue, 0, head)
			head = 0
		}
	}
	return table, ERROR_NONE
}


@(private)
select_has_natural_join :: proc(stmt: Select_Stmt) -> bool {
	for join in stmt.joins do if join.natural do return true
	return false
}

// natural_joins_resolve gives `stmt` with each NATURAL join written as the
// USING over the names the table before it and the joined one share (none
// makes it a cross join), as SQLite reads it.
@(private)
natural_joins_resolve :: proc(tx: ^Tx, stmt: Select_Stmt) -> (Select_Stmt, Error) {
	out := stmt
	out.joins = make([]Join_Clause, len(stmt.joins), tx.alloc)
	copy(out.joins, stmt.joins)
	for &join, i in out.joins {
		if !join.natural do continue
		join.natural = false
		left := i == 0 ? out.from : out.joins[i - 1].table
		left_columns, left_known := relation_columns(tx, &left)
		right_columns, right_known := relation_columns(tx, &join.table)
		if !left_known || !right_known {
			return {}, errf(.Sql_Unsupported, "a NATURAL join needs the columns of both sides")
		}
		shared := make([dynamic]string, 0, 2, tx.alloc)
		for name in left_columns {
			for other in right_columns {
				if strings.equal_fold(name, other) {
					append(&shared, strings.clone(name, tx.alloc))
					break
				}
			}
		}
		join.using_columns = shared[:]
		left_name := len(left.alias) > 0 ? left.alias : left.name
		right_name := len(join.table.alias) > 0 ? join.table.alias : join.table.name
		condition: ^Expr
		for name in shared {
			l := new(Expr, tx.alloc)
			l^ = Column_Expr{table = left_name, name = name}
			r := new(Expr, tx.alloc)
			r^ = Column_Expr{table = right_name, name = name}
			equality := new(Expr, tx.alloc)
			equality^ = Binary_Expr{op = .Eq, left = l, right = r}
			if condition == nil {
				condition = equality
			} else {
				both := new(Expr, tx.alloc)
				both^ = Binary_Expr{op = .And, left = condition, right = equality}
				condition = both
			}
		}
		join.on = condition
		if len(shared) == 0 && join.kind == .Inner do join.kind = .Cross
	}
	return out, ERROR_NONE
}
