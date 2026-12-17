package engine

import "core:mem"
import "core:mem/virtual"
import "core:sync"

// --- Expressions -----------------------------------------------------------

Binary_Op :: enum u8 {
	Add,
	Sub,
	Mul,
	Div,
	Mod,
	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
	And,
	Or,
	Concat,
	// Is and Is_Not compare with NULL as an ordinary value: `NULL IS NULL` is true
	// and `1 IS NOT NULL` is true, where `=` would answer NULL. `IS [NOT] DISTINCT
	// FROM` parses to them.
	Is,
	Is_Not,
	// The bitwise operators work on 64-bit integers, as SQLite's do.
	Bit_And,
	Bit_Or,
	Shift_Left,
	Shift_Right,
}

Unary_Op :: enum u8 {
	Neg,
	Plus,
	Not,
	Bit_Not,
	// Is_True and Is_False are `x IS TRUE` and `x IS FALSE`: the truth of x,
	// false for NULL, never NULL. They were `x IS 1` and `x IS 0`, so 5 IS TRUE
	// was false (AUDIT-16 SQL-4). `IS NOT TRUE` is NOT over Is_True.
	Is_True,
	Is_False,
}

// MAX_EXPRESSION_DEPTH bounds how deeply an expression may nest. Parsing and
// evaluating are both recursive, so depth is stack: measured on a release build,
// this engine dies at 166 nested parentheses, 178 terms in one `+` chain and 155
// nested `CASE`s, and it dies by overflow (the process disappears) rather than
// answering an error. 100 leaves the margin and is the number both the parser and
// the evaluator enforce, so a tree built by a path that skipped the parser (a
// stored view, a generated column) is refused rather than trusted.
MAX_EXPRESSION_DEPTH :: 100

// MAX_SELECT_DEPTH bounds SELECTs inside SELECTs (subqueries, derived tables).
// Each level costs the parse, the resolve and the run a frame far larger than
// an expression's: a debug build died at 27 nested scalar subqueries and 34
// derived tables (AUDIT-14 R-9). SQLite stops such text with "parser stack
// overflow".
MAX_SELECT_DEPTH :: 20

// MAX_COMPOUND_TERMS is SQLite's SQLITE_MAX_COMPOUND_SELECT.
MAX_COMPOUND_TERMS :: 500

Expr :: union {
	Literal_Expr,
	Column_Expr,
	Star_Expr,
	Binary_Expr,
	Unary_Expr,
	Is_Null_Expr,
	Between_Expr,
	In_Expr,
	Call_Expr,
	Like_Expr,
	Match_Expr,
	Cast_Expr,
	Param_Expr,
	Subquery_Expr,
	Collate_Expr,
	Window_Expr,
	Case_Expr,
}

// Case_Expr is CASE [operand] WHEN ... THEN ... [ELSE ...] END. With an operand
// every WHEN is compared against it; without one every WHEN is a condition.
Case_When :: struct {
	condition: ^Expr,
	result:    ^Expr,
}

Case_Expr :: struct {
	operand:  ^Expr,
	branches: []Case_When,
	fallback: ^Expr,
}

// Window_Expr is a function call with an OVER clause. It cannot be evaluated
// row by row: it reads its whole partition, so the executor computes it after
// every row exists.
// Frame_Bound_Kind names one end of a window frame.
Frame_Bound_Kind :: enum u8 {
	Unbounded_Preceding,
	Preceding,
	Current_Row,
	Following,
	Unbounded_Following,
}

// Frame_Bound is one end of `ROWS BETWEEN ... AND ...`; `offset` is the row
// count of a PRECEDING/FOLLOWING bound and nil for the others.
Frame_Bound :: struct {
	kind:   Frame_Bound_Kind,
	offset: ^Expr,
}

// Frame_Unit says what a frame counts: rows, peer groups, or a range of the
// ORDER BY value.
Frame_Unit :: enum u8 {
	Rows,
	Groups,
	Range,
}

// Window_Frame is an explicit frame. Without one the engine keeps the default:
// from the partition start to the last peer of the row, which is `RANGE UNBOUNDED
// PRECEDING AND CURRENT ROW`.
Window_Frame :: struct {
	has:     bool,
	unit:    Frame_Unit,
	// exclude sits beside the other byte fields, in what they pad: an Expr is
	// as large as its largest kind, which a window is.
	exclude: Frame_Exclude,
	start:   Frame_Bound,
	end:     Frame_Bound,
}

// Frame_Exclude is a frame's EXCLUDE: which rows around the current one leave
// its frame. CURRENT ROW takes the row out, GROUP the row and its peers, TIES
// its peers but not the row.
Frame_Exclude :: enum u8 {
	No_Others,
	Current_Row,
	Group,
	Ties,
}

// Select_Ctes are the CTEs a subquery's own WITH names.
Select_Ctes :: struct {
	ctes:      []Cte,
	recursive: bool,
}

Window_Expr :: struct {
	name:      string,
	args:      []^Expr,
	star:      bool,
	// is_distinct records `count(DISTINCT x) OVER (…)`. It was parsed and dropped,
	// so the window counted every row while the same call without OVER counted the
	// distinct ones.
	is_distinct: bool,
	partition: []^Expr,
	order_by:  []Order_Item,
	frame:     Window_Frame,
	// filter is the aggregate's FILTER (WHERE ...), which a window applies to
	// each frame. A window that names one of the WINDOW clause is resolved by
	// the parser (window_chain), so the executor never sees a name.
	filter:    ^Expr,
}

// Collate_Expr attaches a collation to an operand. It changes how comparisons
// treat text; the value itself passes through unchanged.
Collate_Expr :: struct {
	operand: ^Expr,
	name:    string,
}

