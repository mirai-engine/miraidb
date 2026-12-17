package engine

import "core:mem"
import "core:strings"
import "core:sync"

// --- Names are resolved before a statement runs (D37) ----------------------
//
// The executor resolves a column reference when it evaluates it against a row,
// so a misspelled name on an empty table used to answer "0 rows" and fail only
// once the table had one: the same statement passed its tests and failed in
// production. SQLite refuses it when the statement is prepared. This pass reads
// the statement against the catalog before it runs, with the scopes the
// executor uses, and refuses a table or a column that is not there.
//
// It refuses only what it is sure of. A reference is unknown -- and allowed --
// when any relation in reach has columns the pass cannot list (a table
// function, an attached or system table, a view or CTE whose columns it cannot
// tell), when it could be a projection alias, or when it names NEW, OLD or
// excluded. A wrong refusal would break a statement that works; a missed one
// leaves the old behaviour.

@(private)
Res_Walk :: struct {
	tx:     ^Tx,
	// alloc holds the names the pass rewrites into the statement: the
	// statement's own arena when it has one.
	alloc:  mem.Allocator,
	scopes: [dynamic]Res_Scope,
	ctes:   [dynamic]Res_Cte,
	depth:  int,
	err:    Error,
	// where_projections are the select list a WHERE may name by its aliases,
	// as SQLite allows, while that WHERE (scope where_scope) is walked.
	where_projections: []Select_Item,
	where_scope:       int,
	// bindings, when given, take the column each reference names among its
	// own query's sources (res_bind_column).
	bindings: ^Statement_Bindings,
	// describe makes the names a select collects the ones the executor gives
	// its result (sql_describe_columns): a `*` leaves out the right side's
	// copy of a USING column, an expression is named as
	// projection_name names it, and what the pass cannot list as the executor
	// would (a NATURAL join, a program's virtual table) leaves it incomplete.
	describe: bool,
}

// Res_Scope is one query's relations and the aliases its projections give,
// which its own clauses (and the queries nested in them) may name.
@(private)
Res_Scope :: struct {
	sources: [dynamic]Res_Source,
	aliases: []string,
	// shared are the columns a JOIN ... USING names, which both sides have
	// without the name being ambiguous; natural is set by a NATURAL JOIN,
	// whose shared columns the pass does not list.
	shared:  [dynamic]string,
	natural: bool,
	// select is the select whose scope this is (Select_Stmt.id), 0 for any
	// other (a write's target): a column of an enclosing query is linked to
	// it, and read from that select's frame at run time.
	select:  Node_Id,
}

// Res_Source is one relation: its name, alias and columns. `known` is false
// when its columns cannot be listed, and then any name may be its.
@(private)
Res_Source :: struct {
	name:    string,
	alias:   string,
	columns: []string,
	known:   bool,
	// table is set for a table of the database: its row id and a full-text
	// table's hidden columns are names too; no_rowid for one WITHOUT ROWID.
	table:   bool,
	no_rowid: bool,
	// qualified_only is set on an upsert's `excluded`: it answers a name
	// written with its qualifier, never a bare one.
	qualified_only: bool,
	// vtab is set for a program's virtual table, whose hidden columns the
	// pass lists.
	vtab:    bool,
	// ident is the schema's identity of a table of the database
	// (Table_Schema.ident), whose columns are `columns` in their order; 0 for
	// anything else, which a link does not name. schema is that table's, read
	// while the resolution runs (a comparison's link takes a column's declared
	// type and collation from it).
	ident:   u32,
	schema:  ^Table_Schema,
}

@(private)
Res_Cte :: struct {
	name:    string,
	columns: []string,
	known:   bool,
}

// sql_resolve_names checks every table and column `statement` names against
// what `tx` sees, and answers the error SQLite gives at prepare for the first
// one that is not there.
sql_resolve_names :: proc(tx: ^Tx, statement: ^Statement, alloc := context.allocator, bindings: ^Statement_Bindings = nil) -> Error {
	if tx == nil || statement == nil do return ERROR_NONE
	resolve_counted.resolutions += 1
	// A statement that writes an attached database names that database's
	// objects: it is checked there, through the transaction that writes it when
	// there is one.
	if schema, object, local, attached := statement_attached_object(statement^); attached {
		if writer, open := tx.attached_txs[schema]; open {
			saved_target := writer.attach_target
			writer.attach_target = object
			defer writer.attach_target = saved_target
			return sql_resolve_names(writer, &local, alloc)
		}
		store := session_attached_get(tx_session(tx), schema)
		if store == nil do return errf(.Table_Not_Found, "unknown database %s", schema)
		reader := tx_begin_read(store)
		defer tx_end(reader)
		reader.attach_parent = tx
		reader.attach_name = schema
		reader.attach_target = object
		return sql_resolve_names(reader, &local, alloc)
	}
	walk := Res_Walk{tx = tx, alloc = alloc, bindings = bindings}
	walk.scopes = make([dynamic]Res_Scope, 0, 4, context.temp_allocator)
	walk.ctes = make([dynamic]Res_Cte, 0, 2, context.temp_allocator)
	res_statement(&walk, statement)
	return walk.err
}

@(private)
res_no_table :: proc(walk: ^Res_Walk, name: string) {
	if walk.err.kind != .None do return
	if walk.tx.store != nil && walk.tx.store.sqlite_names {
		walk.err = errf(.Table_Not_Found, "no such table: %s", name)
	} else {
		walk.err = errf(.Table_Not_Found, "table %s does not exist", name)
	}
}

@(private)
res_no_column :: proc(walk: ^Res_Walk, column: Column_Expr) {
	if walk.err.kind != .None do return
	shown := column.name
	if len(column.table) > 0 do shown = strings.concatenate({column.table, ".", column.name}, context.temp_allocator)
	if walk.tx.store != nil && walk.tx.store.sqlite_names {
		walk.err = errf(.Column_Not_Found, "no such column: %s", shown)
	} else {
		walk.err = errf(.Column_Not_Found, "column %s does not exist", shown)
	}
}

