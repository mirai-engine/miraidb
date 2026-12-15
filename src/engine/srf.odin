package engine

import "core:strings"

// Set-returning functions in the select list, PostgreSQL's way:
// `SELECT id, unnest(keys) AS k, generate_subscripts(keys, 1) AS n FROM t`
// gives one row per element, the functions of a row advancing together (the
// longest one decides how many rows, the shorter ones give NULL past their
// end). SQLAlchemy reads index and constraint columns with exactly this from
// pg_index.indkey.
//
// The select runs with each function replaced by its array argument, and the
// rows are then expanded. That is only the same answer when nothing in the
// select looks at the expanded rows: a GROUP BY, an aggregate, an ORDER BY, a
// LIMIT, a DISTINCT or a compound is refused instead (an outer query over the
// derived table can do any of those).

// srf_select_split says whether the select list has a set-returning call at
// its top, and returns the select to run with each one replaced by its array,
// with the positions and kinds of the replaced items.
@(private)
srf_select_split :: proc(tx: ^Tx, stmt: Select_Stmt) -> (inner: Select_Stmt, kinds: []u8, found: bool, err: Error) {
	for item in stmt.projections {
		if srf_kind(item.expr) != 0 {
			found = true
			break
		}
	}
	if !found do return stmt, nil, false, ERROR_NONE
	if len(stmt.group_by) > 0 || stmt.having != nil || len(stmt.order_by) > 0 || stmt.limit != nil || stmt.offset != nil ||
	   stmt.is_distinct || len(stmt.distinct_on) > 0 || len(stmt.compound) > 0 {
		return stmt, nil, true, errf(.Sql_Unsupported, "a set-returning function in the select list needs a plain select: put the ORDER BY, GROUP BY, LIMIT or DISTINCT in an outer query")
	}
	inner = stmt
	inner.projections = make([]Select_Item, len(stmt.projections), tx.alloc)
	kinds = make([]u8, len(stmt.projections), tx.alloc)
	for item, i in stmt.projections {
		inner.projections[i] = item
		kind := srf_kind(item.expr)
		if kind == 0 do continue
		if item.star do return stmt, nil, true, errf(.Sql_Unsupported, "a set-returning function cannot be expanded with *")
		call := item.expr^.(Call_Expr)
		want := kind == 'u' ? 1 : 2
		if len(call.args) != want {
			name := kind == 'u' ? "unnest() takes one array" : "generate_subscripts() takes an array and a dimension"
			return stmt, nil, true, errf(.Invalid_Argument, "%s", name)
		}
		kinds[i] = kind
		inner.projections[i].expr = call.args[0]
		// The column keeps the function's name, as PostgreSQL names it.
		if len(item.alias) == 0 do inner.projections[i].alias = kind == 'u' ? "unnest" : "generate_subscripts"
	}
	return inner, kinds, true, ERROR_NONE
}

// srf_kind is 'u' for unnest, 's' for generate_subscripts and 0 for any other
// expression.
@(private)
srf_kind :: proc(expr: ^Expr) -> u8 {
	if expr == nil do return 0
	call, is_call := expr^.(Call_Expr)
	if !is_call do return 0
	name := call.name
	if strings.has_prefix(name, "pg_catalog.") do name = name[len("pg_catalog."):]
	if strings.equal_fold(name, "unnest") do return 'u'
	if strings.equal_fold(name, "generate_subscripts") do return 's'
	return 0
}

// srf_expand turns each row of `result` into as many rows as its longest
// array: an unnest column gives the element, a generate_subscripts column the
// element's subscript from 1, and both NULL past their own array's end.
@(private)
srf_expand :: proc(result: ^Sql_Result, kinds: []u8) {
	rows := make([dynamic][]Value, 0, len(result.rows))
	for row in result.rows {
		count := 0
		for kind, i in kinds {
			if kind == 0 || i >= len(row) do continue
			if row[i].kind == .Array do count = max(count, len(row[i].list))
		}
		for k in 0 ..< count {
			out := make([]Value, len(row))
			for value, i in row {
				kind := i < len(kinds) ? kinds[i] : 0
				switch {
				case kind == 0:
					out[i] = value_clone(value, context.allocator)
				case value.kind != .Array || k >= len(value.list):
					out[i] = value_null()
				case kind == 'u':
					out[i] = value_clone(value.list[k], context.allocator)
				case:
					out[i] = value_int(i64(k + 1))
				}
			}
			append(&rows, out)
		}
		free_values(row)
	}
	delete(result.rows)
	result.rows = rows[:]
	// The rows no longer stand one for one for stored rows.
	delete(result.row_ids)
	result.row_ids = nil
	result.row_bytes = 0
	for row in result.rows {
		for value in row do result.row_bytes += value_wire_size(value)
	}
}