Literal_Expr :: struct {
	value: Value,
	// decimal is the exact number a literal with a point or an exponent spells
	// (`1.005`): on a PostgreSQL connection the literal is that numeric, as in
	// PostgreSQL, and elsewhere the real in `value`. Null for other literals.
	decimal: Value,
}

// Node_Id numbers the nodes of a parsed query that a resolution links
// (Column_Expr, Call_Expr, Binary_Expr): each query takes a block of numbers of
// its own (Query.node_base, from a process-wide counter) and its nodes are
// node_base + 1 .. node_base + node_count, dense, so what the resolution works
// out for a node lives in an array beside the tree, read by that number (the
// resolved statement, A1.8). A node of another query (a policy, a CHECK, a
// view evaluated inside the statement) is outside the block and has no link
// there. 0 is a node the parser did not make (a rewrite, an expansion of `*`):
// it has no link either and is resolved by name.
Node_Id :: u64

// NODE_BLOCK is how many numbers one query may take; a node past it is 0.
NODE_BLOCK :: Node_Id(1 << 20)

@(private)
node_block_counter: Node_Id

// node_block_next is the base of a new query's block of node numbers.
node_block_next :: proc() -> Node_Id {
	return sync.atomic_add(&node_block_counter, NODE_BLOCK)
}

Column_Expr :: struct {
	table: string,
	name:  string,
	id:    Node_Id,
}

Star_Expr :: struct {
	table: string,
}

Binary_Expr :: struct {
	op:    Binary_Op,
	left:  ^Expr,
	right: ^Expr,
	id:    Node_Id,
}

Unary_Expr :: struct {
	op:      Unary_Op,
	operand: ^Expr,
}

Is_Null_Expr :: struct {
	operand: ^Expr,
	negated: bool,
}

// Between_Expr is two comparisons of the operand, one with each bound, and
// each has the number its link is kept by (Compare_Link).
Between_Expr :: struct {
	operand: ^Expr,
	low:     ^Expr,
	high:    ^Expr,
	negated: bool,
	low_id:  Node_Id,
	high_id: Node_Id,
}

// In_Expr compares the operand under its own collation, kept by `id`
// (Compare_Link).
In_Expr :: struct {
	operand:  ^Expr,
	items:    []^Expr,
	subquery: ^Select_Stmt,
	negated:  bool,
	id:       Node_Id,
}

// Subquery_Expr is a parenthesized SELECT in expression position: a scalar
// subquery, or an EXISTS test when `exists` is set.
Subquery_Expr :: struct {
	select: ^Select_Stmt,
	exists: bool,
}

Call_Expr :: struct {
	name:        string,
	args:        []^Expr,
	star:        bool,
	is_distinct: bool,
	// An aggregate's `FILTER (WHERE filter)` keeps only the rows it holds for,
	// and its `ORDER BY` (inside the parentheses) is the order it reads them in.
	filter:      ^Expr,
	order_by:    []Order_Item,
	id:          Node_Id,
}

Like_Expr :: struct {
	operand:          ^Expr,
	pattern:          ^Expr,
	negated:          bool,
	case_insensitive: bool,
	// glob switches the operator to SQLite's GLOB: case sensitive, with * and ?
	// wildcards and [...] character classes.
	glob:             bool,
	escape:           u8,
}

// Match_Expr is `table MATCH 'query'` over a full-text table. The left side
// names the table, not a column: the row's own id decides the answer.
Match_Expr :: struct {
	operand: ^Expr,
	pattern: ^Expr,
}

Cast_Expr :: struct {
	operand: ^Expr,
	target:  Column_Type,
	// type_name is the target as written, which SQLite's rules read by its
	// affinity.
	type_name: string,
	// named is a target that is no builtin type: an enum created with CREATE
	// TYPE (`'a'::mood`, which SQLAlchemy writes), checked when it runs.
	named:     bool,
}

// Param_Expr is a positional bind parameter (`?`). Indexes start at zero in
// the order the placeholders appear in the statement.
Param_Expr :: struct {
	index: int,
}

// --- Statements ------------------------------------------------------------

Select_Item :: struct {
	expr:  ^Expr,
	alias: string,
	star:  bool,
	// text is the expression as the statement wrote it, which is what SQLite
	// names an unaliased expression column.
	text:  string,
}

// Nulls_Order is an explicit NULLS FIRST / NULLS LAST. Without one NULL sorts as
// the smallest value: first ascending, last descending, as in SQLite.
Nulls_Order :: enum u8 {
	Default,
	First,
	Last,
}

Order_Item :: struct {
	expr:       ^Expr,
	descending: bool,
	nulls:      Nulls_Order,
}

Table_Ref :: struct {
	// lateral marks a derived table that may read the row before it: it is
	// evaluated once per row of the sources to its left, not once per statement.
	lateral:   bool,
	name:  string,
	// schema is the qualifier of `schema.table`: an attached database name.
	schema: string,
	alias: string,
	// args are the view parameters: `FROM v(1, 2)` binds them to the view's `?`.
	args:  []^Expr,
	// as_of is `FROM t AS OF <seq>`: read the rows as they were at that commit.
	// The scan then uses the versions the table keeps instead of the live rows.
	as_of: ^Expr,
	// subquery is a derived table, `FROM (SELECT …) AS name` or `FROM (VALUES …)`:
	// it is materialized under `name` before the statement reads it.
	subquery: ^Select_Stmt,
	// indexed_by is SQLite's `INDEXED BY name` hint, and no_index its `NOT
	// INDEXED`: the name is checked against the table's indexes and the plan is
	// left to the planner, which already prices every step.
	indexed_by: string,
	no_index:   bool,
	// columns names a derived table's columns: `(VALUES (1)) AS v(x)`.
	columns:    []string,
}