@(private)
res_statement :: proc(walk: ^Res_Walk, statement: ^Statement) {
	#partial switch &s in statement^ {
	case Select_Stmt:
		res_select(walk, &s)
	case With_Stmt:
		res_with(walk, s.ctes, s.recursive, &s.select_stmt)
	case Insert_Stmt:
		base := res_push_ctes(walk, s.ctes, s.ctes_recursive)
		defer resize(&walk.ctes, base)
		res_canonical(walk, &s.table)
		target, found := res_write_target(walk, s.table)
		if !found do return
		if target.known {
			for column in s.columns {
				if !res_has_column(target, column) {
					if walk.tx.store != nil && walk.tx.store.sqlite_names {
						walk.err = errf(.Column_Not_Found, "table %s has no column named %s", s.table, column)
					} else {
						walk.err = errf(.Column_Not_Found, "column %s does not exist in %s", column, s.table)
					}
					return
				}
			}
		}
		for row in s.rows do for expr in row do res_expr(walk, expr)
		if s.has_select do res_select(walk, &s.select_stmt)
		for clause in upsert_clauses(s) {
			if len(clause.assignments) == 0 do continue
			// DO UPDATE reads the target row and the proposed one as excluded.
			scope := Res_Scope{sources = make([dynamic]Res_Source, 0, 2, context.temp_allocator)}
			append(&scope.sources, target)
			excluded := target
			excluded.alias = "excluded"
			excluded.qualified_only = true
			append(&scope.sources, excluded)
			append(&walk.scopes, scope)
			for assignment in clause.assignments do res_expr(walk, assignment.value)
			res_expr(walk, clause.condition)
			pop(&walk.scopes)
		}
	case Update_Stmt:
		base := res_push_ctes(walk, s.ctes, s.ctes_recursive)
		defer resize(&walk.ctes, base)
		res_canonical(walk, &s.table)
		target, found := res_write_target(walk, s.table)
		if !found do return
		target.alias = s.alias
		scope := Res_Scope{sources = make([dynamic]Res_Source, 0, 2, context.temp_allocator)}
		append(&scope.sources, target)
		if len(s.from.name) > 0 || s.from.subquery != nil do res_ref(walk, &scope, &s.from)
		append(&walk.scopes, scope)
		defer pop(&walk.scopes)
		for assignment in s.assignments {
			if target.known && !res_has_column(target, assignment.column) {
				res_no_column(walk, Column_Expr{name = assignment.column})
				return
			}
			res_expr(walk, assignment.value)
		}
		res_expr(walk, s.where_clause)
		res_returning(walk, s.returning)
	case Create_Table_Stmt, Create_View_Stmt, Create_Index_Stmt, Drop_Table_Stmt, Drop_View_Stmt, Drop_Index_Stmt, Create_Trigger_Stmt, Alter_Table_Stmt:
		res_ddl(walk, statement)
	case Delete_Stmt:
		base := res_push_ctes(walk, s.ctes, s.ctes_recursive)
		defer resize(&walk.ctes, base)
		res_canonical(walk, &s.table)
		target, found := res_write_target(walk, s.table)
		if !found do return
		target.alias = s.alias
		scope := Res_Scope{sources = make([dynamic]Res_Source, 0, 2, context.temp_allocator)}
		append(&scope.sources, target)
		if len(s.using_ref.name) > 0 || s.using_ref.subquery != nil do res_ref(walk, &scope, &s.using_ref)
		append(&walk.scopes, scope)
		defer pop(&walk.scopes)
		res_expr(walk, s.where_clause)
		res_returning(walk, s.returning)
	}
}

// res_returning checks an UPDATE's or a DELETE's RETURNING under SQLite's
// names: it sees the target by its own name, not by the statement's alias,
// so `RETURNING z.x` is SQLite's "no such column: z.x" at prepare, also when
// no row matches (DE-116). PostgreSQL reads the alias there, and the
// executor answers it.
@(private)
res_returning :: proc(walk: ^Res_Walk, returning: ^Returning) {
	if returning == nil || walk.err.kind != .None || len(walk.scopes) == 0 do return
	if walk.tx.store == nil || !walk.tx.store.sqlite_names do return
	// The target is the statement's scope's first source; a FROM or USING
	// after it stays in reach.
	top := &walk.scopes[len(walk.scopes) - 1]
	if len(top.sources) == 0 do return
	saved := top.sources[0].alias
	top.sources[0].alias = ""
	defer top.sources[0].alias = saved
	for item in returning.items {
		if item.star || item.expr == nil do continue
		if _, is_star := item.expr^.(Star_Expr); is_star do continue
		res_expr(walk, item.expr)
	}
}

// res_write_target is the table a write names. A name that is not a table may
// still be written through something the pass does not model (a view with a
// trigger), so only a name that is nothing at all is refused.
@(private)
res_write_target :: proc(walk: ^Res_Walk, name: string) -> (Res_Source, bool) {
	if table := tx_table_probe(walk.tx, name); table != nil {
		return res_table_source(table, ""), true
	}
	if _, is_view := view_sql(walk.tx, name); is_view || is_system_table(name) || res_internal(name) || (strings.equal_fold(name, "sqlite_sequence") && sqlite_sequence_exists(walk.tx)) {
		return Res_Source{name = name}, true
	}
	if vtab, is_vtab, _ := vtab_find(walk.tx, name); is_vtab {
		return res_vtab_source(vtab, ""), true
	}
	res_no_table(walk, name)
	return {}, false
}

// res_internal reports a catalog table the engine creates on first use: a
// statement may name it before it exists.
@(private)
res_internal :: proc(name: string) -> bool {
	return engine_table(name)
}

@(private)
res_table_source :: proc(table: ^Table, alias: string) -> Res_Source {
	columns := make([]string, len(table.schema.columns), context.temp_allocator)
	for column, i in table.schema.columns do columns[i] = column.name
	return Res_Source{name = table.schema.name, alias = alias, columns = columns, known = true, table = true, no_rowid = table.schema.without_rowid, ident = table.schema.ident, schema = &table.schema}
}

// res_vtab_source is a program's virtual table: its declared columns, hidden
// ones included, and its row id.
@(private)
res_vtab_source :: proc(vtab: ^Vtab, alias: string) -> Res_Source {
	columns := make([]string, len(vtab.columns), context.temp_allocator)
	for column, i in vtab.columns do columns[i] = column.name
	return Res_Source{name = vtab.name, alias = alias, columns = columns, known = true, table = true, vtab = true}
}

@(private)
res_has_column :: proc(source: Res_Source, name: string) -> bool {
	for column in source.columns do if strings.equal_fold(column, name) do return true
	if source.table {
		// The row id, and a full-text table's score and its own name (`t MATCH`).
		if rowid_alias_name(name) && !source.no_rowid do return true
		if strings.equal_fold(name, "rank") || strings.equal_fold(name, source.name) do return true
	}
	return false
}

@(private)
res_push_ctes :: proc(walk: ^Res_Walk, ctes: []Cte, recursive: bool) -> int {
	base := len(walk.ctes)
	for &cte in ctes {
		// A recursive CTE reads itself: its name is in scope in its own body,
		// with the columns it declares or none known.
		append(&walk.ctes, Res_Cte{name = cte.name, columns = cte.columns, known = len(cte.columns) > 0})
		if !recursive {
			pop(&walk.ctes)
		}
		names := make([dynamic]string, 0, 4, context.temp_allocator)
		complete := res_select(walk, &cte.select_stmt, &names)
		if recursive do pop(&walk.ctes)
		entry := Res_Cte{name = cte.name, columns = cte.columns, known = len(cte.columns) > 0}
		if !entry.known && complete {
			entry.columns = names[:]
			entry.known = true
		}
		append(&walk.ctes, entry)
		if walk.err.kind != .None do break
	}
	return base
}

@(private)
res_with :: proc(walk: ^Res_Walk, ctes: []Cte, recursive: bool, select: ^Select_Stmt, names: ^[dynamic]string = nil) -> bool {
	base := res_push_ctes(walk, ctes, recursive)
	defer resize(&walk.ctes, base)
	if walk.err.kind != .None do return false
	return res_select(walk, select, names)
}