// Join_Clause chains one table onto the query. `left` turns the inner join into
// a left outer join, and `on` is the join predicate (nil for a cross join).
// Join_Kind is which rows a join keeps when nothing matches.
Join_Kind :: enum u8 {
	Inner,
	Left,
	Right,
	Full,
	Cross,
}

Join_Clause :: struct {
	table: Table_Ref,
	kind:  Join_Kind,
	on:    ^Expr,
	// using_columns holds the columns of `JOIN ... USING (a, b)`. They are also
	// turned into the equality in `on`, so the rest of the engine sees one
	// condition; the list stays because `SELECT *` prints a merged column once, as
	// SQL says.
	using_columns: []string,
	// natural is NATURAL JOIN: USING over the column names both sides have,
	// which are known once the tables are (natural_joins_resolve).
	natural: bool,
	// span is how many of the joins after a LEFT JOIN belong to its group,
	// `LEFT JOIN (b JOIN c ON y) ON x`: the group joins as one inner join, and
	// a row of the left side it gives nothing has every table of it NULL.
	span: int,
}

Select_Stmt :: struct {
	// inner_ctes are the CTEs of a subquery written with its own WITH, `FROM
	// (WITH c AS (...) SELECT ... FROM c)`: the select materializes them, for
	// itself alone, before it runs. A statement's own WITH is With_Stmt's.
	inner_ctes:  ^Select_Ctes,
	is_distinct: bool,
	// distinct_on is PostgreSQL's DISTINCT ON (exprs): the first row of each
	// group of rows those expressions agree on, in the ORDER BY's order.
	distinct_on: []^Expr,
	projections: []Select_Item,
	from:        Table_Ref,
	joins:       []Join_Clause,
	where_clause: ^Expr,
	group_by:    []^Expr,
	// group_sets is what a ROLLUP, CUBE or GROUPING SETS asks for: one entry per
	// set, each listing the positions in `group_by` it groups by. Empty means the
	// clause was a plain list, which is one set with every expression.
	group_sets:  [][]int,
	having:      ^Expr,
	order_by:    []Order_Item,
	limit:       ^Expr,
	offset:      ^Expr,
	// compound holds the UNION [ALL] terms that follow this select.
	compound:    []Compound_Select,
	// id is the select's number in its query's block (Node_Id; 0 for one the
	// parser did not read): the rows of its sources are tagged with it when a
	// query inside it reads them (Outer_Frame.scope), and its plan is kept by
	// it for the statement (A1.8g).
	id:          Node_Id,
}

// Compound_Op joins a term to everything before it, left to right.
Compound_Op :: enum u8 {
	Union,
	Union_All,
	Intersect,
	Except,
}

// Compound_Select is one term of a compound query and the operator that joins
// it to the terms before it. `all` is set for UNION ALL.
Compound_Select :: struct {
	all:         bool,
	op:          Compound_Op,
	select_stmt: Select_Stmt,
}

Insert_Stmt :: struct {
	table:     string,
	columns:   []string,
	rows:      [][]^Expr,
	// INSERT ... SELECT: the source query, when has_select is set.
	select_stmt: Select_Stmt,
	returning: ^Returning,
	// UPSERT: DO NOTHING, or DO UPDATE SET over the conflicting row
	// (conflict_do_nothing, with the other flags below).
	conflict_assignments: []Assignment,
	// conflict_where is DO UPDATE ... WHERE: a conflicting row it is not true
	// for is left as it is, and the proposed one is not inserted.
	conflict_where: ^Expr,
	// conflict_target is ON CONFLICT (columns): the unique key whose collision
	// the clause answers; empty for any key.
	conflict_target: []string,
	// conflict_more are the ON CONFLICT clauses after the first, tried in
	// order: the first whose target the row collides on answers it. Only the
	// last may name no target.
	conflict_more: []Upsert_Clause,
	// ctes are the common table expressions of `WITH ... INSERT|UPDATE|DELETE`
	// (and of `INSERT INTO t WITH ... SELECT`), materialized before the write.
	ctes:           []Cte,
	// The flags sit together: a statement is copied by value through every
	// level of a trigger chain, and a flag alone pads to eight bytes.
	// default_values is INSERT ... DEFAULT VALUES: one row, every column its
	// default.
	default_values: bool,
	has_select:     bool,
	conflict_do_nothing: bool,
	ctes_recursive: bool,
	// INSERT OR REPLACE: the rows the new one collides with are deleted first.
	conflict_replace: bool,
	// INSERT OR IGNORE skips a row that breaks a UNIQUE, PRIMARY KEY, NOT NULL or
	// CHECK constraint. OR FAIL stops at that row and keeps the rows before it.
	// OR ROLLBACK also ends the transaction, which is only possible when the
	// statement owns it.
	conflict_ignore:   bool,
	conflict_fail:     bool,
	conflict_rollback: bool,
	// conflict_explicit says the statement named its resolution (OR ...,
	// REPLACE INTO); without one, a constraint's ON CONFLICT decides.
	conflict_explicit: bool,
}

// Upsert_Clause is one ON CONFLICT clause of an INSERT: what the first one
// keeps in Insert_Stmt's conflict_* fields.
Upsert_Clause :: struct {
	target:      []string,
	do_nothing:  bool,
	assignments: []Assignment,
	condition:   ^Expr,
}

// Returning lists the rows a mutation reports back: every column with `*`, or
// the named columns in the requested order.
// Returning is a mutation's RETURNING list: what a projection list holds, `*`
// and expressions with aliases, read against each row the statement wrote.
Returning :: struct {
	items: []Select_Item,
}

Assignment :: struct {
	column: string,
	value:  ^Expr,
}

// Conflict_Resolution is SQLite's OR clause: ABORT (the default) undoes the
// statement, FAIL keeps the rows before the failing one, IGNORE skips it,
// REPLACE removes what it collides with, ROLLBACK ends the transaction.
Conflict_Resolution :: enum u8 {
	Abort,
	Fail,
	Ignore,
	Replace,
	Rollback,
}

Update_Stmt :: struct {
	table:        string,
	// alias is `UPDATE t AS a`: the name a column of the target is qualified
	// with (Entity Framework's ExecuteUpdate writes it).
	alias:        string,
	assignments:  []Assignment,
	where_clause: ^Expr,
	// from is the UPDATE ... FROM source, joined to the target for the WHERE and
	// the assignments.
	from:         Table_Ref,
	returning:    ^Returning,
	// conflict is UPDATE OR <resolution>: what a row that breaks a constraint
	// does to the statement, as for INSERT.
	conflict:     Conflict_Resolution,
	conflict_explicit: bool,
	// ctes are the common table expressions of `WITH ... INSERT|UPDATE|DELETE`
	// (and of `INSERT INTO t WITH ... SELECT`), materialized before the write.
	ctes:           []Cte,
	ctes_recursive: bool,
}

// Merge_When_Kind is what one WHEN clause of a MERGE does.
Merge_When_Kind :: enum u8 {
	Matched_Update,
	Matched_Delete,
	Not_Matched_Insert,
}

// Merge_When is one WHEN clause: an optional condition over the two rows, and the
// work it does.
Merge_When :: struct {
	kind:        Merge_When_Kind,
	condition:   ^Expr,
	assignments: []Assignment,
	columns:     []string,
	values:      []^Expr,
}

// Merge_Stmt is `MERGE INTO target AS t USING source AS s ON ... WHEN ...`: one row
// per target that matches the source (updated or deleted) and one per source that
// matches nothing (inserted).
Merge_Stmt :: struct {
	target:       string,
	target_alias: string,
	source:       string,
	source_alias: string,
	on:           ^Expr,
	clauses:      []Merge_When,
}

Delete_Stmt :: struct {
	table:        string,
	// alias is `DELETE FROM t AS a`, as for UPDATE.
	alias:        string,
	where_clause: ^Expr,
	// using is the DELETE ... USING source, joined to the target for the WHERE.
	using_ref:    Table_Ref,
	returning:    ^Returning,
	// ctes are the common table expressions of `WITH ... INSERT|UPDATE|DELETE`
	// (and of `INSERT INTO t WITH ... SELECT`), materialized before the write.
	ctes:           []Cte,
	ctes_recursive: bool,
}

Column_Def :: struct {
	name:      string,
	type:      Column_Type,
	// type_name holds a named type when it is not a builtin; it is resolved
	// against the type catalog when the statement runs.
	type_name: string,
	// declared is the type as written, every word of it ("" for a column
	// declared without one): what SQLite's affinity rules read.
	declared: string,
	primary: bool,
	unique:  bool,
	not_null: bool,
	autoinc:  bool,
	sequence: Sequence,
	// pg_serial marks SERIAL and GENERATED AS IDENTITY, which PostgreSQL
	// allows on any column: one that is not the whole primary key reads its
	// default from a sequence (pg_objects.odin).
	pg_serial: bool,
	// collation is the column's declared COLLATE, if any.
	collation: string,
	// generated marks a GENERATED ALWAYS AS (expr) column; the expression is
	// kept as SQL text and evaluated when a row is written.
	generated:     bool,
	generated_sql: string,
	default:  ^Expr,
	// default_sql is the DEFAULT's text, kept for a default that has to be
	// evaluated per row (one that calls a function, like CURRENT_TIMESTAMP).
	default_sql: string,
	// checks are the column's CHECK clauses.
	checks: []Check_Constraint,
	// The ON CONFLICT clauses of the column's constraints.
	primary_conflict:  Conflict_Resolution,
	unique_conflict:   Conflict_Resolution,
	not_null_conflict: Conflict_Resolution,
}

// Table_Constraint is a table-level PRIMARY KEY or UNIQUE clause. Columns are
// names at parse time and positions once the statement runs.
Table_Constraint :: struct {
	primary: bool,
	name:    string,
	columns: []string,
	// foreign keys use the reference fields instead of `primary`.
	is_foreign:  bool,
	ref_table:   string,
	ref_columns: []string,
	on_delete:   Foreign_Key_Action,
	on_update:   Foreign_Key_Action,
	deferred:    bool,
	// A table-level CHECK uses check_sql instead of columns.
	is_check:    bool,
	check_sql:   string,
	// conflict is the constraint's ON CONFLICT clause.
	conflict:    Conflict_Resolution,
}

Create_Type_Stmt :: struct {
	name:          string,
	base:          Column_Type,
	if_not_exists: bool,
	// enum_labels is PostgreSQL's CREATE TYPE ... AS ENUM: text whose values
	// are these labels, in this order (pg_objects.odin).
	enum_labels:   []string,
}

Alter_Table_Stmt :: struct {
	rename_to: string,
	// rename_column is the old name of `rename_to` when the statement renames a
	// column instead of the table.
	rename_column: string,
	drop_column:   string,
	// alter_column names the column whose declared type changes, and alter_type is
	// the type it will have. The change is a rewrite: every stored value is
	// converted with the same rules as CAST.
	alter_column: string,
	alter_type:   Column_Type,
	table:  string,
	column: Column,
	// add_declared is the type ADD COLUMN wrote ("" for none), which the
	// SQLite face reads by its affinity.
	add_declared: string,
	// add_text is ADD COLUMN's column definition as written, which SQLite
	// appends to the table's CREATE text.
	add_text:     string,
	// change is PostgreSQL's ALTER COLUMN that keeps the type, or its ADD
	// CONSTRAINT; nil for every other ALTER. A pointer: a Statement is copied
	// at every level of a trigger chain, and its size is its largest kind's.
	change: ^Alter_Change,
}