// res_ref adds the relation one FROM or JOIN entry names to `scope`, and
// refuses a name that is no relation at all.
@(private)
res_ref :: proc(walk: ^Res_Walk, scope: ^Res_Scope, ref: ^Table_Ref) {
	source := Res_Source{name = ref.name, alias = ref.alias}
	defer append(&scope.sources, source)
	if ref.subquery != nil {
		names := make([dynamic]string, 0, 4, context.temp_allocator)
		// A LATERAL subquery reads the relations to its left.
		if ref.lateral do append(&walk.scopes, scope^)
		source.known = res_select(walk, ref.subquery, &names)
		if ref.lateral do pop(&walk.scopes)
		// The parser keeps a derived table's name in `name` or `alias`.
		if len(ref.alias) > 0 do source.name = ref.alias
		// `AS v(x, y)` renames its columns, from the first.
		for column, i in ref.columns do if i < len(names) do names[i] = column
		source.columns = names[:]
		return
	}
	if ref.as_of != nil do res_expr(walk, ref.as_of)
	if len(ref.args) > 0 {
		// Arguments of a table function may read the relations to their left.
		append(&walk.scopes, scope^)
		for arg in ref.args do res_expr(walk, arg)
		pop(&walk.scopes)
	}
	for i := len(walk.ctes) - 1; i >= 0; i -= 1 {
		cte := walk.ctes[i]
		if !strings.equal_fold(cte.name, ref.name) do continue
		source.columns = cte.columns
		source.known = cte.known
		return
	}
	own_schema := len(ref.schema) == 0 || strings.equal_fold(ref.schema, "main") || strings.equal_fold(ref.schema, "temp")
	if own_schema do res_canonical(walk, &ref.name)
	if !own_schema {
		// A table of an attached database is listed like one of main, so a
		// WHERE can tell its columns from the select list's aliases.
		if table := res_attached_table(walk.tx, ref.schema, ref.name); table != nil {
			source = res_table_source(table, ref.alias)
			// The executor reads it as `schema.table`, and so may a column.
			source.name = strings.concatenate({ref.schema, ".", table.schema.name}, walk.alloc)
		} else if res_attached_exists(walk.tx, ref.schema) {
			if is_schema, _ := sqlite_schema_name(ref.name); !is_schema {
				res_fail(walk, .Table_Not_Found, "no such table: %s.%s", ref.schema, ref.name)
			}
		}
		return
	}
	if is_json_table_function(ref.name) || is_pragma_function(ref.name) || is_system_table(ref.name) do return
	if pg_relation_known(ref.name) {
		source.columns = pg_relation_column_names(ref.name, walk.alloc)
		source.known = true
		return
	}
	if strings.equal_fold(ref.name, "sqlite_sequence") && tx_table_probe(walk.tx, ref.name) == nil && sqlite_sequence_exists(walk.tx) {
		source.columns = SEQUENCE_COLUMNS
		source.known = true
		return
	}
	if relation, is_catalog := pg_unqualified_relation(walk.tx, ref.name); is_catalog {
		source.columns = pg_relation_column_names(relation, walk.alloc)
		source.known = true
		return
	}
	if is_schema, _ := sqlite_schema_name(ref.name); is_schema && tx_table_probe(walk.tx, ref.name) == nil {
		source.columns = SQLITE_SCHEMA_COLUMNS
		source.known = true
		// sqlite_schema is a table in SQLite: its rows have a rowid, which the
		// shell orders .schema and .dump by.
		source.table = true
		return
	}
	// In an attached database's transaction an unqualified name is main's
	// first, as SQLite resolves it.
	if table := tx_parent_probe(walk.tx, ref.name); table != nil {
		source = res_table_source(table, ref.alias)
		return
	}
	if table := tx_table_probe(walk.tx, ref.name); table != nil {
		// A table given arguments is refused by the executor, in its words.
		if len(ref.args) > 0 do return
		source = res_table_source(table, ref.alias)
		return
	}
	if vtab, is_vtab, vtab_err := vtab_find(walk.tx, ref.name); is_vtab || vtab_err.kind != .None {
		if vtab_err.kind != .None {
			walk.err = vtab_err
			return
		}
		source = res_vtab_source(vtab, ref.alias)
		return
	}
	if sql, found := view_sql(walk.tx, ref.name); found {
		// A view with parameters is read with them; its columns are left unknown.
		if len(ref.args) == 0 do source.columns, source.known = res_view_columns(walk, sql)
		return
	}
	if res_internal(ref.name) do return
	// SQLite looks for a name without a schema in main, temp and then each
	// attached database (DE-23).
	if schema, found := attached_with_table(walk.tx, ref.name); found {
		if table := res_attached_table(walk.tx, schema, ref.name); table != nil {
			source = res_table_source(table, ref.alias)
			source.name = ref.name
			return
		}
	}
	res_no_table(walk, ref.name)
}

// res_view_columns lists a view's columns from its query. A view whose query
// fails here is not this statement's mistake: its columns are just unknown.
@(private)
res_view_columns :: proc(walk: ^Res_Walk, sql: string) -> ([]string, bool) {
	if walk.depth >= VIEW_MAX_DEPTH do return nil, false
	// The resolver's own tree of the view, kept for the generation: what the
	// walk rewrites in it lives in its arena.
	tree, parse_err := tree_parse(walk.tx, .View_Columns, sql)
	if parse_err.kind != .None {
		error_free(&parse_err)
		return nil, false
	}
	defer tree_give(walk.tx, tree)
	query := tree.query
	inner := Res_Walk{tx = walk.tx, depth = walk.depth + 1, alloc = arena_allocator_owned(&query.arena), describe = walk.describe}
	inner.scopes = make([dynamic]Res_Scope, 0, 4, context.temp_allocator)
	inner.ctes = make([dynamic]Res_Cte, 0, 2, context.temp_allocator)
	names := make([dynamic]string, 0, 4, context.temp_allocator)
	complete := false
	#partial switch &s in query.statement {
	case Select_Stmt:
		complete = res_select(&inner, &s, &names)
	case With_Stmt:
		complete = res_with(&inner, s.ctes, s.recursive, &s.select_stmt, &names)
	}
	if !error_drop(inner.err) || !complete do return nil, false
	for &name in names do name = strings.clone(name, context.temp_allocator)
	return names[:], true
}