// Alter_Change is ALTER COLUMN SET DEFAULT (set_default and its text), DROP
// DEFAULT, SET NOT NULL and DROP NOT NULL on attr_column; or ADD CONSTRAINT
// name PRIMARY KEY|UNIQUE (columns), a unique index of that name whose
// columns a primary key also makes NOT NULL.
Alter_Change :: struct {
	attr_column:   string,
	set_default:   ^Expr,
	default_sql:   string,
	drop_default:  bool,
	set_not_null:  bool,
	drop_not_null: bool,
	constraint_name:    string,
	constraint_columns: []string,
	constraint_primary: bool,
}

// Pg_Object_Def is one of PostgreSQL's objects the engine keeps in its
// `_pg_object` catalog (pg_routines.odin): a schema, a domain, a function in
// SQL or PL/pgSQL, or a DO block, which runs and is kept nowhere. A
// Pg_Utility_Stmt of kind Pg_Object carries it.
Pg_Object_Kind :: enum u8 {
	Schema,
	Domain,
	Function,
	Do,
	// PostgreSQL's access statements (pg_access.odin): CREATE/ALTER/DROP ROLE,
	// GRANT and REVOKE in PostgreSQL's shapes, CREATE/ALTER/DROP POLICY, ALTER
	// TABLE ... ROW LEVEL SECURITY, SET ROLE and RESET ROLE.
	Role,
	Grant,
	Policy,
	Row_Security,
	Set_Role,
}

Pg_Object_Def :: struct {
	kind:          Pg_Object_Kind,
	name:          string,
	if_not_exists: bool,
	or_replace:    bool,
	// A domain: its base type's text, its CHECK (VALUE names the value) and
	// whether it refuses NULL.
	base_text:     string,
	check_sql:     string,
	not_null:      bool,
	// A function: its parameters' names (`$n` when a parameter has none), what
	// it returns, its language and its body; a DO block's body and language.
	params:        []string,
	returns:       string,
	language:      string,
	body:          string,
	// The access statements: `op` (create, alter, drop; grant, revoke; enable,
	// disable, force, no force; set, reset), the table a policy or GRANT is on
	// (`targets` for several, `all_tables` for ALL TABLES IN SCHEMA), the roles
	// it names, the privileges, a policy's command and USING (`check_sql` is
	// its WITH CHECK), a role's attributes and whether the grant is ALTER
	// DEFAULT PRIVILEGES'.
	op:            string,
	table:         string,
	targets:       []string,
	all_tables:    bool,
	roles:         []string,
	privileges:    []string,
	cmd:           string,
	using_sql:     string,
	attrs:         []string,
	defaults:      bool,
}

Create_Table_Stmt :: struct {
	// strict is the STRICT table option: a value that does not convert to its
	// column's type is refused, through the SQLite face too. without_rowid is
	// WITHOUT ROWID: the primary key is the row's identity and `rowid` names
	// nothing.
	strict:        bool,
	without_rowid: bool,
	name:          string,
	if_not_exists: bool,
	ephemeral:     bool,
	event:         bool,
	columns:       []Column_Def,
	constraints:   []Table_Constraint,
	// text is the statement as SQLite keeps it in sqlite_master (sqlite_text.odin).
	text:          string,
	// as_select is the query of CREATE TABLE ... AS SELECT (create_as.odin).
	as_select:     ^Select_Stmt,
}

Drop_Table_Stmt :: struct {
	name:     string,
	if_exists: bool,
	// cascade is PostgreSQL's DROP TABLE ... CASCADE: the views that read the
	// table go with it.
	cascade:  bool,
}

Create_Index_Stmt :: struct {
	name:          string,
	table:         string,
	// columns names each key part; exprs holds the text of a part that is an
	// expression (empty for a plain column), and where_sql a partial index's WHERE.
	columns:       []string,
	exprs:         []string,
	where_sql:     string,
	unique:        bool,
	algorithm:     Index_Algorithm,
	if_not_exists: bool,
	text:          string,
}

Drop_Index_Stmt :: struct {
	name:     string,
	table:    string,
	if_exists: bool,
}

Begin_Stmt :: struct {}
Commit_Stmt :: struct {}
Rollback_Stmt :: struct {}

// Cte is one common table expression: a named query the statement can read as
// if it were a table.
Cte :: struct {
	name:        string,
	columns:     []string,
	select_stmt: Select_Stmt,
}

// With_Stmt prefixes a query with its common table expressions.
With_Stmt :: struct {
	recursive:   bool,
	ctes:        []Cte,
	select_stmt: Select_Stmt,
}

// Savepoint_Kind distinguishes the three savepoint statements: SAVEPOINT sets
// one, RELEASE drops it with the ones nested inside it, and ROLLBACK TO undoes
// the work staged after it while keeping it active.
Savepoint_Kind :: enum {
	Set,
	Release,
	Rollback_To,
}

Savepoint_Stmt :: struct {
	name: string,
	kind: Savepoint_Kind,
}

Set_Stmt :: struct {
	name:  string,
	// value is nil for RESET and SET ... TO DEFAULT; all is RESET ALL.
	value: ^Expr,
	all:   bool,
	// local is SET LOCAL: the setting lasts to the end of the transaction.
	local: bool,
}

Show_Stmt :: struct {
	name: string,
}

Explain_Stmt :: struct {
	inner: ^Statement,
	// query_plan marks `EXPLAIN QUERY PLAN`, SQLite's form: the same plan as four
	// columns a tool reads, rather than one line per step.
	query_plan: bool,
}

Create_View_Stmt :: struct {
	name:          string,
	sql:           string,
	text:          string,
	if_not_exists: bool,
	or_replace:    bool,
}

Drop_View_Stmt :: struct {
	name:      string,
	if_exists: bool,
}

Create_Policy_Stmt :: struct {
	name:       string,
	table:      string,
	using_sql:  string,
	check_sql:  string,
}

Drop_Policy_Stmt :: struct {
	name:      string,
	if_exists: bool,
}

Describe_Stmt :: struct {
	name: string,
}

// Listen_Stmt is `LISTEN channel`: this connection hears every NOTIFY on it.
Listen_Stmt :: struct {
	channel: string,
}

// Unlisten_Stmt is `UNLISTEN channel` or `UNLISTEN *`.
Unlisten_Stmt :: struct {
	channel: string,
	all:     bool,
}

// Notify_Stmt is `NOTIFY channel [, payload]`.
Notify_Stmt :: struct {
	channel: string,
	payload: string,
}

// Cursor is a query a session reads a few rows at a time. It belongs to the
// transaction that declared it, as PostgreSQL's cursors do: a commit closes them.
Cursor :: struct {
	columns: []string,
	rows:    [][]Value,
	// position is how many rows have been handed out: the cursor sits before
	// `rows[position]`.
	position: int,
}

// Fetch_Direction is where a FETCH starts reading and which way it goes.
Fetch_Direction :: enum u8 {
	Next,
	Prior,
	First,
	Last,
	Absolute,
	Relative,
	Forward,
	Backward,
	All,
}

Declare_Cursor_Stmt :: struct {
	name:     string,
	query:    Select_Stmt,
	hold:     bool,
	scroll:   bool,
	no_scroll: bool,
}

Fetch_Stmt :: struct {
	name:      string,
	direction: Fetch_Direction,
	// count is the row count of ABSOLUTE, RELATIVE, FORWARD and BACKWARD; zero with
	// Forward or Backward means ALL.
	count:     int,
	// move is MOVE: the cursor moves and no rows come back.
	move:      bool,
}

Close_Cursor_Stmt :: struct {
	name: string,
	all:  bool,
}

// Reindex_Stmt is `REINDEX [name]`. Every index is rebuilt from the log when the
// database opens, so there is never one that is out of date here; the statement is
// accepted so a maintenance script runs unchanged.
Reindex_Stmt :: struct {
	name: string,
}

Truncate_Stmt :: struct {
	name: string,
	// restart_identity is PostgreSQL's TRUNCATE ... RESTART IDENTITY.
	restart_identity: bool,
}

// Copy_Target says where a COPY's bytes come from or go to: a file on the
// server's machine, or one of the client's streams.
Copy_Target :: enum u8 {
	File,
	Stdin,
	Stdout,
}

// Copy_Format is the two text formats PostgreSQL defines.
Copy_Format :: enum u8 {
	Text,
	Csv,
}

// Copy_Stmt is `COPY table [(columns)] {FROM|TO} {STDIN|STDOUT|'path'} [(opts)]`.
// `from` is the direction; `target` says where the bytes come from or go.
Copy_Stmt :: struct {
	table:     string,
	// query is `COPY (SELECT ...) TO`: its rows instead of a table's.
	query:     ^Select_Stmt,
	columns:   []string,
	from:      bool,
	target:    Copy_Target,
	path:      string,
	format:    Copy_Format,
	delimiter: u8,
	header:    bool,
	// null_text is resolved when the statement is parsed: the formats default to
	// `\N` and to an empty unquoted field.
	null_text: string,
}

// Analyze_Stmt measures the statistics a plan reads. An empty table means every
// table.
Analyze_Stmt :: struct {
	table: string,
}

Statement :: union {
	Select_Stmt,
	Insert_Stmt,
	Update_Stmt,
	Delete_Stmt,
	Merge_Stmt,
	Create_Table_Stmt,
	Alter_Table_Stmt,
	Create_Type_Stmt,
	Drop_Table_Stmt,
	Create_Index_Stmt,
	Drop_Index_Stmt,
	Begin_Stmt,
	Commit_Stmt,
	Rollback_Stmt,
	Savepoint_Stmt,
	With_Stmt,
	Set_Stmt,
	Show_Stmt,
	Explain_Stmt,
	Create_View_Stmt,
	Drop_View_Stmt,
	Create_Policy_Stmt,
	Drop_Policy_Stmt,
	Describe_Stmt,
	Truncate_Stmt,
	Reindex_Stmt,
	Declare_Cursor_Stmt,
	Fetch_Stmt,
	Close_Cursor_Stmt,
	Listen_Stmt,
	Unlisten_Stmt,
	Notify_Stmt,
	Copy_Stmt,
	Analyze_Stmt,
	Vacuum_Stmt,
	Create_Trigger_Stmt,
	Drop_Trigger_Stmt,
	Create_Virtual_Table_Stmt,
	Load_Extension_Stmt,
	Grant_Stmt,
	Attach_Stmt,
	Detach_Stmt,
	Pg_Utility_Stmt,
}