// res_select checks one query and collects its result column names in
// `names`; it answers whether that list is complete.
@(private)
res_select :: proc(walk: ^Res_Walk, select: ^Select_Stmt, names: ^[dynamic]string = nil) -> bool {
	if walk.err.kind != .None do return false
	if inner := select.inner_ctes; inner != nil {
		base := res_push_ctes(walk, inner.ctes, inner.recursive)
		defer resize(&walk.ctes, base)
		plain := select^
		plain.inner_ctes = nil
		complete := res_select(walk, &plain, names)
		inner_ctes := select.inner_ctes
		select^ = plain
		select.inner_ctes = inner_ctes
		return complete
	}
	scope := Res_Scope{sources = make([dynamic]Res_Source, 0, 2, context.temp_allocator), select = select.id}
	if len(select.from.name) > 0 || select.from.subquery != nil do res_ref(walk, &scope, &select.from)
	for &join in select.joins {
		res_ref(walk, &scope, &join.table)
		if join.natural do scope.natural = true
		for column in join.using_columns {
			if len(scope.shared) == 0 do scope.shared = make([dynamic]string, 0, 2, context.temp_allocator)
			append(&scope.shared, column)
		}
	}
	if walk.err.kind != .None do return false
	// The select list's aliases are names for what comes after it (WHERE,
	// GROUP BY, HAVING, ORDER BY), not for the list itself: `SELECT a AS a FROM
	// v, w` is as ambiguous as `SELECT a FROM v, w`, as SQLite reads it.
	aliases := make([dynamic]string, 0, len(select.projections), context.temp_allocator)
	for item in select.projections do if len(item.alias) > 0 do append(&aliases, item.alias)
	append(&walk.scopes, scope)
	defer pop(&walk.scopes)
	res_star_ambiguous(walk, select, scope)

	complete := true
	for item in select.projections {
		qualifier := ""
		is_star := item.star
		if !is_star && item.expr != nil {
			if star, ok := item.expr^.(Star_Expr); ok {
				is_star = true
				qualifier = star.table
			}
		}
		if !is_star {
			res_expr(walk, item.expr)
			if names != nil do append(names, walk.describe ? res_described_name(walk, item, scope.sources[:]) : res_item_name(item))
			continue
		}
		if walk.describe && scope.natural do complete = false
		for source, index in scope.sources {
			if len(qualifier) > 0 && !res_source_named(source, qualifier) do continue
			if !source.known || walk.describe && source.vtab {
				complete = false
				continue
			}
			if names == nil do continue
			if !walk.describe {
				for column in source.columns do append(names, column)
				continue
			}
			// As expand_projections lists them: a bare `*` does not repeat the
			// right side's USING columns. (Only a virtual table's columns are
			// hidden, and it is left out above.)
			merged: []string
			if len(qualifier) == 0 && index > 0 && index - 1 < len(select.joins) do merged = select.joins[index - 1].using_columns
			for column in source.columns {
				if column_in_names(column, merged) do continue
				append(names, column)
			}
		}
	}
	walk.scopes[len(walk.scopes) - 1].aliases = aliases[:]
	for join in select.joins do res_expr(walk, join.on)
	// A name in WHERE that no source has may be an alias of the select list:
	// the reference becomes the projection's expression, as SQLite reads it.
	saved_projections, saved_scope := walk.where_projections, walk.where_scope
	walk.where_projections, walk.where_scope = select.projections, len(walk.scopes) - 1
	res_expr(walk, select.where_clause)
	walk.where_projections, walk.where_scope = saved_projections, saved_scope
	for expr in select.group_by do res_expr(walk, expr)
	res_expr(walk, select.having)
	// A compound's ORDER BY names the result columns of its first term, which
	// is resolved elsewhere: its terms are checked, its ordering is not.
	if len(select.compound) == 0 {
		for item in select.order_by do res_expr(walk, item.expr)
	}
	res_expr(walk, select.limit)
	res_expr(walk, select.offset)
	for &part in select.compound do res_select(walk, &part.select_stmt)
	return complete && walk.err.kind == .None
}

@(private)
res_item_name :: proc(item: Select_Item) -> string {
	if len(item.alias) > 0 do return item.alias
	if item.expr != nil {
		if column, ok := item.expr^.(Column_Expr); ok do return column.name
	}
	return item.text
}

// res_described_name is the name the executor gives a select item
// (projection_name): its alias, the column it names, or under SQLite's names
// its text, and PostgreSQL's ?column? otherwise.
@(private)
res_described_name :: proc(walk: ^Res_Walk, item: Select_Item, sources: []Res_Source) -> string {
	if len(item.alias) > 0 do return item.alias
	if item.expr != nil {
		if column, ok := item.expr^.(Column_Expr); ok {
			// As projection_rowid_name: the rowid of a table with an INTEGER
			// PRIMARY KEY is named by the key.
			if walk.tx.store != nil && walk.tx.store.sqlite_names {
				for source in sources {
					if len(column.table) > 0 && !res_source_named(source, column.table) do continue
					if name, renamed := rowid_result_name(source.schema, column.name); renamed do return name
					break
				}
			}
			return column.name
		}
	}
	if walk.tx.store != nil && walk.tx.store.sqlite_names && len(item.text) > 0 do return item.text
	return "?column?"
}

@(private)
res_source_named :: proc(source: Res_Source, name: string) -> bool {
	return qualifier_names(name, source.name, source.alias)
}

// res_star_ambiguous is SQLite's refusal of a bare `*` over one table named
// twice with nothing to tell the two apart: its first column has two owners of
// one name (`ambiguous column name: main.v.a`). Under the engine's names the
// query reads both copies.
@(private)
res_star_ambiguous :: proc(walk: ^Res_Walk, select: ^Select_Stmt, scope: Res_Scope) {
	if !walk.tx.store.sqlite_names || walk.err.kind != .None do return
	bare_star := false
	for item in select.projections {
		if item.star {
			bare_star = true
			break
		}
		if item.expr != nil {
			if star, ok := item.expr^.(Star_Expr); ok && len(star.table) == 0 {
				bare_star = true
				break
			}
		}
	}
	if !bare_star do return
	for a, i in scope.sources {
		if !a.known || !a.table || len(a.columns) == 0 do continue
		for b in scope.sources[i + 1:] {
			if !b.known || !b.table do continue
			if !strings.equal_fold(a.name, b.name) do continue
			if len(a.alias) > 0 || len(b.alias) > 0 do continue
			walk.err = errf(.Column_Not_Found, "ambiguous column name: main.%s.%s", a.name, a.columns[0])
			return
		}
	}
}

// res_column decides one column reference, innermost scope first.
@(private)
res_column :: proc(walk: ^Res_Walk, column: Column_Expr) {
	if len(column.table) > 0 {
		// NEW and OLD in a trigger body, excluded in an upsert.
		for special in ([]string{"new", "old", "excluded"}) {
			if !strings.equal_fold(column.table, special) do continue
			if special != "excluded" do res_bind_trigger_column(walk, column, special == "new")
			return
		}
		for i := len(walk.scopes) - 1; i >= 0; i -= 1 {
			for source, from in walk.scopes[i].sources {
				if !res_source_named(source, column.table) do continue
				if !source.known || res_has_column(source, column.name) {
					res_bind_column(walk, column, source, from, res_link_scope(walk, i))
					return
				}
				res_no_column(walk, column)
				return
			}
		}
		// The qualifier names nothing in reach: a relation the pass could not
		// list may still answer to it.
		if res_any_unknown(walk) do return
		res_no_column(walk, column)
		return
	}
	for i := len(walk.scopes) - 1; i >= 0; i -= 1 {
		scope := walk.scopes[i]
		// A real column wins over a row id's name (rowid, oid, _rowid_) and a
		// full-text table's own names: only one of a kind can be ambiguous.
		matches, real := 0, 0
		found_at := -1
		for source, from in scope.sources {
			if source.qualified_only do continue
			if !source.known do return
			if !res_has_column(source, column.name) do continue
			matches += 1
			for name in source.columns do if strings.equal_fold(name, column.name) {
				real += 1
				found_at = from
				break
			}
		}
		if real > 0 do matches = real
		for alias in scope.aliases do if strings.equal_fold(alias, column.name) do return
		if matches == 0 do continue
		// One source has the name, of its own query, not shared by a join: the
		// run reads that source's column.
		if real == 1 && matches == 1 && !scope.natural {
			shared := false
			for name in scope.shared do if strings.equal_fold(name, column.name) do shared = true
			if !shared do res_bind_column(walk, column, scope.sources[found_at], found_at, res_link_scope(walk, i))
		}
		// Two relations of one query that both have the name make it ambiguous
		// at prepare, as in SQLite; a USING or NATURAL column is the join's.
		if matches > 1 && walk.tx.store.sqlite_names && !scope.natural && walk.err.kind == .None {
			shared := false
			for name in scope.shared do if strings.equal_fold(name, column.name) do shared = true
			if !shared do walk.err = errf(.Column_Not_Found, "ambiguous column name: %s", column.name)
		}
		return
	}
	res_no_column(walk, column)
}