// Pg_Utility_Kind names one of PostgreSQL's statements on its own objects:
// sequences and comments (pg_objects.odin).
Pg_Utility_Kind :: enum u8 {
	Create_Sequence,
	Alter_Sequence,
	Drop_Sequence,
	Comment,
	// PREPARE name AS statement, EXECUTE name (args), DEALLOCATE name.
	Prepare,
	Execute,
	Deallocate,
	// DROP TYPE name [, ...]: a type CREATE TYPE made, an enum's labels too.
	Drop_Type,
	// CREATE SCHEMA, DOMAIN or FUNCTION, or DO: `object` (pg_routines.odin).
	// Here and not a statement of its own: a new kind of Statement is a new
	// call in the executor's frame, which every level of a trigger chain holds.
	Pg_Object,
}

// Pg_Utility_Stmt is CREATE, ALTER or DROP SEQUENCE, or COMMENT ON.
Pg_Utility_Stmt :: struct {
	kind:          Pg_Utility_Kind,
	object:        ^Pg_Object_Def,
	// names is the sequences of a DROP; name the one of the others, or the
	// object a comment is on, and column its column.
	name:          string,
	names:         []string,
	column:        string,
	comment:       ^Expr,
	sequence:      Pg_Sequence,
	has_min:       bool,
	has_max:       bool,
	has_start:     bool,
	restart:       bool,
	restart_value: ^Expr,
	// text is what PREPARE prepares; args what EXECUTE binds to its $n.
	text:          string,
	args:          []^Expr,
	if_exists:     bool,
	if_not_exists: bool,
}

// Create_Virtual_Table_Stmt is `CREATE VIRTUAL TABLE name USING module(cols)`.
// The module decides what the table is; the columns are the indexed ones.
Create_Virtual_Table_Stmt :: struct {
	name:          string,
	module:        string,
	columns:       []string,
	// arguments are the module arguments as written, which a program's module
	// receives; columns are their first words, which fts5 and rtree read.
	arguments:     []string,
	if_not_exists: bool,
	// text is the statement as SQLite keeps it in sqlite_master.
	text:          string,
}

// Load_Extension_Stmt is `LOAD EXTENSION name AT 'host:port' [USING reducers]`, or
// its inverse `UNLOAD EXTENSION name`. An extension is a process that speaks the
// wire protocol, not a shared library.
Load_Extension_Stmt :: struct {
	name:     string,
	address:  string,
	reducers: []string,
	unload:   bool,
	if_exists: bool,
}

// Attach_Stmt makes a second database readable as `name.table`. Attached
// databases are read-only and their catalog entry lives in `_attach`.
Attach_Stmt :: struct {
	path: string,
	name: string,
}

Detach_Stmt :: struct {
	name: string,
}

// Grant_Stmt covers GRANT and REVOKE in both their shapes: a role granted to an
// identity (no table), or a table permission granted to a role.
Grant_Stmt :: struct {
	action:   string,
	table:    string,
	role:     string,
	identity: string,
	revoke:   bool,
}

// Create_Trigger_Stmt stores an AFTER trigger: its body runs once per row the
// event touches, with NEW and OLD bound to the row.
Create_Trigger_Stmt :: struct {
	name:          string,
	table:         string,
	event:         string, // insert | update | delete
	before:        bool,
	// instead is INSTEAD OF: the trigger of a view, whose body does the
	// write the statement on the view asked for.
	instead:       bool,
	// body is the statements between BEGIN and END; for PostgreSQL's EXECUTE
	// FUNCTION f() it is PG_TRIGGER_FUNCTION and the name, and the statements
	// are f's, read when the trigger is created. No field of its own: this
	// struct is copied at every level of a trigger chain, whose depth the
	// thread's stack bounds.
	body:          string,
	// when_text is the optional WHEN expression, kept as text and parsed when
	// the trigger fires with NEW and OLD in scope.
	when_text:     string,
	// columns is UPDATE OF's list: the trigger fires only for an UPDATE whose
	// SET names one of them.
	columns:       []string,
	if_not_exists: bool,
	text:          string,
}

Drop_Trigger_Stmt :: struct {
	name:      string,
	if_exists: bool,
}

// Vacuum_Stmt rebuilds the database. With a path, it writes a compacted copy
// there instead of rewriting the live log.
Vacuum_Stmt :: struct {
	path: string,
}

// Query owns the memory of one parsed statement. Destroy it when done.
Query :: struct {
	arena:     virtual.Arena,
	alloc:     mem.Allocator,
	statement: Statement,
	source:    string,
	// param_count is how many positional parameters ("?") the statement binds, in
	// the order they appear. It is what the embedding layers check an index
	// against, so a bind of 99 is a range error instead of a growth (D29).
	param_count: int,
	// param_names has one entry per parameter: its name as written ("?3", ":id",
	// "@id", "$id") or "" for a bare `?`. It lives in the query's arena.
	param_names: []string,
	// node_base and node_count are the query's block of node numbers
	// (Node_Id): its nodes are node_base + 1 .. node_base + node_count.
	node_base:  Node_Id,
	node_count: Node_Id,
	// bindings are the links its resolution made (statement_resolve), in the
	// query's arena.
	bindings:   Statement_Bindings,
	// resolved is the statement as its resolution left it (the names it
	// rewrites in the statement itself, not under it), and resolved_at the
	// catalog generation it holds for, plus one: 0 is none. A run at that
	// generation takes it instead of resolving again (statement_resolve).
	resolved:    Statement,
	resolved_at: u64,
}

query_destroy :: proc(q: ^Query) {
	query_arena_give(&q.arena)
	q^ = {}
}

// A parse used to reserve a fresh virtual arena from the OS and give it back when
// the query was destroyed: two system calls in every statement, most of what
// parsing `SELECT 1` cost. The arenas are kept in a small pool instead, as the
// transactions' are. The pool is a fixed array behind a mutex: nothing in it grows
// through the allocator of whoever parsed first.
QUERY_ARENA_POOL :: 16