// res_attached_table is table `name` of attached database `schema` as the
// transaction would read it, or nil: through the transaction that writes
// that database, else the database's own committed table.
@(private)
res_attached_table :: proc(tx: ^Tx, schema, name: string) -> ^Table {
	for attached_name, writer in tx.attached_txs {
		if !strings.equal_fold(attached_name, schema) do continue
		for candidate in tx_table_names(writer, context.temp_allocator) {
			if strings.equal_fold(candidate, name) do return tx_table_probe(writer, candidate)
		}
		return nil
	}
	if attached, found := session_attached_find(tx_session(tx), schema); found && attached != nil {
		sync.shared_lock(&attached.mutex)
		defer sync.shared_unlock(&attached.mutex)
		for candidate, table in attached.tables {
			if strings.equal_fold(candidate, name) && !engine_table(candidate) do return table
		}
		return nil
	}
	return nil
}

// res_attached_exists says `schema` names an attached database.
@(private)
res_attached_exists :: proc(tx: ^Tx, schema: string) -> bool {
	_, found := session_attached_find(tx_session(tx), schema)
	return found
}

// res_where_alias replaces a WHERE's reference to a select-list alias with
// the expression it names, when no source of the query has the name.
@(private)
res_where_alias :: proc(walk: ^Res_Walk, expr: ^Expr, column: Column_Expr) -> bool {
	if walk.where_projections == nil || len(column.table) > 0 do return false
	if walk.where_scope != len(walk.scopes) - 1 do return false
	scope := walk.scopes[walk.where_scope]
	for source in scope.sources {
		if !source.known || res_has_column(source, column.name) do return false
	}
	for item in walk.where_projections {
		if len(item.alias) == 0 || !strings.equal_fold(item.alias, column.name) || item.expr == nil do continue
		if expr_is_aggregate(item.expr) {
			if walk.err.kind == .None {
				name := column.name
				if call, is_call := item.expr^.(Call_Expr); is_call do name = call.name
				walk.err = errf(.Invalid_Argument, "misuse of aggregate: %s()", name)
			}
			return true
		}
		expr^ = item.expr^
		res_expr(walk, expr)
		return true
	}
	return false
}

@(private)
res_any_unknown :: proc(walk: ^Res_Walk) -> bool {
	for scope in walk.scopes {
		for source in scope.sources do if !source.known do return true
	}
	return false
}

@(private)
res_expr :: proc(walk: ^Res_Walk, expr: ^Expr) {
	// A chain of binary operators (`a OR b OR c ...`, a long `||`) is built
	// left-deep without the parser nesting, so it can be thousands deep: the
	// left side is walked in a loop, not by recursion.
	// A comparison in the chain is linked once both its sides are resolved,
	// after the walk reaches the chain's leftmost operand (res_bind_compare).
	expr := expr
	compares: [dynamic]^Expr
	for expr != nil && walk.err.kind == .None {
		binary, is_binary := expr^.(Binary_Expr)
		if !is_binary do break
		res_expr(walk, binary.right)
		if walk.bindings != nil && binary_compares(binary.op) {
			if compares == nil do compares = make([dynamic]^Expr, 0, 4, context.temp_allocator)
			append(&compares, expr)
		}
		expr = binary.left
	}
	defer if walk.err.kind == .None {
		for i := len(compares) - 1; i >= 0; i -= 1 do res_bind_compare(walk, compares[i]^.(Binary_Expr))
	}
	if expr == nil || walk.err.kind != .None do return
	switch e in expr^ {
	case Literal_Expr, Param_Expr, Star_Expr:
	case Column_Expr:
		if res_where_alias(walk, expr, e) do return
		res_column(walk, e)
	case Binary_Expr:
		// Not reached: the loop above walks every binary operator.
		res_expr(walk, e.left)
		res_expr(walk, e.right)
	case Unary_Expr:
		res_expr(walk, e.operand)
	case Is_Null_Expr:
		res_expr(walk, e.operand)
	case Between_Expr:
		res_expr(walk, e.operand)
		res_expr(walk, e.low)
		res_expr(walk, e.high)
		res_link_compare(walk, e.low_id, e.operand, e.low)
		res_link_compare(walk, e.high_id, e.operand, e.high)
	case In_Expr:
		res_expr(walk, e.operand)
		for item in e.items do res_expr(walk, item)
		if e.subquery != nil do res_select(walk, e.subquery)
		// The operand's collation alone decides, as eval_expr reads it.
		res_link_compare(walk, e.id, e.operand, nil)
	case Call_Expr:
		if limit := tx_session(walk.tx).function_arg_limit; limit > 0 && len(e.args) > limit && walk.err.kind == .None {
			walk.err = errf(.Invalid_Argument, "too many arguments on function %s", e.name)
		}
		if walk.tx.store.sqlite_names && walk.err.kind == .None do res_function(walk, e)
		res_bind_call(walk, e)
		for arg in e.args do res_expr(walk, arg)
		res_expr(walk, e.filter)
		for item in e.order_by do res_expr(walk, item.expr)
	case Window_Expr:
		for arg in e.args do res_expr(walk, arg)
		res_expr(walk, e.filter)
		for part in e.partition do res_expr(walk, part)
		for item in e.order_by do res_expr(walk, item.expr)
	case Like_Expr:
		res_expr(walk, e.operand)
		res_expr(walk, e.pattern)
	case Match_Expr:
		res_expr(walk, e.operand)
		res_expr(walk, e.pattern)
	case Cast_Expr:
		res_expr(walk, e.operand)
	case Collate_Expr:
		res_expr(walk, e.operand)
		// A collation nobody knows is refused at prepare, as in SQLite; a
		// program may register it then (collation_needed).
		if len(e.name) > 0 && !collation_is_builtin(e.name) {
			if _, found := session_collation(tx_session(walk.tx), walk.tx.store, e.name); !found && walk.err.kind == .None {
				if walk.tx.store != nil && walk.tx.store.sqlite_names {
					walk.err = errf(.Invalid_Argument, "no such collation sequence: %s", e.name)
				} else {
					walk.err = errf(.Invalid_Argument, "no such collation: %s", e.name)
				}
			}
		}
	case Subquery_Expr:
		if e.select != nil do res_select(walk, e.select)
	case Case_Expr:
		res_expr(walk, e.operand)
		for branch in e.branches {
			res_expr(walk, branch.condition)
			res_expr(walk, branch.result)
		}
		res_expr(walk, e.fallback)
	}
}