@(private)
query_arena_pool: [QUERY_ARENA_POOL]virtual.Arena
@(private)
query_arena_count: int
@(private)
query_arena_mutex: sync.Mutex

// query_arena_take hands out an empty arena: a pooled one, or a new one.
query_arena_take :: proc(arena: ^virtual.Arena) -> bool {
	sync.mutex_lock(&query_arena_mutex)
	if query_arena_count > 0 {
		query_arena_count -= 1
		arena^ = query_arena_pool[query_arena_count]
		query_arena_pool[query_arena_count] = {}
		sync.mutex_unlock(&query_arena_mutex)
		return true
	}
	sync.mutex_unlock(&query_arena_mutex)
	return virtual.arena_init_growing(arena) == .None
}

// query_arena_give empties an arena and keeps it for the next parse, or releases
// it when the pool is full. Emptying frees every block but the first and zeroes
// what the query used of it, so nothing of one statement is readable by the next.
query_arena_give :: proc(arena: ^virtual.Arena) {
	if arena.curr_block == nil do return
	virtual.arena_free_all(arena)
	sync.mutex_lock(&query_arena_mutex)
	if query_arena_count < QUERY_ARENA_POOL {
		query_arena_pool[query_arena_count] = arena^
		query_arena_count += 1
		sync.mutex_unlock(&query_arena_mutex)
		arena^ = {}
		return
	}
	sync.mutex_unlock(&query_arena_mutex)
	virtual.arena_destroy(arena)
}

// statement_name is the leading keyword of a statement, used by the CLI and by
// the error messages.
statement_name :: proc(statement: Statement) -> string {
	switch s in statement {
	case Select_Stmt:
		return "SELECT"
	case Insert_Stmt:
		return "INSERT"
	case Update_Stmt:
		return "UPDATE"
	case Delete_Stmt:
		return "DELETE"
	case Merge_Stmt:
		return "MERGE"
	case Create_Table_Stmt:
		return "CREATE TABLE"
	case Alter_Table_Stmt:
		return "ALTER TABLE"
	case Create_Type_Stmt:
		return "CREATE TYPE"
	case Drop_Table_Stmt:
		return "DROP TABLE"
	case Create_Index_Stmt:
		return "CREATE INDEX"
	case Drop_Index_Stmt:
		return "DROP INDEX"
	case Begin_Stmt:
		return "BEGIN"
	case Commit_Stmt:
		return "COMMIT"
	case Rollback_Stmt:
		return "ROLLBACK"
	case Savepoint_Stmt:
		return "SAVEPOINT"
	case With_Stmt:
		return "WITH"
	case Set_Stmt:
		return "SET"
	case Show_Stmt:
		return "SHOW"
	case Explain_Stmt:
		return "EXPLAIN"
	case Create_View_Stmt:
		return "CREATE VIEW"
	case Drop_View_Stmt:
		return "DROP VIEW"
	case Create_Policy_Stmt:
		return "CREATE POLICY"
	case Drop_Policy_Stmt:
		return "DROP POLICY"
	case Describe_Stmt:
		return "DESCRIBE"
	case Truncate_Stmt:
		return "TRUNCATE"
	case Pg_Utility_Stmt:
		switch s.kind {
		case .Pg_Object:
			switch s.object.kind {
			case .Schema:
				return "CREATE SCHEMA"
			case .Domain:
				return "CREATE DOMAIN"
			case .Function:
				return "CREATE FUNCTION"
			case .Do:
				return "DO"
			case .Role:
				return s.object.op == "create" ? "CREATE ROLE" : (s.object.op == "drop" ? "DROP ROLE" : "ALTER ROLE")
			case .Grant:
				return s.object.op == "revoke" ? "REVOKE" : "GRANT"
			case .Policy:
				return s.object.op == "create" ? "CREATE POLICY" : (s.object.op == "drop" ? "DROP POLICY" : "ALTER POLICY")
			case .Row_Security:
				return "ALTER TABLE"
			case .Set_Role:
				return s.object.op == "reset" ? "RESET" : "SET"
			}
		case .Create_Sequence:
			return "CREATE SEQUENCE"
		case .Alter_Sequence:
			return "ALTER SEQUENCE"
		case .Drop_Sequence:
			return "DROP SEQUENCE"
		case .Drop_Type:
			return "DROP TYPE"
		case .Comment:
			return "COMMENT"
		case .Prepare:
			return "PREPARE"
		case .Execute:
			return "EXECUTE"
		case .Deallocate:
			return "DEALLOCATE"
		}
	case Reindex_Stmt:
		return "REINDEX"
	case Copy_Stmt:
		return "COPY"
	case Declare_Cursor_Stmt:
		return "DECLARE CURSOR"
	case Fetch_Stmt:
		return "FETCH"
	case Close_Cursor_Stmt:
		return "CLOSE"
	case Listen_Stmt:
		return "LISTEN"
	case Unlisten_Stmt:
		return "UNLISTEN"
	case Notify_Stmt:
		return "NOTIFY"
	case Analyze_Stmt:
		return "ANALYZE"
	case Vacuum_Stmt:
		return "VACUUM"
	case Create_Trigger_Stmt:
		return "CREATE TRIGGER"
	case Drop_Trigger_Stmt:
		return "DROP TRIGGER"
	case Create_Virtual_Table_Stmt:
		return "CREATE VIRTUAL TABLE"
	case Load_Extension_Stmt:
		return "LOAD EXTENSION"
	case Grant_Stmt:
		return "GRANT"
	case Attach_Stmt:
		return "ATTACH"
	case Detach_Stmt:
		return "DETACH"
	}
	return "UNKNOWN"
}