// Sqlite_Function_Arity is one row of SQLITE_FUNCTION_ARITIES.
Sqlite_Function_Arity :: struct {
	name:   string,
	counts: u16,
}

// sqlite_function_arity looks a lower-case name up in SQLite's functions.
sqlite_function_arity :: proc(name: string) -> (counts: u16, known: bool) {
	low, high := 0, len(SQLITE_FUNCTION_ARITIES)
	for low < high {
		middle := (low + high) / 2
		order := text_compare(SQLITE_FUNCTION_ARITIES[middle].name, name)
		if order == 0 do return SQLITE_FUNCTION_ARITIES[middle].counts, true
		if order < 0 {
			low = middle + 1
		} else {
			high = middle
		}
	}
	return 0, false
}

// res_function refuses at prepare, as SQLite does, a call to a function no
// one has and a call with a count of arguments its function does not take:
// SQLite's functions take the counts SQLite's do (function_table.odin), a
// program's the counts it registered, and a function only the engine has
// whatever its own check allows when it runs.
@(private)
res_function :: proc(walk: ^Res_Walk, e: Call_Expr) {
	if e.name == RAISE_CALL {
		if !walk.tx.trigger_active do walk.err = errf(.Sql_Syntax, "RAISE() may only be used within a trigger-program")
		return
	}
	store := walk.tx.store
	session := tx_session(walk.tx)
	count := e.star ? 0 : len(e.args)
	if _, found, _ := session_function(session, store, e.name, count); found do return
	if _, found := session_aggregate(session, store, e.name, count); found do return
	lower := strings.to_lower(e.name, context.temp_allocator)
	if mask, known := sqlite_function_arity(lower); known {
		bit := u16(1) << uint(min(count, 8))
		if mask & bit == 0 do walk.err = errf(.Invalid_Argument, "wrong number of arguments to function %s()", e.name)
		return
	}
	if function_named(registries_of(session, store), e.name) {
		walk.err = errf(.Invalid_Argument, "wrong number of arguments to function %s()", e.name)
		return
	}
	for name in ENGINE_FUNCTION_NAMES do if name == lower do return
	if builtin_aggregate_name(lower) do return
	walk.err = errf(.Sql_Unsupported, "no such function: %s", e.name)
}

// --- DDL -------------------------------------------------------------------
//
// SQLite refuses at prepare a CREATE of a name that exists, a DROP of one
// that does not or of the wrong kind, and an index or trigger on a table that
// is not there. These are the same checks, in SQLite's words.

@(private)
res_fail :: proc(walk: ^Res_Walk, kind: Error_Kind, format: string, args: ..any) {
	if walk.err.kind != .None do return
	walk.err = errf(kind, format, ..args)
}

// res_relation_kind says what a name is: a table (any kind of it), a view, or
// nothing.
@(private)
res_relation_kind :: proc(walk: ^Res_Walk, name: string) -> string {
	if tx_table_probe(walk.tx, name) != nil do return "table"
	if _, is_view := view_sql(walk.tx, name); is_view do return "view"
	if _, is_virtual := fts_virtual_lookup(walk.tx, name); is_virtual do return "table"
	if _, is_vtab, _ := vtab_find(walk.tx, name); is_vtab do return "table"
	// Under SQLite's rules a name is the same whatever its case.
	if spelled, kind := res_spelling(walk, name); len(spelled) > 0 do return kind
	return ""
}

// res_spelling finds the table or view a name means without regard to case,
// as SQLite matches names, under SQLite's rules: its stored spelling and kind.
@(private)
res_spelling :: proc(walk: ^Res_Walk, name: string) -> (spelled: string, kind: string) {
	if walk.tx.store == nil || !walk.tx.store.sqlite_rules do return "", ""
	for candidate in tx_table_names(walk.tx, context.temp_allocator) {
		if !res_internal(candidate) && strings.equal_fold(candidate, name) do return candidate, "table"
	}
	for view in tx_views(walk.tx, context.temp_allocator) {
		if strings.equal_fold(view[0], name) do return view[0], "view"
	}
	return "", ""
}

// res_alloc is where rewritten names live: a walk made without one (a view's
// columns, a relation's) uses the context's.
@(private)
res_alloc :: proc(walk: ^Res_Walk) -> mem.Allocator {
	return walk.alloc.procedure != nil ? walk.alloc : context.allocator
}

// res_canonical rewrites a table or view name to its stored spelling, so the
// statement reaches it whatever case it was written in.
@(private)
res_canonical :: proc(walk: ^Res_Walk, name: ^string) {
	if walk.tx.store == nil || !walk.tx.store.sqlite_rules || len(name^) == 0 do return
	if tx_table_probe(walk.tx, name^) != nil do return
	if _, is_view := view_sql(walk.tx, name^); is_view do return
	if spelled, _ := res_spelling(walk, name^); len(spelled) > 0 && spelled != name^ {
		name^ = strings.clone(spelled, res_alloc(walk))
	}
}

// res_canonical_index rewrites an index name to its stored spelling.
@(private)
res_canonical_index :: proc(walk: ^Res_Walk, name: ^string) {
	if walk.tx.store == nil || !walk.tx.store.sqlite_rules do return
	spelled := ""
	for _, table in walk.tx.store.tables {
		for index in table.schema.indexes do if strings.equal_fold(index.name, name^) do spelled = index.name
	}
	for op in walk.tx.state.index_ops {
		if strings.equal_fold(op.index.name, name^) do spelled = op.drop ? "" : op.index.name
	}
	if len(spelled) > 0 && spelled != name^ do name^ = strings.clone(spelled, res_alloc(walk))
}

// res_index_exists answers whether the transaction sees index `name`: one in
// the catalog that it did not drop, or one it created itself.
@(private)
res_index_exists :: proc(walk: ^Res_Walk, name: string) -> bool {
	found := false
	// The tables as the transaction sees them: one it dropped takes its
	// indexes with it, and one it made or altered has its own.
	for table_name in tx_table_names(walk.tx, context.temp_allocator) {
		table := tx_table_probe(walk.tx, table_name)
		if table == nil do continue
		for index in table.schema.indexes do if strings.equal_fold(index.name, name) do found = true
	}
	for op in walk.tx.state.index_ops {
		if strings.equal_fold(op.index.name, name) do found = !op.drop
	}
	return found
}

// res_trigger_exists finds a trigger by name, whatever its case.
@(private)
res_trigger_exists :: proc(walk: ^Res_Walk, name: string) -> bool {
	if tx_table_probe(walk.tx, TRIGGER_TABLE) == nil do return false
	result, err := sql_execute_in_tx_params(walk.tx, "SELECT 1 FROM _triggers WHERE lower(name) = lower(?)", []Value{value_string(name)})
	if err.kind != .None {
		error_free(&err)
		return false
	}
	defer sql_result_destroy(&result)
	return len(result.rows) > 0
}

@(private)
res_ddl :: proc(walk: ^Res_Walk, statement: ^Statement) {
	#partial switch &s in statement^ {
	case Create_Table_Stmt:
		if !s.if_not_exists {
			if kind := res_relation_kind(walk, s.name); len(kind) > 0 {
				res_fail(walk, .Table_Exists, "%s %s already exists", kind, s.name)
				return
			}
		}
		if s.as_select != nil {
			names := make([dynamic]string, 0, 4, context.temp_allocator)
			res_select(walk, s.as_select, &names)
			return
		}
		for column, i in s.columns {
			for other in s.columns[:i] {
				if strings.equal_fold(other.name, column.name) {
					res_fail(walk, .Invalid_Argument, "duplicate column name: %s", column.name)
					return
				}
			}
			if len(column.collation) > 0 && !collation_is_builtin(column.collation) {
				if _, found := session_collation(tx_session(walk.tx), walk.tx.store, column.collation); !found {
					res_fail(walk, .Invalid_Argument, "no such collation sequence: %s", column.collation)
					return
				}
			}
			if s.strict {
				if _, known := sqlite_strict_type(column.declared); !known {
					res_fail(walk, .Invalid_Argument, "unknown datatype for %s.%s: \"%s\"", s.name, column.name, column.declared)
					return
				}
			}
		}
		if s.without_rowid {
			has_key := false
			for column in s.columns do if column.primary do has_key = true
			for constraint in s.constraints do if constraint.primary do has_key = true
			if !has_key do res_fail(walk, .Invalid_Argument, "PRIMARY KEY missing on table %s", s.name)
		}
	case Create_View_Stmt:
		if s.if_not_exists || s.or_replace do return
		if kind := res_relation_kind(walk, s.name); len(kind) > 0 {
			res_fail(walk, .Table_Exists, "%s %s already exists", kind, s.name)
		}
	case Create_Index_Stmt:
		res_canonical(walk, &s.table)
		if !s.if_not_exists && res_index_exists(walk, s.name) {
			res_fail(walk, .Table_Exists, "index %s already exists", s.name)
			return
		}
		table := tx_table_probe(walk.tx, s.table)
		if table == nil {
			res_fail(walk, .Table_Not_Found, "no such table: main.%s", s.table)
			return
		}
		for column in s.columns {
			// An expression term has no column name.
			if len(column) == 0 do continue
			if _, found := schema_column_index(&table.schema, column); !found {
				res_fail(walk, .Column_Not_Found, "no such column: %s", column)
				return
			}
		}
	case Drop_Table_Stmt:
		res_canonical(walk, &s.name)
		kind := res_relation_kind(walk, s.name)
		if kind == "view" {
			res_fail(walk, .Invalid_Argument, "use DROP VIEW to delete view %s", s.name)
		} else if len(kind) == 0 && !s.if_exists && !res_internal(s.name) {
			res_fail(walk, .Table_Not_Found, "no such table: %s", s.name)
		}
	case Drop_View_Stmt:
		res_canonical(walk, &s.name)
		kind := res_relation_kind(walk, s.name)
		if kind == "table" {
			res_fail(walk, .Invalid_Argument, "use DROP TABLE to delete table %s", s.name)
		} else if len(kind) == 0 && !s.if_exists {
			res_fail(walk, .Table_Not_Found, "no such view: %s", s.name)
		}
	case Drop_Index_Stmt:
		res_canonical_index(walk, &s.name)
		if !s.if_exists && !res_index_exists(walk, s.name) {
			res_fail(walk, .Index_Not_Found, "no such index: %s", s.name)
		}
	case Create_Trigger_Stmt:
		res_canonical(walk, &s.table)
		if kind := res_relation_kind(walk, s.table); kind != "table" && kind != "view" {
			res_fail(walk, .Table_Not_Found, "no such table: main.%s", s.table)
			return
		}
		// Under SQLite's rules a trigger's name is taken once (whatever its
		// case); the engine's own rules let CREATE TRIGGER replace one.
		if walk.tx.store.sqlite_names && !s.if_not_exists && res_trigger_exists(walk, s.name) {
			res_fail(walk, .Table_Exists, "trigger %s already exists", s.name)
		}
	case Alter_Table_Stmt:
		res_canonical(walk, &s.table)
		table := tx_table_probe(walk.tx, s.table)
		if table == nil && res_relation_kind(walk, s.table) == "table" do return
		if table == nil {
			res_fail(walk, .Table_Not_Found, "no such table: %s", s.table)
			return
		}
		// A new name another table, view or index has is refused, in SQLite's
		// words; one that starts with sqlite_ is SQLite's own.
		if len(s.rename_to) > 0 && len(s.rename_column) == 0 && !strings.equal_fold(s.rename_to, s.table) {
			if walk.tx.store.sqlite_names && len(s.rename_to) >= 7 && strings.equal_fold(s.rename_to[:7], "sqlite_") {
				res_fail(walk, .Invalid_Argument, "object name reserved for internal use: %s", s.rename_to)
				return
			}
			if len(res_relation_kind(walk, s.rename_to)) > 0 || res_index_exists(walk, s.rename_to) {
				res_fail(walk, .Table_Exists, "there is already another table or index with this name: %s", s.rename_to)
				return
			}
		}
		if len(s.column.name) > 0 && len(s.rename_to) == 0 && len(s.drop_column) == 0 && len(s.alter_column) == 0 {
			if _, found := schema_column_index(&table.schema, s.column.name); found {
				res_fail(walk, .Invalid_Argument, "duplicate column name: %s", s.column.name)
			}
		}
	}
}

// relation_columns are the column names one FROM or JOIN entry has, as the
// name pass sees them; false when they cannot be listed.
relation_columns :: proc(tx: ^Tx, ref: ^Table_Ref) -> ([]string, bool) {
	walk := Res_Walk{tx = tx}
	walk.scopes = make([dynamic]Res_Scope, 0, 2, context.temp_allocator)
	walk.ctes = make([dynamic]Res_Cte, 0, 1, context.temp_allocator)
	scope := Res_Scope{sources = make([dynamic]Res_Source, 0, 1, context.temp_allocator)}
	res_ref(&walk, &scope, ref)
	if walk.err.kind != .None || len(scope.sources) == 0 || !scope.sources[0].known do return nil, false
	source := scope.sources[0]
	// A table's own name, the row id and hidden columns are not columns a
	// natural join compares.
	if tx_table := tx_table_probe(tx, ref.name); tx_table != nil && ref.subquery == nil {
		names := make([dynamic]string, 0, len(tx_table.schema.columns), context.temp_allocator)
		for column in tx_table.schema.columns do if !column.hidden do append(&names, column.name)
		return names[:], true
	}
	return source.columns, true
}

// res_bind_column links a reference to the column of `source` it names, the
// FROM item `from` of its own query (Statement_Bindings), when the source is a
// table of the database and the name one of its columns (not its rowid, rank
// or own name).
@(private)
res_bind_column :: proc(walk: ^Res_Walk, column: Column_Expr, source: Res_Source, from: int, scope: Res_Link_Scope) {
	bindings := walk.bindings
	if bindings == nil || !scope.ok || source.ident == 0 || column.id <= bindings.base || from > int(max(u16)) do return
	local := column.id - bindings.base
	if local >= Node_Id(len(bindings.columns)) do return
	for name, position in source.columns {
		if !strings.equal_fold(name, column.name) do continue
		bindings.columns[local] = Column_Binding{ident = source.ident, from = u16(from), column = i32(position), scope = scope.select}
		return
	}
}

// res_bind_trigger_column links a NEW or OLD reference of a trigger's body to
// its column in the schema of the table the trigger fires for: the body is
// resolved while the trigger runs, and kept by that table (Tree_Use.Trigger_Body).
// A column the table has not is left unlinked, for the run to refuse by name.
@(private)
res_bind_trigger_column :: proc(walk: ^Res_Walk, column: Column_Expr, is_new: bool) {
	bindings := walk.bindings
	if bindings == nil || !walk.tx.trigger_active || column.id <= bindings.base do return
	schema := &walk.tx.trigger_schema
	if schema.ident == 0 do return
	local := column.id - bindings.base
	if local >= Node_Id(len(bindings.columns)) do return
	position, found := schema_column_index(schema, column.name)
	if !found do return
	bindings.columns[local] = Column_Binding {
		ident  = schema.ident,
		from   = is_new ? TRIGGER_NEW_FROM : TRIGGER_OLD_FROM,
		column = i32(position),
	}
}

// Res_Link_Scope is where a linked column's row comes from: the reference's
// own query (`select` 0), or the frame of the enclosing select `select`.
@(private)
Res_Link_Scope :: struct {
	select: Node_Id,
	ok:     bool,
}

// res_link_scope is the link scope of a name found in scope `i`: the
// reference's own query when it is the innermost, else the enclosing select,
// which a link can name only when it is a select of a number of its own.
@(private)
res_link_scope :: proc(walk: ^Res_Walk, i: int) -> Res_Link_Scope {
	if i == len(walk.scopes) - 1 do return {ok = true}
	select := walk.scopes[i].select
	return {select = select, ok = select != 0}
}

// res_bind_call links a call to what it reaches (Call_Link), deciding once
// what eval_call works out by name at every row: whether it aggregates, which
// program's function answers before a builtin, and the builtin's dispatch name.
// What is decided at run time instead (a virtual table's overload, which
// depends on the first argument's table) is still checked there. A call that
// eval_call takes elsewhere before its dispatch keeps no link.
@(private)
res_bind_call :: proc(walk: ^Res_Walk, e: Call_Expr) {
	bindings := walk.bindings
	if bindings == nil || e.id <= bindings.base do return
	local := e.id - bindings.base
	if local >= Node_Id(len(bindings.calls)) do return
	if e.name == ROW_VALUE_CALL || e.name == RAISE_CALL do return
	if e.filter != nil || len(e.order_by) > 0 || scalar_minmax(e) do return
	if strings.equal_fold(e.name, "grouping") || strings.equal_fold(e.name, "grouping_id") do return
	store := walk.tx.store
	session := tx_session(walk.tx)
	// A program's aggregate is found by its name, and arity, as before.
	if session_has_aggregate(session, store, e.name) do return
	if builtin_aggregate_name(e.name) {
		bindings.calls[local] = Call_Link{kind = .Aggregate, lowered = strings.to_lower(e.name, res_alloc(walk))}
		return
	}
	if e.star do return
	link := Call_Link{kind = .Builtin}
	if def, found, _ := session_function(session, store, e.name, len(e.args)); found && def.overrides {
		link = Call_Link{kind = .Host, host = def}
	} else if json_call_name(e.name) {
		link.kind = .Json
	} else if db_time_has_functions(e.name) {
		link.kind = .Time
	} else {
		alloc := res_alloc(walk)
		link.lowered = strings.to_lower(e.name, alloc)
		link.dispatch = builtin_dispatch_name(link.lowered)
	}
	bindings.calls[local] = link
}

// res_bind_compare links a comparison to the collation and affinities its
// operands give it (Compare_Link), decided as eval_expr decides them at every
// row: the collation by SQLite's precedence (collation_precedence), each
// side's affinity from its column's declared type. A side that names a column without a link of its own (an
// enclosing query's, a view's) leaves the comparison without one.
@(private)
res_bind_compare :: proc(walk: ^Res_Walk, e: Binary_Expr) {
	res_link_compare(walk, e.id, e.left, e.right)
}

// res_link_compare links the comparison numbered `id` of `left` with `right`
// (nil for none: an IN's operand, whose collation alone decides), as
// res_bind_compare does a comparison operator's.
@(private)
res_link_compare :: proc(walk: ^Res_Walk, id: Node_Id, left_expr, right_expr: ^Expr) {
	bindings := walk.bindings
	if bindings == nil || id <= bindings.base || len(walk.scopes) == 0 do return
	local := id - bindings.base
	if local >= Node_Id(len(bindings.compares)) do return
	Side :: struct {
		explicit:  string,
		collated:  bool,
		declared:  string,
		affinity:  Column_Affinity,
		column:    Node_Id,
	}
	side :: proc(walk: ^Res_Walk, expr: ^Expr) -> (out: Side, ok: bool) {
		if expr == nil do return {}, true
		operand := expr
		if collate, is_collate := operand^.(Collate_Expr); is_collate {
			out.explicit, out.collated = collate.name, true
			operand = collate.operand
		}
		if cast_expr, is_cast := operand^.(Cast_Expr); is_cast {
			if len(cast_expr.type_name) > 0 && walk.tx.store != nil && walk.tx.store.sqlite_rules {
				out.affinity = declared_affinity(sqlite_affinity_type(cast_expr.type_name))
			}
			return out, true
		}
		column, is_column := operand^.(Column_Expr)
		if !is_column do return out, true
		bindings := walk.bindings
		if column.id <= bindings.base do return {}, false
		local := column.id - bindings.base
		if local >= Node_Id(len(bindings.columns)) do return {}, false
		binding := bindings.columns[local]
		// A column of an enclosing query is read from its frame: the
		// comparison is worked out by name.
		if binding.column < 0 || binding.scope != 0 do return {}, false
		scope := &walk.scopes[len(walk.scopes) - 1]
		if int(binding.from) >= len(scope.sources) do return {}, false
		schema := scope.sources[binding.from].schema
		if schema == nil || schema.ident != binding.ident || int(binding.column) >= len(schema.columns) do return {}, false
		declared := schema.columns[binding.column]
		out.declared = declared.collation
		out.affinity = declared_affinity(declared.type)
		out.column = column.id
		return out, true
	}
	left, left_ok := side(walk, left_expr)
	right, right_ok := side(walk, right_expr)
	if !left_ok || !right_ok do return
	name := collation_precedence(
		{explicit = left.explicit, collated = left.collated, column = left.column != 0, declared = left.declared},
		{explicit = right.explicit, collated = right.collated, column = right.column != 0, declared = right.declared},
	)
	ref, known := collation_ref(walk.tx.store, name)
	if !known do return
	bindings.compares[local] = Compare_Link {
		linked         = true,
		collation      = ref,
		left_affinity  = left.affinity,
		right_affinity = right.affinity,
		left_column    = left.column,
		right_column   = right.column,
		named          = len(name) > 0,
	}
}

// binary_compares says the operator compares its operands, under a collation
// and their affinities.
binary_compares :: #force_inline proc(op: Binary_Op) -> bool {
	#partial switch op {
	case .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .Is, .Is_Not:
		return true
	}
	return false
}
