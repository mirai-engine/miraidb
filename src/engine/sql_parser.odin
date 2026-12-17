package engine

import "core:mem"
import "core:fmt"
import "core:strconv"
import "core:strings"

Parser :: struct {
	lexer:       Lexer,
	current:     Token,
	alloc:       mem.Allocator,
	query:       ^Query,
	err:         Error,
	param_count: int,
	// node_base is the query's block of node numbers and node_count how many
	// of them p_node_id gave.
	node_base:   Node_Id,
	node_count:  Node_Id,
	// param_names names each parameter slot: "?3", ":id", "@id", "$id", or ""
	// for a bare `?`. It lives in the query's arena.
	param_names: [dynamic]string,
	// prev_end is where the token before the current one ended: the end of the
	// text a construct that just finished was written with.
	prev_end: int,
	// ident_start is where the last name p_ident read begins, and object_start
	// where a CREATE's object name (or ADD COLUMN's column) begins: the text
	// SQLite keeps starts there (sqlite_text.odin).
	ident_start:  int,
	object_start: int,
	// cast_name is the type name the last CAST target was written with, and
	// cast_named says it is no builtin type (an enum's name).
	cast_name:    string,
	cast_named:   bool,
	// expression_depth is how many expressions are open right now. It is one
	// counter for the whole parser, not one per rule, because every nesting that
	// costs stack goes through parse_expression.
	expression_depth: int,
	// select_depth is how many SELECTs are open: a subquery, a derived table
	// or a view body inside another (MAX_SELECT_DEPTH).
	select_depth: int,
	// derived_count numbers the derived tables a statement does not name.
	derived_count: int,
	// windows are the window calls that name a window of a WINDOW clause, in
	// the order they were read; the SELECT that owns them resolves them.
	windows: [dynamic]Pending_Window,
	// binary_depth is how deep each binary node's subtree is. A chain such as
	// `1+1+...` nests one level per operator without any parenthesis, and the
	// tree is walked recursively before it is evaluated.
	binary_depth: map[^Expr]int,
}

// Pending_Window is a window call that names a window of a WINDOW clause:
// `OVER name` takes it whole, `OVER (name ...)` (parenthesized) adds to it.
Pending_Window :: struct {
	expr:          ^Expr,
	base:          string,
	parenthesized: bool,
}

// sql_parse turns one SQL statement into a Query tree. The Query owns an arena
// with every node; destroy it with query_destroy.
sql_parse :: proc(source: string) -> (Query, Error) {
	resolve_counted.parses += 1
	q: Query
	if !query_arena_take(&q.arena) {
		return q, errf(.Out_Of_Memory, "cannot allocate the query arena")
	}
	q.alloc = arena_allocator_owned(&q.arena)
	q.source = strings.clone(source, q.alloc)
	p := Parser {
		lexer       = lexer_init(source, q.alloc),
		alloc       = q.alloc,
		query       = &q,
		param_names = make([dynamic]string, q.alloc),
		// In the query's arena like the rest: left empty, it grew in the heap
		// and nothing freed it.
		windows     = make([dynamic]Pending_Window, q.alloc),
	}
	p.node_base = node_block_next()
	p.current = lexer_next(&p.lexer)
	statement := parse_statement(&p)
	// A window name outside any SELECT that defines it.
	if p.err.kind == .None {
		if len(p.windows) > 0 do p_fail(&p, .Sql_Syntax, "no such window: %s", p.windows[0].base)
	}
	if p.err.kind != .None {
		query_arena_give(&q.arena)
		return {}, p.err
	}
	sqlite_text_capture(&p, &statement)
	if p.current.kind != .EOF {
		if p.current.text == ";" {
			p.current = lexer_next(&p.lexer)
		}
		if p.current.kind != .EOF {
			// The message first: a string token's text lives in the query's
			// arena, which giving it back empties and zeroes, so the error
			// named a literal as NUL bytes.
			err := p_fail(&p, .Sql_Syntax, "unexpected token %q", p.current.text)
			query_arena_give(&q.arena)
			return {}, err
		}
	}
	q.statement = statement
	q.param_count = p.param_count
	q.node_base = p.node_base
	q.node_count = p.node_count
	for len(p.param_names) < p.param_count do append(&p.param_names, "")
	q.param_names = p.param_names[:]
	return q, ERROR_NONE
}

// --- Token helpers ---------------------------------------------------------

// SQL_MAX_PARAMETER is the highest `?NNN` a statement may name: SQLite's default
// SQLITE_MAX_VARIABLE_NUMBER.
SQL_MAX_PARAMETER :: 32766

// SQL_MAX_COLUMN is SQLite's default SQLITE_MAX_COLUMN: the most columns a
// table, an index, a result set or a SET list has, and the most terms an
// ORDER BY or a GROUP BY has (DE-32). A CREATE TABLE with 20 000 columns took
// seconds before it was refused.
SQL_MAX_COLUMN :: 2000

// p_param_slot records that the statement binds parameter `index` (0-based),
// under `name` when it has one, and grows the count to cover it.
@(private)
p_param_slot :: proc(p: ^Parser, index: int, name: string) {
	if index >= SQL_MAX_PARAMETER {
		p_fail(p, .Sql_Syntax, "too many SQL variables")
		return
	}
	for len(p.param_names) <= index do append(&p.param_names, "")
	if len(name) > 0 do p.param_names[index] = strings.clone(name, p.alloc)
	if index + 1 > p.param_count do p.param_count = index + 1
}

@(private)
p_fail :: proc(p: ^Parser, kind: Error_Kind, format: string, args: ..any) -> Error {
	if p.err.kind == .None {
		detail := fmt.aprintf(format, ..args, allocator = context.temp_allocator)
		p.err = errf(kind, "line %d, column %d: %s", p.current.line, p.current.column, detail)
	}
	return p.err
}

// p_is_clause_keyword reports whether the current token starts the next clause
// of a SELECT, so it cannot be an implicit alias.
@(private)
p_is_clause_keyword :: proc(p: ^Parser) -> bool {
	if p.current.kind != .Ident do return false
	for keyword in ([]string{"from", "where", "group", "order", "limit", "offset", "having", "union", "intersect", "except", "returning", "window"}) {
		if strings.equal_fold(p.current.text, keyword) do return true
	}
	return false
}

@(private)
p_advance :: proc(p: ^Parser) {
	p.prev_end = p.current.end
	p.current = lexer_next(&p.lexer)
}

// p_text_since is the source text from `start` to the end of the last token
// consumed, with the spaces in front of it skipped, kept in the query's arena.
@(private)
p_text_since :: proc(p: ^Parser, start: int) -> string {
	src := p.lexer.src
	begin := start
	for begin < p.prev_end && (src[begin] == ' ' || src[begin] == '\t' || src[begin] == '\n' || src[begin] == '\r') do begin += 1
	if begin >= p.prev_end || p.prev_end > len(src) do return ""
	return strings.clone(src[begin:p.prev_end], p.alloc)
}

@(private)
p_is_keyword :: proc(p: ^Parser, keyword: string) -> bool {
	return p.current.kind == .Ident && strings.equal_fold(p.current.text, keyword)
}

@(private)
p_match_keyword :: proc(p: ^Parser, keyword: string) -> bool {
	if p_is_keyword(p, keyword) {
		p_advance(p)
		return true
	}
	return false
}

@(private)
p_is_punct :: proc(p: ^Parser, text: string) -> bool {
	return p.current.kind == .Punct && p.current.text == text
}

@(private)
p_match_punct :: proc(p: ^Parser, text: string) -> bool {
	if p_is_punct(p, text) {
		p_advance(p)
		return true
	}
	return false
}

@(private)
p_expect_punct :: proc(p: ^Parser, text: string) -> bool {
	if p_match_punct(p, text) do return true
	p_fail(p, .Sql_Syntax, "expected %q, found %q", text, p.current.text)
	return false
}

@(private)
p_expect_keyword :: proc(p: ^Parser, keyword: string) -> bool {
	if p_match_keyword(p, keyword) do return true
	p_fail(p, .Sql_Syntax, "expected %s, found %q", keyword, p.current.text)
	return false
}

// p_ident accepts a bare or quoted identifier. A string literal where a name
// is required is that name, as SQLite reads it: `CREATE TABLE 't'('c')` is what
// SQLite's own full-text module writes for its shadow tables.
@(private)
p_ident :: proc(p: ^Parser) -> string {
	if p.current.kind == .Ident || p.current.kind == .Quoted_Ident || p.current.kind == .String {
		name := strings.clone(p.current.text, p.alloc)
		p.ident_start = p.current.start
		p_advance(p)
		// `main.x` names x in the database itself, as SQLite reads it; a name
		// qualified by anything else is left to the caller.
		if strings.equal_fold(name, "main") && p_is_punct(p, ".") {
			lexer, token := p_mark(p)
			p_advance(p)
			if p.current.kind == .Ident || p.current.kind == .Quoted_Ident {
				qualified := strings.clone(p.current.text, p.alloc)
				p.ident_start = p.current.start
				p_advance(p)
				return qualified
			}
			p_reset(p, lexer, token)
		}
		return name
	}
	p_fail(p, .Sql_Syntax, "expected a name, found %q", p.current.text)
	return ""
}

@(private)
p_ident_or_keyword :: proc(p: ^Parser) -> string {
	if p.current.kind != .Ident && p.current.kind != .Quoted_Ident {
		p_fail(p, .Sql_Syntax, "expected a name, found %q", p.current.text)
		return ""
	}
	name := strings.clone(p.current.text, p.alloc)
	p_advance(p)
	return name
}

// --- Statements ------------------------------------------------------------

@(private)
parse_statement :: proc(p: ^Parser) -> Statement {
	if p.current.kind != .Ident {
		p_fail(p, .Sql_Syntax, "expected a statement, found %q", p.current.text)
		return nil
	}
	if p_match_keyword(p, "load") do return parse_load_extension(p, false)
	if p_match_keyword(p, "unload") do return parse_load_extension(p, true)
	if p_is_keyword(p, "explain") {
		p_advance(p)
		// PostgreSQL's options: `EXPLAIN (FORMAT JSON, ANALYZE) ...` and
		// `EXPLAIN ANALYZE ...`. The plan is the engine's either way.
		if p_match_punct(p, "(") {
			for !p_is_punct(p, ")") && p.current.kind != .EOF do p_advance(p)
			p_expect_punct(p, ")")
		}
		for p_match_keyword(p, "analyze") || p_match_keyword(p, "verbose") {}
		query_plan := false
		if p_match_keyword(p, "query") {
			p_expect_keyword(p, "plan")
			query_plan = true
		}
		inner := new(Statement, p.alloc)
		inner^ = parse_statement(p)
		return Explain_Stmt{inner = inner, query_plan = query_plan}
	}
	if p_is_keyword(p, "alter") {
		return parse_alter_table(p)
	}
	if p_is_keyword(p, "set") {
		p_advance(p)
		// SET [SESSION | LOCAL] ROLE name | NONE: PostgreSQL's current role.
		if p_is_keyword(p, "role") || p_is_keyword(p, "session") || p_is_keyword(p, "local") {
			lexer, saved := p_mark(p)
			local := !p_match_keyword(p, "session") && p_match_keyword(p, "local")
			// SET role = x and SET role TO x are the variable's generic form,
			// which parse_set reads.
			if p_match_keyword(p, "role") && !p_is_punct(p, "=") && !p_is_keyword(p, "to") {
				def := new(Pg_Object_Def, p.alloc)
				def.kind = .Set_Role
				def.op = local ? "local" : "set"
				def.name = strings.to_lower(p_ident_or_keyword(p), p.alloc)
				return Pg_Utility_Stmt{kind = .Pg_Object, object = def}
			}
			p_reset(p, lexer, saved)
		}
		return parse_set(p)
	}
	if p_is_keyword(p, "reset") {
		p_advance(p)
		if p_match_keyword(p, "role") {
			def := new(Pg_Object_Def, p.alloc)
			def.kind = .Set_Role
			def.op = "reset"
			return Pg_Utility_Stmt{kind = .Pg_Object, object = def}
		}
		stmt: Set_Stmt
		if p_match_keyword(p, "all") {
			stmt.all = true
		} else {
			stmt.name = p_ident(p)
		}
		return stmt
	}
	if p_is_keyword(p, "show") {
		p_advance(p)
		stmt: Show_Stmt
		// The settings PostgreSQL spells in several words: SQLAlchemy asks
		// `show transaction isolation level` on every first connection.
		if p_match_keyword(p, "transaction") {
			p_expect_keyword(p, "isolation")
			p_expect_keyword(p, "level")
			stmt.name = "transaction_isolation"
		} else if p_is_keyword(p, "time") {
			p_advance(p)
			p_expect_keyword(p, "zone")
			stmt.name = "TimeZone"
		} else if p.current.kind == .Ident || p.current.kind == .Quoted_Ident {
			stmt.name = p_ident(p)
		}
		return stmt
	}
	if p_match_keyword(p, "vacuum") {
		stmt: Vacuum_Stmt
		// PostgreSQL's options (`VACUUM (ANALYZE)`, `VACUUM FULL`) and a table
		// list: the whole database is compacted either way.
		if p_match_punct(p, "(") {
			for !p_is_punct(p, ")") && p.current.kind != .EOF do p_advance(p)
			p_expect_punct(p, ")")
		}
		for p_match_keyword(p, "full") || p_match_keyword(p, "freeze") || p_match_keyword(p, "verbose") || p_match_keyword(p, "analyze") {}
		if p.current.kind == .Ident && !p_is_keyword(p, "into") || p.current.kind == .Quoted_Ident {
			for {
				p_ident(p)
				if !p_match_punct(p, ",") do break
			}
		}
		if p_match_keyword(p, "into") {
			if p.current.kind != .String {
				p_fail(p, .Sql_Syntax, "VACUUM INTO needs a file path")
				return stmt
			}
			stmt.path = p.current.text
			p_advance(p)
		}
		return stmt
	}
	if p_match_keyword(p, "attach") {
		stmt: Attach_Stmt
		p_match_keyword(p, "database")
		if p.current.kind != .String {
			p_fail(p, .Sql_Syntax, "ATTACH needs a database path")
			return stmt
		}
		stmt.path = p.current.text
		p_advance(p)
		if !p_expect_keyword(p, "as") do return stmt
		stmt.name = p_ident(p)
		return stmt
	}
	if p_match_keyword(p, "detach") {
		stmt: Detach_Stmt
		p_match_keyword(p, "database")
		stmt.name = p_ident(p)
		return stmt
	}
	if p_match_keyword(p, "truncate") {
		stmt: Truncate_Stmt
		p_match_keyword(p, "table")
		p_match_keyword(p, "only")
		stmt.name = p_ident(p)
		// PostgreSQL's options: RESTART IDENTITY starts the table's sequences
		// over; CONTINUE IDENTITY and CASCADE/RESTRICT change nothing here.
		if p_match_keyword(p, "restart") {
			p_expect_keyword(p, "identity")
			stmt.restart_identity = true
		} else if p_match_keyword(p, "continue") {
			p_expect_keyword(p, "identity")
		}
		if !p_match_keyword(p, "cascade") do p_match_keyword(p, "restrict")
		return stmt
	}
	if p_is_keyword(p, "comment") do return parse_comment(p)
	if p_is_keyword(p, "prepare") || p_is_keyword(p, "execute") || p_is_keyword(p, "deallocate") do return parse_prepared(p)
	if p_match_keyword(p, "analyze") {
		analyze: Analyze_Stmt
		// ANALYZE with no table measures every table, which is what the SQL
		// statement means when the name is left out.
		if p.current.kind == .Ident || p.current.kind == .Quoted_Ident {
			analyze.table = p_ident(p)
		}
		return analyze
	}
	if p_match_keyword(p, "describe") || p_match_keyword(p, "desc") {
		stmt: Describe_Stmt
		stmt.name = p_ident(p)
		return stmt
	}
	if p_is_keyword(p, "select") do return parse_select(p)
	if p_match_keyword(p, "with") {
		with: With_Stmt
		with.ctes, with.recursive = parse_with_ctes(p)
		// WITH in front of a write: the CTEs belong to the write, as in SQLite.
		if p_is_keyword(p, "insert") || p_is_keyword(p, "replace") || p_is_keyword(p, "update") || p_is_keyword(p, "delete") {
			return parse_write_with(p, with.ctes, with.recursive)
		}
		if select_stmt, ok := parse_select(p).(Select_Stmt); ok {
			with.select_stmt = select_stmt
		}
		return with
	}
	// VALUES stands for a select: ORDER BY, LIMIT and compound terms may follow.
	if p_is_keyword(p, "values") do return parse_select(p)
	if p_is_keyword(p, "copy") do return parse_copy(p)
	if p_is_keyword(p, "insert") || p_is_keyword(p, "replace") do return parse_insert(p)
	if p_is_keyword(p, "update") do return parse_update(p)
	if p_is_keyword(p, "delete") do return parse_delete(p)
	if p_is_keyword(p, "merge") do return parse_merge(p)
	if p_match_keyword(p, "reindex") {
		stmt: Reindex_Stmt
		if p.current.kind == .Ident || p.current.kind == .Quoted_Ident {
			stmt.name = p_ident(p)
		}
		return stmt
	}
	if p_is_keyword(p, "declare") do return parse_declare_cursor(p)
	if p_is_keyword(p, "fetch") || p_is_keyword(p, "move") do return parse_fetch(p)
	if p_is_keyword(p, "close") do return parse_close_cursor(p)
	if p_is_keyword(p, "listen") do return parse_listen(p)
	if p_is_keyword(p, "unlisten") do return parse_unlisten(p)
	if p_is_keyword(p, "notify") do return parse_notify(p)
	if p_is_keyword(p, "grant") do return parse_grant(p, false)
	if p_is_keyword(p, "revoke") do return parse_grant(p, true)
	if p_is_keyword(p, "create") do return parse_create(p)
	if p_is_keyword(p, "drop") do return parse_drop(p)
	if p_match_keyword(p, "begin") {
		// SQLite's lock modes: one writer at a time is the engine's only mode, so
		// all three open the same transaction.
		if !p_match_keyword(p, "deferred") && !p_match_keyword(p, "immediate") {
			p_match_keyword(p, "exclusive")
		}
		p_match_keyword(p, "transaction")
		return Begin_Stmt{}
	}
	// END is SQLite's (and PostgreSQL's) other spelling of COMMIT.
	if p_match_keyword(p, "commit") || p_match_keyword(p, "end") {
		p_match_keyword(p, "transaction")
		return Commit_Stmt{}
	}
	if p_match_keyword(p, "rollback") {
		p_match_keyword(p, "transaction")
		if p_match_keyword(p, "to") {
			p_match_keyword(p, "savepoint")
			return Savepoint_Stmt{name = p_ident(p), kind = .Rollback_To}
		}
		return Rollback_Stmt{}
	}
	if p_match_keyword(p, "savepoint") {
		return Savepoint_Stmt{name = p_ident(p), kind = .Set}
	}
	if p_match_keyword(p, "release") {
		p_match_keyword(p, "savepoint")
		return Savepoint_Stmt{name = p_ident(p), kind = .Release}
	}
	// DO [LANGUAGE l] 'body': an anonymous PL/pgSQL block, run once.
	if p_is_keyword(p, "do") {
		p_advance(p)
		stmt := new(Pg_Object_Def, p.alloc)
		stmt.kind = .Do
		stmt.language = "plpgsql"
		if p_match_keyword(p, "language") do stmt.language = strings.to_lower(p_ident_or_keyword(p), p.alloc)
		if p.current.kind != .String {
			p_fail(p, .Sql_Syntax, "DO expects a body in quotes or $$")
			return nil
		}
		stmt.body = strings.clone(p.current.text, p.alloc)
		p_advance(p)
		if p_match_keyword(p, "language") do stmt.language = strings.to_lower(p_ident_or_keyword(p), p.alloc)
		return Pg_Utility_Stmt{kind = .Pg_Object, object = stmt}
	}
	p_fail(p, .Sql_Syntax, "unknown statement %q", p.current.text)
	return nil
}

// COPY_OPTION is one option a COPY statement accepts.
@(private)
Copy_Option :: enum {
	Format,
	Header,
	Delimiter,
	Null,
}

@(private)
copy_option_from_name :: proc(name: string) -> (Copy_Option, bool) {
	switch {
	case strings.equal_fold(name, "format"):
		return .Format, true
	case strings.equal_fold(name, "header"):
		return .Header, true
	case strings.equal_fold(name, "delimiter"):
		return .Delimiter, true
	case strings.equal_fold(name, "null"):
		return .Null, true
	}
	return .Format, false
}

// parse_copy reads `COPY table [(cols)] {FROM|TO} {STDIN|STDOUT|'path'} [(opts)]`.
// PostgreSQL's old option syntax (`CSV HEADER`, `DELIMITER ','`) is accepted next
// to the parenthesized one, because both are in the field.
@(private)
parse_copy :: proc(p: ^Parser) -> Statement {
	p_expect_keyword(p, "copy")
	stmt: Copy_Stmt
	if p_match_punct(p, "(") {
		// COPY (SELECT ...) TO: the query's rows, which psycopg and pandas
		// read this way.
		stmt.query = parse_scalar_subquery(p)
		p_expect_punct(p, ")")
		if p_is_keyword(p, "from") {
			p_fail(p, .Sql_Syntax, "COPY (query) can only be copied TO")
			return stmt
		}
	} else do stmt.table = p_ident(p)
	if stmt.query == nil && p_match_punct(p, "(") {
		names := make([dynamic]string, 0, 4, p.alloc)
		for {
			append(&names, p_ident(p))
			if !p_match_punct(p, ",") do break
		}
		p_expect_punct(p, ")")
		stmt.columns = names[:]
	}
	if p_match_keyword(p, "from") {
		stmt.from = true
	} else if p_match_keyword(p, "to") {
		stmt.from = false
	} else {
		p_fail(p, .Sql_Syntax, "COPY needs FROM or TO")
		return stmt
	}
	if p_match_keyword(p, "stdin") {
		stmt.target = .Stdin
	} else if p_match_keyword(p, "stdout") {
		stmt.target = .Stdout
	} else if p.current.kind == .String {
		stmt.target = .File
		stmt.path = strings.clone(p.current.text, p.alloc)
		p_advance(p)
	} else {
		p_fail(p, .Sql_Syntax, "COPY needs STDIN, STDOUT or a file path")
		return stmt
	}
	if stmt.from && stmt.target == .Stdout {
		p_fail(p, .Sql_Syntax, "COPY ... FROM cannot read STDOUT")
		return stmt
	}
	if !stmt.from && stmt.target == .Stdin {
		p_fail(p, .Sql_Syntax, "COPY ... TO cannot write STDIN")
		return stmt
	}
	p_match_keyword(p, "with")
	parenthesized := p_match_punct(p, "(")
	has_null := false
	for {
		if p.current.kind != .Ident && p.current.kind != .Quoted_Ident do break
		option, known := copy_option_from_name(p.current.text)
		if !known do break
		p_advance(p)
		#partial switch option {
		case .Format:
			format := p_ident_or_keyword(p)
			switch {
			case strings.equal_fold(format, "text"):
				stmt.format = .Text
			case strings.equal_fold(format, "csv"):
				stmt.format = .Csv
			case:
				p_fail(p, .Sql_Unsupported, "COPY format %q is not supported: text or csv", format)
				return stmt
			}
		case .Header:
			// `HEADER` alone means true; `HEADER true` and `HEADER false` are the
			// explicit forms.
			stmt.header = true
			if p_is_keyword(p, "true") || p_is_keyword(p, "on") || p_is_keyword(p, "1") {
				p_advance(p)
			} else if p_is_keyword(p, "false") || p_is_keyword(p, "off") || p_is_keyword(p, "0") {
				stmt.header = false
				p_advance(p)
			}
		case .Delimiter:
			p_match_keyword(p, "as")
			if p.current.kind != .String {
				p_fail(p, .Sql_Syntax, "DELIMITER needs a string")
				return stmt
			}
			if len(p.current.text) != 1 {
				p_fail(p, .Sql_Syntax, "DELIMITER must be one byte, found %q", p.current.text)
				return stmt
			}
			stmt.delimiter = p.current.text[0]
			p_advance(p)
		case .Null:
			p_match_keyword(p, "as")
			if p.current.kind != .String {
				p_fail(p, .Sql_Syntax, "NULL needs a string")
				return stmt
			}
			stmt.null_text = strings.clone(p.current.text, p.alloc)
			has_null = true
			p_advance(p)
		}
		if parenthesized && !p_match_punct(p, ",") do break
	}
	if parenthesized do p_expect_punct(p, ")")
	if !has_null {
		// The format decides the default, and an option could have changed the
		// format after another one was read.
		stmt.null_text = stmt.format == .Csv ? "" : "\\N"
	}
	return stmt
}

// parse_declare_cursor reads `DECLARE name [[NO] SCROLL] CURSOR [WITH HOLD] FOR
// query`. The modes PostgreSQL allows (BINARY, INSENSITIVE, WITH HOLD) are read
// and refused, except SCROLL and NO SCROLL, which only say how the client may
// move the cursor and are both answered (the cursor always can).
@(private)
parse_declare_cursor :: proc(p: ^Parser) -> Statement {
	p_expect_keyword(p, "declare")
	stmt: Declare_Cursor_Stmt
	stmt.name = p_ident(p)
	for {
		if p_match_keyword(p, "scroll") {
			stmt.scroll = true
			continue
		}
		if p_match_keyword(p, "no") {
			if p_expect_keyword(p, "scroll") == false do return stmt
			stmt.no_scroll = true
			continue
		}
		if p_match_keyword(p, "binary") {
			p_fail(p, .Sql_Unsupported, "a BINARY cursor is not supported")
			return stmt
		}
		if p_match_keyword(p, "insensitive") {
			continue
		}
		break
	}
	if p_expect_keyword(p, "cursor") == false do return stmt
	if p_match_keyword(p, "with") {
		if p_expect_keyword(p, "hold") == false do return stmt
		stmt.hold = true
	}
	if p_match_keyword(p, "without") {
		if p_expect_keyword(p, "hold") == false do return stmt
	}
	if p_expect_keyword(p, "for") == false do return stmt
	if select_stmt, ok := parse_select(p).(Select_Stmt); ok {
		stmt.query = select_stmt
	}
	return stmt
}

// parse_fetch reads `FETCH [direction] [FROM|IN] name` and its MOVE twin.
@(private)
parse_fetch :: proc(p: ^Parser) -> Statement {
	stmt: Fetch_Stmt
	stmt.move = p_is_keyword(p, "move")
	p_advance(p)
	stmt.direction = .Next
	// The direction is optional; `FETCH FROM c` is one row.
	if p_is_keyword(p, "next") {
		p_advance(p)
		stmt.direction = .Next
	} else if p_is_keyword(p, "prior") {
		p_advance(p)
		stmt.direction = .Prior
	} else if p_is_keyword(p, "first") {
		p_advance(p)
		stmt.direction = .First
	} else if p_is_keyword(p, "last") {
		p_advance(p)
		stmt.direction = .Last
	} else if p_is_keyword(p, "absolute") {
		p_advance(p)
		stmt.direction = .Absolute
		stmt.count = parse_fetch_count(p)
	} else if p_is_keyword(p, "relative") {
		p_advance(p)
		stmt.direction = .Relative
		stmt.count = parse_fetch_count(p)
	} else if p_is_keyword(p, "forward") || p_is_keyword(p, "backward") {
		stmt.direction = p_is_keyword(p, "forward") ? .Forward : .Backward
		p_advance(p)
		if p_match_keyword(p, "all") do stmt.count = 0
		else do stmt.count = parse_fetch_count(p, false)
	} else if p_match_keyword(p, "all") {
		stmt.direction = .All
	} else if p.current.kind == .Number {
		// `FETCH 10 FROM c` is FORWARD 10.
		stmt.direction = .Forward
		stmt.count = parse_fetch_count(p)
	}
	p_match_keyword(p, "from")
	p_match_keyword(p, "in")
	stmt.name = p_ident(p)
	return stmt
}

// parse_fetch_count reads the number a direction or a position takes. A negative
// position is legal (`FETCH ABSOLUTE -1`); `required` is false for FORWARD and
// BACKWARD, where the number may be left out.
@(private)
parse_fetch_count :: proc(p: ^Parser, required := true) -> int {
	if p.current.kind != .Number {
		if required {
			p_fail(p, .Sql_Syntax, "expected a number, found %q", p.current.text)
		}
		return 0
	}
	text := p.current.text
	p_advance(p)
	value: i64
	negative := false
	if len(text) > 0 && text[0] == '-' {
		negative = true
		text = text[1:]
	}
	for c in text {
		if c < '0' || c > '9' {
			p_fail(p, .Sql_Syntax, "%q is not a row count", p.current.text)
			return 0
		}
		value = value * 10 + i64(c - '0')
	}
	return int(negative ? -value : value)
}

// parse_listen and its two neighbours read the channel and its payload. A channel
// is an identifier or a text literal, as PostgreSQL accepts both.
@(private)
parse_channel :: proc(p: ^Parser) -> string {
	if p.current.kind == .String {
		text := strings.clone(p.current.text, p.alloc)
		p_advance(p)
		return text
	}
	return p_ident(p)
}

@(private)
parse_listen :: proc(p: ^Parser) -> Statement {
	p_expect_keyword(p, "listen")
	return Listen_Stmt{channel = parse_channel(p)}
}

@(private)
parse_unlisten :: proc(p: ^Parser) -> Statement {
	p_expect_keyword(p, "unlisten")
	if p_match_punct(p, "*") do return Unlisten_Stmt{all = true}
	return Unlisten_Stmt{channel = parse_channel(p)}
}

@(private)
parse_notify :: proc(p: ^Parser) -> Statement {
	p_expect_keyword(p, "notify")
	stmt: Notify_Stmt
	stmt.channel = parse_channel(p)
	if p_match_punct(p, ",") {
		if p.current.kind == .String {
			stmt.payload = strings.clone(p.current.text, p.alloc)
			p_advance(p)
		}
	}
	return stmt
}

@(private)
parse_close_cursor :: proc(p: ^Parser) -> Statement {
	p_expect_keyword(p, "close")
	stmt: Close_Cursor_Stmt
	if p_match_keyword(p, "all") {
		stmt.all = true
		return stmt
	}
	stmt.name = p_ident(p)
	return stmt
}

// p_next_is reports whether the token after the current one is `keyword`. The
// parser keeps one token, and the lexer is a value, so two tokens of lookahead
// cost nothing: `GROUPING` may start `GROUPING SETS` or a function call.
// p_next_punct reports whether the token after the current one is `text`.
@(private)
p_next_punct :: proc(p: ^Parser, text: string) -> bool {
	saved_lexer := p.lexer
	saved := p.current
	p_advance(p)
	matched := p_is_punct(p, text)
	p.lexer = saved_lexer
	p.current = saved
	return matched
}

@(private)
p_next_is :: proc(p: ^Parser, keyword: string) -> bool {
	saved_lexer := p.lexer
	saved := p.current
	p_advance(p)
	matched := p_is_keyword(p, keyword)
	p.lexer = saved_lexer
	p.current = saved
	return matched
}

// group_expression_add appends an expression to the GROUP BY list unless an
// equal one is already there, and answers its position. The sets index into that
// list, so the same column in two sets has to be one entry: two entries would
// make the projection look up the wrong one.
@(private)
group_expression_add :: proc(p: ^Parser, groups: ^[dynamic]^Expr, expr: ^Expr) -> int {
	// A list that ends where an expression was due (`GROUP BY` at the end of
	// the text) has no expression to look at: the parse already failed.
	if expr == nil do return 0
	if column, is_column := expr^.(Column_Expr); is_column {
		for other, index in groups^ {
			other_column, other_is_column := other^.(Column_Expr)
			if !other_is_column do continue
			if !strings.equal_fold(other_column.name, column.name) do continue
			if !strings.equal_fold(other_column.table, column.table) do continue
			return index
		}
	}
	append(groups, expr)
	return len(groups) - 1
}

// ordinal_suffix is the English ending of a position: 1st, 2nd, 3rd, 11th.
@(private)
ordinal_suffix :: proc(n: i64) -> string {
	if n % 100 >= 11 && n % 100 <= 13 do return "th"
	switch n % 10 {
	case 1:
		return "st"
	case 2:
		return "nd"
	case 3:
		return "rd"
	}
	return "th"
}

// parse_group_by reads the GROUP BY list. A plain list is one set of every
// expression; `ROLLUP`, `CUBE` and `GROUPING SETS` add their own sets, and
// anything beside them multiplies them: `GROUP BY a, ROLLUP(b, c)` groups by
// (a, b, c), (a, b) and (a).
@(private)
parse_group_by :: proc(p: ^Parser, select: ^Select_Stmt) {
	groups := make([dynamic]^Expr, 0, 2, p.alloc)
	// current is the list of sets built so far; it starts as the one empty set.
	current := make([dynamic][dynamic]int, 0, 8, p.alloc)
	append(&current, make([dynamic]int, 0, 4, p.alloc))
	grouping := false
	terms := 0
	for {
		terms += 1
		if terms > SQL_MAX_COLUMN {
			p_fail(p, .Sql_Syntax, "too many terms in GROUP BY clause")
			return
		}
		if p_is_keyword(p, "rollup") || p_is_keyword(p, "cube") {
			grouping = true
			cube := p_is_keyword(p, "cube")
			p_advance(p)
			p_expect_punct(p, "(")
			positions := make([dynamic]int, 0, 2, p.alloc)
			for {
				append(&positions, group_expression_add(p, &groups, parse_expression(p)))
				if !p_match_punct(p, ",") do break
			}
			p_expect_punct(p, ")")
			produced := make([dynamic][dynamic]int, 0, len(positions) + 1, p.alloc)
			if cube {
				// Every subset, smallest first, which is the order PostgreSQL
				// answers them: () first, then each single column, then the pairs.
				for mask in 0 ..< 1 << uint(len(positions)) {
					set := make([dynamic]int, 0, len(positions), p.alloc)
					for position, bit in positions {
						if mask & (1 << uint(bit)) != 0 do append(&set, position)
					}
					append(&produced, set)
				}
			} else {
				// The prefixes, from every expression down to none.
				for size := len(positions); size >= 0; size -= 1 {
					set := make([dynamic]int, 0, size, p.alloc)
					append(&set, ..positions[:size])
					append(&produced, set)
				}
			}
			current = group_sets_multiply(current, produced, p.alloc)
			if !p_match_punct(p, ",") do break
			continue
		}
		if p_is_keyword(p, "grouping") && p_next_is(p, "sets") {
			grouping = true
			p_advance(p)
			p_advance(p)
			p_expect_punct(p, "(")
			produced := make([dynamic][dynamic]int, 0, 4, p.alloc)
			for {
				set := make([dynamic]int, 0, 2, p.alloc)
				if p_match_punct(p, "(") {
					// `(a, b)` is one set; `()` is the empty one.
					if !p_match_punct(p, ")") {
						for {
							append(&set, group_expression_add(p, &groups, parse_expression(p)))
							if !p_match_punct(p, ",") do break
						}
						p_expect_punct(p, ")")
					}
				} else {
					append(&set, group_expression_add(p, &groups, parse_expression(p)))
				}
				append(&produced, set)
				if !p_match_punct(p, ",") do break
			}
			p_expect_punct(p, ")")
			current = group_sets_multiply(current, produced, p.alloc)
			if !p_match_punct(p, ",") do break
			continue
		}
		index := group_expression_add(p, &groups, parse_expression(p))
		if p.err.kind != .None do return
		for k in 0 ..< len(current) do append(&current[k], index)
		if !p_match_punct(p, ",") do break
	}
	// An integer is a position in the select list, as in ORDER BY: `GROUP BY 1`
	// groups by the first column, not by the constant 1. Behind a `*` the
	// positions are known once the sources are (group_by_expressions).
	starred := false
	for item in select.projections do starred ||= item.star
	for &group, term in groups {
		if starred do break
		literal, is_literal := group^.(Literal_Expr)
		if !is_literal || literal.value.kind != .Int do continue
		position := literal.value.i
		if position < 1 || position > i64(len(select.projections)) {
			p_fail(p, .Invalid_Argument, "%d%s GROUP BY term out of range - should be between 1 and %d", term + 1, ordinal_suffix(i64(term + 1)), len(select.projections))
			return
		}
		item := select.projections[position - 1]
		if item.star || item.expr == nil do continue
		group = item.expr
	}
	select.group_by = groups[:]
	if !grouping do return
	sets := make([][]int, len(current), p.alloc)
	for set, k in current do sets[k] = set[:]
	select.group_sets = sets
}

// group_sets_multiply crosses the sets gathered so far with the ones a construct
// produced.
@(private)
group_sets_multiply :: proc(
	current: [dynamic][dynamic]int,
	produced: [dynamic][dynamic]int,
	alloc: mem.Allocator,
) -> [dynamic][dynamic]int {
	out := make([dynamic][dynamic]int, 0, len(current) * len(produced), alloc)
	for left in current {
		for right in produced {
			merged := make([dynamic]int, 0, len(left) + len(right), alloc)
			append(&merged, ..left[:])
			append(&merged, ..right[:])
			append(&out, merged)
		}
	}
	return out
}

@(private)
parse_alter_table :: proc(p: ^Parser) -> Statement {
	p_expect_keyword(p, "alter")
	if p_match_keyword(p, "sequence") do return parse_sequence(p, .Alter_Sequence)
	if p_is_keyword(p, "role") || p_is_keyword(p, "user") {
		p_advance(p)
		return parse_pg_role(p, "alter")
	}
	if p_match_keyword(p, "policy") do return parse_pg_policy(p, "alter")
	// ALTER DEFAULT PRIVILEGES [FOR ROLE r] [IN SCHEMA s] GRANT ... ON TABLES TO r.
	if p_match_keyword(p, "default") {
		p_expect_keyword(p, "privileges")
		for p_match_keyword(p, "for") || p_match_keyword(p, "in") {
			p_advance(p)
			_ = p_ident(p)
		}
		revoke := p_is_keyword(p, "revoke")
		if !revoke && !p_is_keyword(p, "grant") {
			p_fail(p, .Sql_Syntax, "ALTER DEFAULT PRIVILEGES expects GRANT or REVOKE")
			return nil
		}
		stmt := parse_grant(p, revoke)
		if utility, is_utility := stmt.(Pg_Utility_Stmt); is_utility && utility.object != nil do utility.object.defaults = true
		return stmt
	}
	p_expect_keyword(p, "table")
	stmt: Alter_Table_Stmt
	stmt.table = p_ident(p)
	// ENABLE | DISABLE | FORCE | NO FORCE ROW LEVEL SECURITY.
	if p_is_keyword(p, "enable") || p_is_keyword(p, "disable") || p_is_keyword(p, "force") || p_is_keyword(p, "no") {
		def := new(Pg_Object_Def, p.alloc)
		def.kind = .Row_Security
		def.table = stmt.table
		def.op = strings.to_lower(p.current.text, p.alloc)
		p_advance(p)
		if def.op == "no" {
			p_expect_keyword(p, "force")
			def.op = "no force"
		}
		p_expect_keyword(p, "row")
		p_expect_keyword(p, "level")
		p_expect_keyword(p, "security")
		return Pg_Utility_Stmt{kind = .Pg_Object, object = def}
	}
	if p_match_keyword(p, "rename") {
		if p_match_keyword(p, "column") {
			stmt.rename_column = p_ident(p)
			p_expect_keyword(p, "to")
			stmt.rename_to = p_ident(p)
			return stmt
		}
		// `RENAME a TO b` is the same statement without the optional COLUMN.
		if !p_is_keyword(p, "to") {
			stmt.rename_column = p_ident(p)
			p_expect_keyword(p, "to")
			stmt.rename_to = p_ident(p)
			return stmt
		}
		p_expect_keyword(p, "to")
		stmt.rename_to = p_ident(p)
		return stmt
	}
	if p_match_keyword(p, "drop") {
		p_match_keyword(p, "column")
		stmt.drop_column = p_ident(p)
		return stmt
	}
	// ALTER [COLUMN] name [SET DATA] TYPE type. SQLite has no such statement (it
	// asks for a table rebuild), Standard SQL spells it `SET DATA TYPE` and
	// PostgreSQL spells it `TYPE`; both are accepted rather than one of them.
	if p_match_keyword(p, "alter") {
		p_match_keyword(p, "column")
		column_name := p_ident(p)
		// SET DEFAULT x, DROP DEFAULT, SET NOT NULL, DROP NOT NULL.
		attribute := p_is_keyword(p, "drop")
		if p_is_keyword(p, "set") {
			lexer, saved := p_mark(p)
			p_advance(p)
			attribute = !p_is_keyword(p, "data")
			p_reset(p, lexer, saved)
		}
		if attribute {
			setting := p_match_keyword(p, "set")
			if !setting do p_advance(p)
			stmt.change = new(Alter_Change, p.alloc)
			stmt.change.attr_column = column_name
			if p_match_keyword(p, "default") {
				if setting {
					start := token_offset(p.lexer.src, p.current.line, p.current.column)
					stmt.change.set_default = parse_unary(p)
					end := p.current.kind == .EOF ? len(p.lexer.src) : token_offset(p.lexer.src, p.current.line, p.current.column)
					if start >= 0 && end >= start && end <= len(p.lexer.src) do stmt.change.default_sql = strings.trim_space(p.lexer.src[start:end])
				} else {
					stmt.change.drop_default = true
				}
				return stmt
			}
			p_expect_keyword(p, "not")
			p_expect_keyword(p, "null")
			stmt.change.set_not_null = setting
			stmt.change.drop_not_null = !setting
			return stmt
		}
		stmt.alter_column = column_name
		if !p_match_keyword(p, "type") {
			p_match_keyword(p, "set")
			p_match_keyword(p, "data")
			p_expect_keyword(p, "type")
		}
		type_name := p_ident_or_keyword(p)
		kind, width, type_ok := type_kind_from_name(type_name)
		if !type_ok {
			p_fail(p, .Sql_Syntax, "unknown column type %q", type_name)
			return stmt
		}
		stmt.alter_type = Column_Type{kind = kind, width = width}
		if p_skip_type_words(p, strings.to_upper(type_name, context.temp_allocator)) do stmt.alter_type.width = TIMESTAMP_ZONED
		p_type_modifiers(p, &stmt.alter_type, strings.to_upper(type_name, context.temp_allocator))
		return stmt
	}
	if p_expect_keyword(p, "add") == false do return stmt
	// ADD CONSTRAINT name PRIMARY KEY (a, b) | UNIQUE (a, b).
	if p_match_keyword(p, "constraint") {
		stmt.change = new(Alter_Change, p.alloc)
		stmt.change.constraint_name = p_ident(p)
		if p_match_keyword(p, "primary") {
			p_expect_keyword(p, "key")
			stmt.change.constraint_primary = true
		} else if !p_match_keyword(p, "unique") {
			p_fail(p, .Sql_Unsupported, "ADD CONSTRAINT takes PRIMARY KEY or UNIQUE")
			return stmt
		}
		p_expect_punct(p, "(")
		names := make([dynamic]string, 0, 2, p.alloc)
		for {
			append(&names, p_ident(p))
			if !p_match_punct(p, ",") do break
		}
		p_expect_punct(p, ")")
		stmt.change.constraint_columns = names[:]
		return stmt
	}
	p_match_keyword(p, "column")
	stmt.column.name = p_ident(p)
	p.object_start = p.ident_start
	// The type may be absent, or any words SQLite reads by affinity.
	type_start := p.prev_end
	words := make([dynamic]string, 0, 2, context.temp_allocator)
	for (p.current.kind == .Ident || p.current.kind == .Quoted_Ident) && !p_column_constraint_ahead(p) {
		append(&words, p.current.text)
		p_advance(p)
	}
	if len(words) > 0 && p_match_punct(p, "(") {
		for !p_is_punct(p, ")") && p.current.kind != .EOF do p_advance(p)
		p_expect_punct(p, ")")
	}
	if len(words) > 0 do stmt.add_declared = p_text_since(p, type_start)
	if len(words) == 1 {
		if kind, width, type_ok := type_kind_from_name(words[0]); type_ok {
			stmt.column.type = Column_Type{kind = kind, width = width}
		} else {
			stmt.column.type = sqlite_affinity_type(words[0])
		}
	} else {
		stmt.column.type = sqlite_affinity_type(strings.join(words[:], " ", context.temp_allocator))
	}
	// The constraints come in any order, as in SQLite: Django adds a nullable
	// column as `char(32) NULL`, and writes the DEFAULT before or after NOT
	// NULL. A constraint's name is read and kept nowhere, as SQLite keeps it
	// only in the CREATE text.
	for p.err.kind == .None {
		if p_match_keyword(p, "constraint") {
			_ = p_ident(p)
		} else if p_match_keyword(p, "null") {
		} else if p_match_keyword(p, "not") {
			p_expect_keyword(p, "null")
			stmt.column.not_null = true
		} else if p_match_keyword(p, "default") {
			// A signed number is a literal too, as SQLite reads it: `DEFAULT -3`.
			expr := parse_unary(p)
			if value, is_literal := added_default_literal(expr); is_literal {
				stmt.column.has_default = true
				stmt.column.default_value = value
			} else {
				p_fail(p, .Sql_Syntax, "the default of an added column must be a literal")
			}
		} else {
			break
		}
	}
	if p.err.kind == .None && stmt.column.not_null && stmt.column.has_default && stmt.column.default_value.kind == .Null {
		p_fail(p, .Sql_Syntax, "a NOT NULL column cannot default to NULL")
	}
	return stmt
}

// added_default_literal reads an added column's default: a literal, or a
// number under a sign.
@(private)
added_default_literal :: proc(expr: ^Expr) -> (Value, bool) {
	if expr == nil do return {}, false
	#partial switch node in expr^ {
	case Literal_Expr:
		return node.value, true
	case Unary_Expr:
		if node.op != .Neg && node.op != .Plus do return {}, false
		operand, is_literal := added_default_literal(node.operand)
		if !is_literal do return {}, false
		#partial switch operand.kind {
		case .Int, .Uint, .Float:
		case:
			return {}, false
		}
		if node.op == .Plus do return operand, true
		negated, err := eval_unary(.Neg, operand)
		if err.kind != .None {
			error_free(&err)
			return {}, false
		}
		return negated, true
	}
	return {}, false
}

@(private)
parse_scalar_subquery :: proc(p: ^Parser) -> ^Select_Stmt {
	// `(WITH c AS (...) SELECT ...)`: the subquery keeps its CTEs.
	inner: ^Select_Ctes
	if p_match_keyword(p, "with") {
		inner = new(Select_Ctes, p.alloc)
		inner.ctes, inner.recursive = parse_with_ctes(p)
	}
	statement := parse_select(p)
	if select, ok := statement.(Select_Stmt); ok {
		out := new(Select_Stmt, p.alloc)
		out^ = select
		out.inner_ctes = inner
		return out
	}
	p_fail(p, .Sql_Syntax, "a subquery must be a SELECT")
	return nil
}

// parse_select reads a SELECT, or a VALUES in its place, and the clauses and
// compound terms after it. `term` is set for a later term of a compound.
parse_select :: proc(p: ^Parser, term := false) -> Statement {
	select: Select_Stmt
	// A SELECT inside a SELECT nests the parse, the resolve and the run alike;
	// past MAX_SELECT_DEPTH the statement is refused, as SQLite refuses it with
	// "parser stack overflow", instead of overflowing the stack (AUDIT-14 R-9).
	if p.select_depth >= MAX_SELECT_DEPTH {
		p_fail(p, .Sql_Unsupported, "SELECTs nest deeper than %d levels", MAX_SELECT_DEPTH)
		return select
	}
	p.select_depth += 1
	defer p.select_depth -= 1
	if p_is_keyword(p, "values") {
		select = parse_values_select(p)
		// A VALUES of several rows is one term of a compound, as in SQLite:
		// `SELECT 1 UNION VALUES (2), (1)` is 1 UNION (2 UNION ALL 1). Its rows
		// are a chain of UNION ALL inside it, so it is read as a derived table
		// when another term comes before or after it.
		if len(select.compound) > 0 && (term || p_is_keyword(p, "union") || p_is_keyword(p, "intersect") || p_is_keyword(p, "except")) {
			select = values_as_derived(p, select)
		}
		// As in SQLite, a VALUES takes no ORDER BY or LIMIT of its own: only a
		// compound term may follow it, and the last term's apply to the whole.
		parse_select_tail(p, &select, clauses = false)
		select.id = p_node_id(p)
		return select
	}
	windows_mark := len(p.windows)
	p_expect_keyword(p, "select")
	if p_match_keyword(p, "distinct") {
		// PostgreSQL's DISTINCT ON (exprs): first row per group.
		if p_is_keyword(p, "on") {
			p_advance(p)
			p_expect_punct(p, "(")
			on := make([dynamic]^Expr, 0, 1, p.alloc)
			for {
				append(&on, parse_expression(p))
				if !p_match_punct(p, ",") do break
			}
			p_expect_punct(p, ")")
			select.distinct_on = on[:]
		} else {
			select.is_distinct = true
		}
	}
	projections := make([dynamic]Select_Item, 0, 4, p.alloc)
	for {
		item: Select_Item
		if p_is_punct(p, "*") {
			p_advance(p)
			item.star = true
		} else {
			start := p.prev_end
			item.expr = parse_expression(p)
			item.text = p_text_since(p, start)
		}
		// `*` and `t.*` take no alias, as in SQLite: `SELECT * FRM t` fails at
		// FRM rather than naming the star.
		star_expr := false
		if item.expr != nil do _, star_expr = item.expr^.(Star_Expr)
		if item.star || star_expr {
		} else if p_match_keyword(p, "as") {
			item.alias = p_ident(p)
		} else if (p.current.kind == .Ident || p.current.kind == .Quoted_Ident) && !p_is_clause_keyword(p) {
			// A trailing bare name is the alias, as SQL allows.
			item.alias = p_ident(p)
		}
		append(&projections, item)
		if !p_match_punct(p, ",") do break
		if len(projections) >= SQL_MAX_COLUMN {
			p_fail(p, .Sql_Syntax, "too many columns in result set")
			break
		}
	}
	select.projections = projections[:]
	// FROM is optional: without it the projections evaluate once, as in
	// `SELECT 1 + 2`.
	if p_match_keyword(p, "from") {
		// Parenthesized joins, `(a JOIN b ON x) JOIN c` and `a JOIN (b JOIN c
		// ON y) ON x`, are read flat: `groups` holds, for each open
		// parenthesis, the join it opened at (-1 before the first table).
		groups := make([dynamic]int, 0, 0, context.temp_allocator)
		// The count is read once: a range's bound is read again each turn.
		leading := p_open_join_groups(p)
		for _ in 0 ..< leading do append(&groups, -1)
		select.from = parse_table_ref(p)
		joins := make([dynamic]Join_Clause, 0, 1, p.alloc)
		for {
			if len(groups) > 0 && p_is_punct(p, ")") {
				if !p_close_join_group(p, &groups, joins[:]) do break
				continue
			}
			// `FROM a, b` is a cross join; SQLite accepts it and clients use it
			// to attach a table-valued function to a table.
			if p_match_punct(p, ",") {
				cross: Join_Clause
				cross.table = parse_table_ref(p)
				append(&joins, cross)
				continue
			}
			kind := Join_Kind.Inner
			natural := false
			if p_match_keyword(p, "inner") {
				if !p_expect_keyword(p, "join") do break
			} else if p_is_keyword(p, "left") || p_is_keyword(p, "right") || p_is_keyword(p, "full") {
				switch {
				case strings.equal_fold(p.current.text, "left"):
					kind = .Left
				case strings.equal_fold(p.current.text, "right"):
					kind = .Right
				case:
					kind = .Full
				}
				p_advance(p)
				p_match_keyword(p, "outer")
				if !p_expect_keyword(p, "join") do break
			} else if p_is_keyword(p, "cross") {
				p_advance(p)
				kind = .Cross
				if !p_expect_keyword(p, "join") do break
			} else if p_match_keyword(p, "natural") {
				// NATURAL [LEFT | RIGHT | FULL | INNER] JOIN: the columns come when
				// the tables are known.
				natural = true
				if p_match_keyword(p, "left") {
					kind = .Left
				} else if p_match_keyword(p, "right") {
					kind = .Right
				} else if p_match_keyword(p, "full") {
					kind = .Full
				} else {
					_ = p_match_keyword(p, "inner")
				}
				if kind != .Inner do p_match_keyword(p, "outer")
				if !p_expect_keyword(p, "join") do break
			} else if !p_match_keyword(p, "join") {
				break
			}
			join: Join_Clause
			join.kind = kind
			join.natural = natural
			if opened := p_open_join_groups(p); opened > 0 {
				// A group after a LEFT JOIN keeps its rows apart from the table
				// on the left (Join_Clause.span); after RIGHT or FULL it is not
				// read.
				if kind == .Right || kind == .Full {
					p_fail(p, .Sql_Unsupported, "a parenthesized join after a RIGHT or FULL join is not supported")
					break
				}
				for _ in 0 ..< opened do append(&groups, len(joins))
			}
			join.table = parse_table_ref(p)
			if p_match_keyword(p, "on") {
				join.on = parse_expression(p)
			} else if p_is_keyword(p, "using") {
				p_advance(p)
				join.using_columns = parse_using_columns(p)
				join.on = parse_using_condition(p, select.from, joins[:], join.table, join.using_columns)
			}
			append(&joins, join)
		}
		select.joins = joins[:]
	}
	if p_match_keyword(p, "where") {
		select.where_clause = parse_expression(p)
	}
	if p_match_keyword(p, "group") {
		p_expect_keyword(p, "by")
		parse_group_by(p, &select)
	}
	if p_match_keyword(p, "having") {
		select.having = parse_expression(p)
	}
	// WINDOW name AS (spec), ...: windows the calls of this select name.
	definitions := make([dynamic]Window_Definition, 0, 0, p.alloc)
	if p_match_keyword(p, "window") {
		for p.err.kind == .None {
			definition: Window_Definition
			definition.name = p_ident(p)
			p_expect_keyword(p, "as")
			p_expect_punct(p, "(")
			if base := parse_window_spec(p, &definition.spec); len(base) > 0 {
				// A definition may build on one defined before it.
				_ = window_chain(p, &definition.spec, base, true, definitions[:])
			}
			append(&definitions, definition)
			if !p_match_punct(p, ",") do break
		}
	}
	if p_match_keyword(p, "order") {
		p_expect_keyword(p, "by")
		select.order_by = parse_order_items(p)
	}
	// The windows of this select's projection, HAVING and ORDER BY take their
	// definitions; a subquery's were resolved by its own select.
	for i in windows_mark ..< len(p.windows) {
		if p.err.kind != .None do break
		pending := p.windows[i]
		if window, is_window := &pending.expr.(Window_Expr); is_window {
			_ = window_chain(p, window, pending.base, pending.parenthesized, definitions[:])
		}
	}
	resize(&p.windows, windows_mark)
	// A term of a compound stops at the next UNION, INTERSECT or EXCEPT: the
	// compound's loop reads it. A term that read the rest of the chain itself
	// recursed once per term, and 200 terms overflowed the stack.
	parse_select_tail(p, &select, compounds = !term)
	select.id = p_node_id(p)
	return select
}

// parse_select_tail reads what may follow a select's core: LIMIT and OFFSET
// (unless `clauses` is false), and the UNION, INTERSECT and EXCEPT terms that
// chain more selects.
@(private)
parse_select_tail :: proc(p: ^Parser, select: ^Select_Stmt, clauses := true, compounds := true) {
	if clauses && p_match_keyword(p, "limit") {
		// `LIMIT ALL` is no limit (PostgreSQL).
		// `LIMIT ALL` is no limit at all (PostgreSQL).
		if !p_match_keyword(p, "all") do select^.limit = parse_expression(p)
		// SQLite's `LIMIT <offset>, <count>`: the first number is the offset.
		if p_match_punct(p, ",") {
			select^.offset = select^.limit
			select^.limit = parse_expression(p)
		}
	}
	if clauses && select^.offset == nil && p_match_keyword(p, "offset") {
		select^.offset = parse_expression(p)
		// SQL's `OFFSET n ROWS`.
		if !p_match_keyword(p, "rows") do p_match_keyword(p, "row")
	}
	// SQL's `FETCH FIRST|NEXT [n] ROW|ROWS ONLY` is a LIMIT, one row by default.
	if clauses && select^.limit == nil && p_is_keyword(p, "fetch") {
		p_advance(p)
		if !p_match_keyword(p, "first") do p_expect_keyword(p, "next")
		if p_is_keyword(p, "row") || p_is_keyword(p, "rows") {
			select^.limit = expr_literal(p, value_int(1))
		} else {
			select^.limit = parse_expression(p)
		}
		if !p_match_keyword(p, "rows") do p_expect_keyword(p, "row")
		p_expect_keyword(p, "only")
	}
	// `FOR UPDATE`, `FOR SHARE` and their kin lock the rows read in
	// PostgreSQL; one writer at a time holds every row here already.
	if clauses do p_skip_locking_clause(p)
	// UNION [ALL | DISTINCT], INTERSECT and EXCEPT chain more terms, applied left
	// to right. ORDER BY, LIMIT and OFFSET of any term apply to the compound as a
	// whole, so they move to this select. A VALUES of several rows comes with
	// its rows as terms already; the terms after it follow them.
	if !compounds do return
	parts := make([dynamic]Compound_Select, 0, 2, p.alloc)
	for held in select^.compound do append(&parts, held)
	// The rows of a VALUES are not terms: SQLite does not count them either.
	terms := 1
	for {
		op: Compound_Op
		all := false
		if p_match_keyword(p, "union") {
			all = p_match_keyword(p, "all")
			if !all do p_match_keyword(p, "distinct")
			op = all ? .Union_All : .Union
		} else if p_match_keyword(p, "intersect") {
			op = .Intersect
		} else if p_match_keyword(p, "except") {
			op = .Except
		} else {
			break
		}
		if terms >= MAX_COMPOUND_TERMS {
			p_fail(p, .Sql_Unsupported, "a compound SELECT has more than %d terms", MAX_COMPOUND_TERMS)
			break
		}
		select_stmt, ok := parse_select(p, true).(Select_Stmt)
		if !ok do break
		if len(select_stmt.order_by) > 0 && len(select^.order_by) == 0 {
			select^.order_by = select_stmt.order_by
			select_stmt.order_by = nil
		}
		if select_stmt.limit != nil && select^.limit == nil {
			select^.limit = select_stmt.limit
			select_stmt.limit = nil
		}
		if select_stmt.offset != nil && select^.offset == nil {
			select^.offset = select_stmt.offset
			select_stmt.offset = nil
		}
		// Flatten a chain the nested parse may have collected, so every term ends
		// up in one list.
		inner := select_stmt.compound
		select_stmt.compound = nil
		append(&parts, Compound_Select{all = all, op = op, select_stmt = select_stmt})
		terms += 1
		for extra in inner do append(&parts, extra)
	}
	select^.compound = parts[:]
}

// parse_fk_clauses reads what may follow REFERENCES t (cols): ON DELETE / ON
// UPDATE actions, MATCH (accepted; SQLite ignores it too) and the deferral.
@(private)
parse_fk_clauses :: proc(p: ^Parser) -> (on_delete, on_update: Foreign_Key_Action, deferred: bool) {
	on_delete, on_update = .No_Action, .No_Action
	for {
		if p_match_keyword(p, "on") {
			if p_match_keyword(p, "delete") {
				on_delete = parse_fk_action(p)
			} else if p_match_keyword(p, "update") {
				on_update = parse_fk_action(p)
			} else {
				p_fail(p, .Sql_Syntax, "expected DELETE or UPDATE after ON")
				return
			}
			continue
		}
		if p_match_keyword(p, "match") {
			p_ident(p)
			continue
		}
		break
	}
	// [NOT] DEFERRABLE [INITIALLY DEFERRED | INITIALLY IMMEDIATE]
	not_deferrable := false
	if p_is_keyword(p, "not") {
		p_advance(p)
		if !p_expect_keyword(p, "deferrable") do return
		not_deferrable = true
	} else if !p_match_keyword(p, "deferrable") {
		return
	}
	if p_match_keyword(p, "initially") {
		if p_match_keyword(p, "deferred") {
			deferred = !not_deferrable
		} else {
			p_expect_keyword(p, "immediate")
		}
	}
	return
}

// p_conflict_clause reads a constraint's `ON CONFLICT <resolution>`, which
// decides what a row that breaks it does when the statement names none.
@(private)
p_conflict_clause :: proc(p: ^Parser) -> Conflict_Resolution {
	if !p_match_keyword(p, "on") do return .Abort
	p_expect_keyword(p, "conflict")
	switch {
	case p_match_keyword(p, "rollback"):
		return .Rollback
	case p_match_keyword(p, "abort"):
		return .Abort
	case p_match_keyword(p, "fail"):
		return .Fail
	case p_match_keyword(p, "ignore"):
		return .Ignore
	case p_match_keyword(p, "replace"):
		return .Replace
	}
	p_fail(p, .Sql_Syntax, "expected ROLLBACK, ABORT, FAIL, IGNORE or REPLACE after ON CONFLICT")
	return .Abort
}

// parse_values_select reads `VALUES (a, b), (c, d)` as the query SQLite makes of
// it: one row per tuple, columns named column1, column2, …, and every tuple the
// same width.
@(private)
parse_values_select :: proc(p: ^Parser) -> Select_Stmt {
	p_expect_keyword(p, "values")
	first: Select_Stmt
	parts := make([dynamic]Compound_Select, 0, 2, p.alloc)
	width := -1
	for row := 0; ; row += 1 {
		if !p_expect_punct(p, "(") do break
		items := make([dynamic]Select_Item, 0, 4, p.alloc)
		for {
			item := Select_Item{expr = parse_expression(p)}
			if row == 0 do item.alias = fmt.aprintf("column%d", len(items) + 1, allocator = p.alloc)
			append(&items, item)
			if !p_match_punct(p, ",") do break
		}
		p_expect_punct(p, ")")
		if width < 0 do width = len(items)
		if len(items) != width {
			p_fail(p, .Sql_Syntax, "all VALUES must have the same number of terms")
			break
		}
		if row == 0 {
			first.projections = items[:]
		} else {
			append(&parts, Compound_Select{all = true, op = .Union_All, select_stmt = Select_Stmt{projections = items[:]}})
		}
		if !p_match_punct(p, ",") do break
	}
	first.compound = parts[:]
	return first
}

// values_as_derived is `SELECT * FROM (VALUES …)`: the rows of a VALUES kept
// together as one select.
@(private)
values_as_derived :: proc(p: ^Parser, values: Select_Stmt) -> Select_Stmt {
	sub := new(Select_Stmt, p.alloc)
	sub^ = values
	p.derived_count += 1
	star := make([]Select_Item, 1, p.alloc)
	star[0] = Select_Item{star = true}
	return Select_Stmt {
		projections = star,
		from = Table_Ref{name = fmt.aprintf("(subquery-%d)", p.derived_count, allocator = p.alloc), subquery = sub},
	}
}

// parse_nulls_order reads an optional NULLS FIRST / NULLS LAST.
@(private)
parse_nulls_order :: proc(p: ^Parser) -> Nulls_Order {
	if !p_match_keyword(p, "nulls") do return .Default
	if p_match_keyword(p, "first") do return .First
	if p_match_keyword(p, "last") do return .Last
	p_fail(p, .Sql_Syntax, "expected FIRST or LAST after NULLS")
	return .Default
}

@(private)
p_is_table_clause_keyword :: proc(p: ^Parser) -> bool {
	if p.current.kind != .Ident do return false
	for keyword in ([]string{"where", "group", "having", "order", "limit", "offset", "join", "inner", "left", "cross", "outer", "natural", "right", "full", "on", "union", "intersect", "except", "using", "set", "values", "returning", "window", "for"}) {
		if strings.equal_fold(p.current.text, keyword) do return true
	}
	// FETCH FIRST|NEXT ends the FROM; `fetch` alone may still be an alias.
	if strings.equal_fold(p.current.text, "fetch") {
		lexer, saved := p_mark(p)
		p_advance(p)
		clause := p_is_keyword(p, "first") || p_is_keyword(p, "next")
		p_reset(p, lexer, saved)
		return clause
	}
	return false
}

@(private)
p_sequence_number :: proc(p: ^Parser) -> (i64, bool) {
	negative := p_match_punct(p, "-")
	if p.current.kind != .Number {
		p_fail(p, .Sql_Syntax, "expected a number, found %q", p.current.text)
		return 0, false
	}
	value, ok := value_parse_number(p.current.text)
	p_advance(p)
	number, number_ok := value_to_i64(value)
	if !ok || !number_ok {
		p_fail(p, .Sql_Syntax, "invalid sequence number")
		return 0, false
	}
	return negative ? -number : number, true
}

// parse_using_columns reads `(a, b, ...)` after `USING`.
@(private)
parse_using_columns :: proc(p: ^Parser) -> []string {
	columns := make([dynamic]string, 0, 2, p.alloc)
	if !p_expect_punct(p, "(") do return columns[:]
	if !p_is_punct(p, ")") {
		for {
			append(&columns, p_ident(p))
			if !p_match_punct(p, ",") do break
		}
	}
	p_expect_punct(p, ")")
	if len(columns) == 0 {
		p_fail(p, .Sql_Syntax, "USING needs at least one column")
	}
	return columns[:]
}

// parse_using_condition turns `JOIN b USING (x, y)` into the condition the rest of
// the engine already understands, `left.x = b.x AND left.y = b.y`. The left side is
// the relation written before the join: SQL resolves a USING column in the earlier
// joined tables, and the one immediately before is the only one that can hold it
// without being ambiguous.
@(private)
parse_using_condition :: proc(
	p: ^Parser,
	from: Table_Ref,
	previous: []Join_Clause,
	right: Table_Ref,
	columns: []string,
) -> ^Expr {
	left := from
	if len(previous) > 0 do left = previous[len(previous) - 1].table
	left_name := left.name
	if len(left.alias) > 0 do left_name = left.alias
	right_name := right.name
	if len(right.alias) > 0 do right_name = right.alias
	condition: ^Expr
	for column in columns {
		equality := new(Expr, p.alloc)
		equality^ = Binary_Expr {
			op    = .Eq,
			left  = column_expr(p, left_name, column),
			right = column_expr(p, right_name, column),
			id    = p_node_id(p),
		}
		if condition == nil {
			condition = equality
			continue
		}
		both := new(Expr, p.alloc)
		both^ = Binary_Expr{op = .And, left = condition, right = equality, id = p_node_id(p)}
		condition = both
	}
	return condition
}

@(private)
column_expr :: proc(p: ^Parser, table: string, column: string) -> ^Expr {
	expr := new(Expr, p.alloc)
	expr^ = Column_Expr{table = strings.clone(table, p.alloc), name = strings.clone(column, p.alloc), id = p_node_id(p)}
	return expr
}

// p_node_id is the next node number of the query being parsed (Node_Id): 0
// past the query's block.
@(private)
p_node_id :: proc(p: ^Parser) -> Node_Id {
	if p.node_count + 1 >= NODE_BLOCK do return 0
	p.node_count += 1
	return p.node_base + p.node_count
}

// node_call and node_column make the numbered nodes of the parse functions that
// recurse (parse_primary and the ones it reaches). In their own frame: a node
// built in place is a temporary the size of an Expr in the frame of the
// function that builds it, and a function that recurses through parentheses
// carried a dozen of them per level, which is stack an unoptimized build ran
// out of right at MAX_EXPRESSION_DEPTH.
@(private)
node_call :: #force_no_inline proc(p: ^Parser, name: string, args: []^Expr) -> ^Expr {
	e := new(Expr, p.alloc)
	e^ = Call_Expr{name = name, args = args, id = p_node_id(p)}
	return e
}

@(private)
node_column :: #force_no_inline proc(p: ^Parser, table: string, name: string) -> ^Expr {
	e := new(Expr, p.alloc)
	e^ = Column_Expr{table = table, name = name, id = p_node_id(p)}
	return e
}

parse_table_ref :: proc(p: ^Parser) -> Table_Ref {
	ref: Table_Ref
	// `LATERAL` may precede a derived table, in the FROM list or after a join: the
	// subquery then reads the rows before it, one evaluation per row.
	if p_match_keyword(p, "lateral") do ref.lateral = true
	// A derived table: `(SELECT …) [AS] name` or `(VALUES …) [AS] name`. SQLite
	// names an unaliased one itself, and so does this.
	if p_match_punct(p, "(") {
		// `((SELECT ...))`: the extra parentheses change nothing.
		extra := 0
		for p_match_punct(p, "(") do extra += 1
		sub := parse_scalar_subquery(p)
		if sub == nil do sub = new(Select_Stmt, p.alloc)
		for _ in 0 ..< extra do p_expect_punct(p, ")")
		p_expect_punct(p, ")")
		ref.subquery = sub
		p.derived_count += 1
		ref.name = fmt.aprintf("(subquery-%d)", p.derived_count, allocator = p.alloc)
		named := false
		if p_match_keyword(p, "as") {
			ref.name = p_ident(p)
			named = true
		} else if (p.current.kind == .Ident || p.current.kind == .Quoted_Ident) && !p_is_table_clause_keyword(p) {
			ref.name = p_ident(p)
			named = true
		}
		// `(VALUES ...) v(x, y)` names the derived table's columns too.
		if named && p_match_punct(p, "(") {
			names := make([dynamic]string, 0, 2, p.alloc)
			for {
				append(&names, p_ident(p))
				if !p_match_punct(p, ",") do break
			}
			p_expect_punct(p, ")")
			ref.columns = names[:]
		}
		return ref
	}
	ref.name = p_ident(p)
	if p_match_keyword(p, "not") {
		if p_expect_keyword(p, "indexed") == false do return ref
		ref.no_index = true
		return ref
	}
	if p_match_keyword(p, "indexed") {
		if p_expect_keyword(p, "by") == false do return ref
		ref.indexed_by = p_ident(p)
		return ref
	}
	if p_match_punct(p, ".") {
		// schema.table: keep the qualifier, `name` is the table.
		ref.schema = ref.name
		ref.name = p_ident(p)
		// PostgreSQL's schemas: `public` is this database, and the catalog views a
		// client reads (`information_schema.tables`, `pg_catalog.pg_tables`) are
		// system tables built from the live schema. The written name stays the
		// alias so `tables.table_name` still resolves.
		if mapped, is_catalog := pg_catalog_table(ref.schema, ref.name); is_catalog {
			ref.alias = ref.name
			ref.name = mapped
			ref.schema = ""
		}
	}
	if p_match_punct(p, "(") {
		args := make([dynamic]^Expr, 0, 2, p.alloc)
		if !p_is_punct(p, ")") {
			for {
				append(&args, parse_expression(p))
				if !p_match_punct(p, ",") do break
			}
		}
		p_expect_punct(p, ")")
		ref.args = args[:]
		// PostgreSQL's `FROM unnest(array) [WITH ORDINALITY] [AS] a(x, n)`: a
		// derived table of the elements, and their positions with ORDINALITY.
		if len(ref.schema) == 0 && strings.equal_fold(ref.name, "unnest") && len(args) == 1 {
			return parse_unnest_ref(p, args[0])
		}
	}
	if p_match_keyword(p, "as") {
		// `AS OF <seq>` is the historical read; `AS <alias>` is a name.
		if p_match_keyword(p, "of") {
			ref.as_of = parse_expression(p)
			return ref
		}
		ref.alias = p_ident(p)
	} else if (p.current.kind == .Ident || p.current.kind == .Quoted_Ident) && !p_is_table_clause_keyword(p) {
		ref.alias = p_ident(p)
	}
	return ref
}

// parse_unnest_ref builds `FROM unnest(array)` as the derived table
// `(SELECT unnest(array) AS unnest [, generate_subscripts(array, 1) AS
// ordinality])`: the select list already expands both, in step.
@(private)
parse_unnest_ref :: proc(p: ^Parser, array: ^Expr) -> Table_Ref {
	ordinality := false
	if p_is_keyword(p, "with") {
		lexer, saved := p_mark(p)
		p_advance(p)
		if p_match_keyword(p, "ordinality") {
			ordinality = true
		} else {
			p_reset(p, lexer, saved)
		}
	}
	items := make([dynamic]Select_Item, 0, 2, p.alloc)
	unnest_args := make([]^Expr, 1, p.alloc)
	unnest_args[0] = array
	append(&items, Select_Item{expr = node_call(p, "unnest", unnest_args), alias = "unnest"})
	if ordinality {
		subscript_args := make([]^Expr, 2, p.alloc)
		subscript_args[0] = array
		subscript_args[1] = expr_literal(p, value_int(1))
		append(&items, Select_Item{expr = node_call(p, "generate_subscripts", subscript_args), alias = "ordinality"})
	}
	sub := new(Select_Stmt, p.alloc)
	sub.projections = items[:]
	ref: Table_Ref
	ref.subquery = sub
	ref.name = "unnest"
	if p_match_keyword(p, "as") {
		ref.name = p_ident(p)
	} else if (p.current.kind == .Ident || p.current.kind == .Quoted_Ident) && !p_is_table_clause_keyword(p) {
		ref.name = p_ident(p)
	}
	if p_match_punct(p, "(") {
		names := make([dynamic]string, 0, 2, p.alloc)
		for {
			append(&names, p_ident(p))
			if !p_match_punct(p, ",") do break
		}
		p_expect_punct(p, ")")
		ref.columns = names[:]
	} else if ref.name != "unnest" {
		// An alias alone names the element column too, as in PostgreSQL.
		names := make([]string, 1, p.alloc)
		names[0] = ref.name
		ref.columns = names
	}
	return ref
}

// parse_frame_bound reads one end of a ROWS frame:
// UNBOUNDED PRECEDING|FOLLOWING, CURRENT ROW, or <n> PRECEDING|FOLLOWING.
@(private)
parse_frame_bound :: proc(p: ^Parser) -> Frame_Bound {
	if p_match_keyword(p, "unbounded") {
		if p_match_keyword(p, "preceding") do return Frame_Bound{kind = .Unbounded_Preceding}
		if p_match_keyword(p, "following") do return Frame_Bound{kind = .Unbounded_Following}
		p_fail(p, .Sql_Syntax, "a frame bound needs PRECEDING or FOLLOWING after UNBOUNDED")
		return {}
	}
	if p_match_keyword(p, "current") {
		if !p_expect_keyword(p, "row") do return {}
		return Frame_Bound{kind = .Current_Row}
	}
	offset := parse_expression(p)
	if p_match_keyword(p, "preceding") {
		return Frame_Bound{kind = .Preceding, offset = offset}
	}
	if p_match_keyword(p, "following") {
		return Frame_Bound{kind = .Following, offset = offset}
	}
	p_fail(p, .Sql_Syntax, "a frame bound needs PRECEDING or FOLLOWING")
	return {}
}

// parse_with_ctes reads the common table expressions after WITH, up to the
// statement they belong to.
@(private)
parse_with_ctes :: proc(p: ^Parser) -> (ctes: []Cte, recursive: bool) {
	if p_match_keyword(p, "recursive") do recursive = true
	list := make([dynamic]Cte, 0, 2, p.alloc)
	for {
		cte: Cte
		cte.name = p_ident(p)
		if p_match_punct(p, "(") {
			names := make([dynamic]string, 0, 2, p.alloc)
			for {
				append(&names, p_ident(p))
				if !p_match_punct(p, ",") do break
			}
			p_expect_punct(p, ")")
			cte.columns = names[:]
		}
		p_expect_keyword(p, "as")
		// SQLite's materialization hints change nothing here.
		if p_match_keyword(p, "not") {
			p_expect_keyword(p, "materialized")
		} else {
			_ = p_match_keyword(p, "materialized")
		}
		p_expect_punct(p, "(")
		// A CTE's body may be a VALUES list, its columns named by the CTE.
		if select_stmt, ok := parse_select(p).(Select_Stmt); ok {
			cte.select_stmt = select_stmt
		}
		p_expect_punct(p, ")")
		append(&list, cte)
		if !p_match_punct(p, ",") || p.err.kind != .None do break
	}
	return list[:], recursive
}

// parse_write_with reads the INSERT, UPDATE or DELETE a WITH prefixes and
// gives it the CTEs. An INSERT whose SELECT has a WITH of its own sees both,
// the outer ones first.
@(private)
parse_write_with :: proc(p: ^Parser, ctes: []Cte, recursive: bool) -> Statement {
	statement: Statement
	if p_is_keyword(p, "update") {
		statement = parse_update(p)
	} else if p_is_keyword(p, "delete") {
		statement = parse_delete(p)
	} else {
		statement = parse_insert(p)
	}
	#partial switch &s in statement {
	case Insert_Stmt:
		inner := s.ctes
		joined := make([]Cte, len(ctes) + len(inner), p.alloc)
		copy(joined, ctes)
		copy(joined[len(ctes):], inner)
		s.ctes = joined
		s.ctes_recursive = s.ctes_recursive || recursive
	case Update_Stmt:
		s.ctes = ctes
		s.ctes_recursive = recursive
	case Delete_Stmt:
		s.ctes = ctes
		s.ctes_recursive = recursive
	}
	return statement
}

@(private)
parse_insert :: proc(p: ^Parser) -> Statement {
	insert: Insert_Stmt
	// `REPLACE INTO` is SQLite's short form of `INSERT OR REPLACE INTO`.
	if p_match_keyword(p, "replace") {
		insert.conflict_replace = true
		insert.conflict_explicit = true
	} else {
		p_expect_keyword(p, "insert")
	}
	// INSERT OR <action> INTO: what a constraint violation does to the statement.
	if !insert.conflict_replace && p_match_keyword(p, "or") {
		insert.conflict_explicit = true
		switch {
		case p_match_keyword(p, "replace"):
			insert.conflict_replace = true
		case p_match_keyword(p, "abort"):
			// The default resolution: the statement is undone, the transaction survives.
		case p_match_keyword(p, "ignore"):
			insert.conflict_ignore = true
		case p_match_keyword(p, "fail"):
			insert.conflict_fail = true
		case p_match_keyword(p, "rollback"):
			insert.conflict_rollback = true
		case:
			p_fail(p, .Sql_Syntax, "expected replace, abort, rollback, fail or ignore after OR")
			return insert
		}
	}
	p_expect_keyword(p, "into")
	insert.table = p_write_target(p)
	if p.err.kind != .None do return insert
	columns := make([dynamic]string, 0, 4, p.alloc)
	if p_match_punct(p, "(") {
		for {
			append(&columns, p_ident(p))
			if !p_match_punct(p, ",") do break
		}
		p_expect_punct(p, ")")
	}
	insert.columns = columns[:]
	// INSERT INTO t WITH c AS (...) SELECT ...: the query has CTEs, which the
	// statement materializes before it writes.
	if p_match_keyword(p, "with") {
		insert.ctes, insert.ctes_recursive = parse_with_ctes(p)
		if !p_is_keyword(p, "select") && !p_is_keyword(p, "values") {
			p_fail(p, .Sql_Syntax, "expected SELECT after WITH, found %s", p.current.text)
			return insert
		}
	}
	// DEFAULT VALUES: one row of defaults.
	if len(columns) == 0 && p_match_keyword(p, "default") {
		p_expect_keyword(p, "values")
		insert.default_values = true
		rows := make([][]^Expr, 1, p.alloc)
		insert.rows = rows
		p_upsert_clause(p, &insert)
		insert.returning = parse_returning(p)
		return insert
	}
	// INSERT INTO t (cols) SELECT ...: the rows come from a query.
	if p_is_keyword(p, "select") {
		if select_stmt, ok := parse_select(p).(Select_Stmt); ok {
			insert.select_stmt = select_stmt
			insert.has_select = true
		}
		p_upsert_clause(p, &insert)
		insert.returning = parse_returning(p)
		return insert
	}
	if !p_expect_keyword(p, "values") do return insert
	rows := make([dynamic][]^Expr, 0, 4, p.alloc)
	for {
		if !p_expect_punct(p, "(") do break
		values := make([dynamic]^Expr, 0, len(columns), p.alloc)
		if !p_is_punct(p, ")") {
			for {
				append(&values, parse_expression(p))
				if !p_match_punct(p, ",") do break
			}
		}
		p_expect_punct(p, ")")
		append(&rows, values[:])
		if !p_match_punct(p, ",") do break
	}
	insert.rows = rows[:]
	p_upsert_clause(p, &insert)
	insert.returning = parse_returning(p)
	return insert
}

// p_upsert_clause reads ON CONFLICT [(columns) [WHERE ...]] DO NOTHING | DO
// UPDATE SET ... [WHERE ...], as many times as it is written: SQLite takes
// several, each but the last with a target. The target's WHERE names a
// partial index, which any key matching the columns answers here.
@(private)
p_upsert_clause :: proc(p: ^Parser, insert: ^Insert_Stmt) {
	more := make([dynamic]Upsert_Clause, 0, 0, p.alloc)
	for index := 0; p_is_keyword(p, "on"); index += 1 {
		clause, targeted := p_one_upsert_clause(p)
		if index == 0 {
			insert.conflict_target = clause.target
			insert.conflict_do_nothing = clause.do_nothing
			insert.conflict_assignments = clause.assignments
			insert.conflict_where = clause.condition
		} else {
			append(&more, clause)
		}
		// Only the last clause may omit its target: an ON after it is the
		// syntax error SQLite gives.
		if !targeted do break
	}
	insert.conflict_more = more[:]
}

// p_one_upsert_clause reads one ON CONFLICT clause; targeted says it named its
// columns.
@(private)
p_one_upsert_clause :: proc(p: ^Parser) -> (clause: Upsert_Clause, targeted: bool) {
	{
		p_expect_keyword(p, "on")
		p_expect_keyword(p, "conflict")
		if p_match_punct(p, "(") {
			targeted = true
			// The target names the key by its columns. One written another way (a
			// COLLATE, an expression) is read as any key, as before.
			target := make([dynamic]string, 0, 2, p.alloc)
			plain := true
			for !p_is_punct(p, ")") && p.current.kind != .EOF {
				if p.current.kind == .Ident || p.current.kind == .Quoted_Ident {
					append(&target, strings.clone(p.current.text, p.alloc))
				} else if !p_is_punct(p, ",") {
					plain = false
				}
				p_advance(p)
			}
			p_expect_punct(p, ")")
			if plain do clause.target = target[:]
			if p_match_keyword(p, "where") do parse_expression(p)
		}
		if !p_expect_keyword(p, "do") do return
		if p_match_keyword(p, "nothing") {
			clause.do_nothing = true
		} else if p_match_keyword(p, "update") {
			if !p_expect_keyword(p, "set") do return
			assignments := make([dynamic]Assignment, 0, 2, p.alloc)
			for {
				assignment: Assignment
				assignment.column = p_ident(p)
				p_expect_punct(p, "=")
				assignment.value = parse_expression(p)
				append(&assignments, assignment)
				if !p_match_punct(p, ",") do break
			}
			clause.assignments = assignments[:]
			if p_match_keyword(p, "where") do clause.condition = parse_expression(p)
		}
	}
	return
}

// parse_returning reads the optional RETURNING clause of a mutation.
@(private)
parse_returning :: proc(p: ^Parser) -> ^Returning {
	if !p_match_keyword(p, "returning") do return nil
	returning := new(Returning, p.alloc)
	items := make([dynamic]Select_Item, 0, 2, p.alloc)
	for {
		item: Select_Item
		if p_is_punct(p, "*") {
			p_advance(p)
			item.star = true
		} else {
			start := p.prev_end
			item.expr = parse_expression(p)
			item.text = p_text_since(p, start)
			if p_match_keyword(p, "as") {
				item.alias = p_ident(p)
			} else if (p.current.kind == .Ident || p.current.kind == .Quoted_Ident) && !p_is_clause_keyword(p) {
				item.alias = p_ident(p)
			}
		}
		append(&items, item)
		if !p_match_punct(p, ",") do break
	}
	returning.items = items[:]
	return returning
}

@(private)
parse_update :: proc(p: ^Parser) -> Statement {
	update: Update_Stmt
	p_expect_keyword(p, "update")
	// UPDATE OR <action>: what a row that breaks a constraint does.
	if p_match_keyword(p, "or") {
		update.conflict_explicit = true
		switch {
		case p_match_keyword(p, "abort"):
		case p_match_keyword(p, "fail"):
			update.conflict = .Fail
		case p_match_keyword(p, "ignore"):
			update.conflict = .Ignore
		case p_match_keyword(p, "replace"):
			update.conflict = .Replace
		case p_match_keyword(p, "rollback"):
			update.conflict = .Rollback
		case:
			p_fail(p, .Sql_Syntax, "expected replace, abort, rollback, fail or ignore after OR")
			return update
		}
	}
	update.table = p_write_target(p)
	if p.err.kind != .None do return update
	// SQLite's qualified-table-name takes an alias only after AS.
	if p_match_keyword(p, "as") do update.alias = p_ident(p)
	p_expect_keyword(p, "set")
	assignments := make([dynamic]Assignment, 0, 4, p.alloc)
	for {
		assignment: Assignment
		assignment.column = p_ident(p)
		p_expect_punct(p, "=")
		assignment.value = parse_expression(p)
		append(&assignments, assignment)
		if !p_match_punct(p, ",") do break
		if len(assignments) >= SQL_MAX_COLUMN {
			p_fail(p, .Sql_Syntax, "too many columns in set list")
			break
		}
	}
	update.assignments = assignments[:]
	if p_match_keyword(p, "from") {
		update.from = parse_table_ref(p)
	}
	if p_match_keyword(p, "where") {
		update.where_clause = parse_expression(p)
	}
	update.returning = parse_returning(p)
	return update
}

// parse_merge reads `MERGE INTO target [AS t] USING source [AS s] ON condition
// WHEN [MATCHED | NOT MATCHED] [AND condition] THEN ...`. The clauses a MERGE
// accepts here are UPDATE, DELETE for a matched row and INSERT for a source row
// that matched nothing.
@(private)
parse_merge :: proc(p: ^Parser) -> Statement {
	p_expect_keyword(p, "merge")
	stmt: Merge_Stmt
	p_match_keyword(p, "into")
	stmt.target = p_ident(p)
	if p_match_keyword(p, "as") do stmt.target_alias = p_ident(p)
	if p_expect_keyword(p, "using") == false do return stmt
	stmt.source = p_ident(p)
	if p_match_keyword(p, "as") do stmt.source_alias = p_ident(p)
	if p_expect_keyword(p, "on") == false do return stmt
	stmt.on = parse_expression(p)
	clauses := make([dynamic]Merge_When, 0, 2, p.alloc)
	for p_match_keyword(p, "when") {
		clause: Merge_When
		if p_match_keyword(p, "matched") {
			if p_match_keyword(p, "and") do clause.condition = parse_expression(p)
			p_expect_keyword(p, "then")
			if p_match_keyword(p, "update") {
				clause.kind = .Matched_Update
				p_expect_keyword(p, "set")
				assignments := make([dynamic]Assignment, 0, 4, p.alloc)
				for {
					assignment: Assignment
					assignment.column = p_ident(p)
					p_expect_punct(p, "=")
					assignment.value = parse_expression(p)
					append(&assignments, assignment)
					if !p_match_punct(p, ",") do break
				}
				clause.assignments = assignments[:]
			} else if p_match_keyword(p, "delete") {
				clause.kind = .Matched_Delete
			} else {
				p_fail(p, .Sql_Syntax, "a matched MERGE row is updated or deleted")
				return stmt
			}
		} else if p_match_keyword(p, "not") {
			if p_expect_keyword(p, "matched") == false do return stmt
			if p_match_keyword(p, "by") {
				p_fail(
					p,
					.Sql_Unsupported,
					"MERGE ... WHEN NOT MATCHED BY SOURCE is not supported",
				)
				return stmt
			}
			clause.kind = .Not_Matched_Insert
			if p_match_keyword(p, "and") do clause.condition = parse_expression(p)
			p_expect_keyword(p, "then")
			p_expect_keyword(p, "insert")
			if p_match_punct(p, "(") {
				columns := make([dynamic]string, 0, 4, p.alloc)
				for {
					append(&columns, p_ident(p))
					if !p_match_punct(p, ",") do break
				}
				p_expect_punct(p, ")")
				clause.columns = columns[:]
			}
			p_expect_keyword(p, "values")
			p_expect_punct(p, "(")
			values := make([dynamic]^Expr, 0, 4, p.alloc)
			for {
				append(&values, parse_expression(p))
				if !p_match_punct(p, ",") do break
			}
			p_expect_punct(p, ")")
			clause.values = values[:]
		} else {
			p_fail(p, .Sql_Syntax, "MERGE needs WHEN MATCHED or WHEN NOT MATCHED")
			return stmt
		}
		append(&clauses, clause)
	}
	if len(clauses) == 0 {
		p_fail(p, .Sql_Syntax, "MERGE needs at least one WHEN clause")
	}
	stmt.clauses = clauses[:]
	return stmt
}

// p_object_name reads the name of a table or an index a statement writes or
// makes. `main.t` and `temp.t` are the database itself (p_ident reads `main.`);
// any other qualifier names an attached database, and the name comes back as
// `schema` ATTACHED_SEPARATOR `t` for the executor to route (attach_split).
@(private)
p_object_name :: proc(p: ^Parser) -> string {
	name := p_ident(p)
	if p.err.kind != .None || !p_is_punct(p, ".") do return name
	p_advance(p)
	table := p_ident(p)
	if strings.equal_fold(name, "temp") do return table
	return strings.concatenate({name, ATTACHED_SEPARATOR, table}, p.alloc)
}

// p_write_target reads the table an INSERT, UPDATE or DELETE writes.
@(private)
p_write_target :: proc(p: ^Parser) -> string {
	return p_object_name(p)
}

@(private)
parse_delete :: proc(p: ^Parser) -> Statement {
	delete_stmt: Delete_Stmt
	p_expect_keyword(p, "delete")
	p_expect_keyword(p, "from")
	delete_stmt.table = p_write_target(p)
	if p.err.kind != .None do return delete_stmt
	if p_match_keyword(p, "as") do delete_stmt.alias = p_ident(p)
	if p_match_keyword(p, "using") {
		delete_stmt.using_ref = parse_table_ref(p)
	}
	if p_match_keyword(p, "where") {
		delete_stmt.where_clause = parse_expression(p)
	}
	delete_stmt.returning = parse_returning(p)
	return delete_stmt
}

@(private)
parse_create :: proc(p: ^Parser) -> Statement {
	p_expect_keyword(p, "create")
	temporary := false
	if p_match_keyword(p, "temporary") {
		temporary = true
	} else if p_match_keyword(p, "temp") {
		temporary = true
	}
	event := false
	if p_match_keyword(p, "event") {
		event = true
	}
	or_replace := false
	if p_match_keyword(p, "or") {
		p_expect_keyword(p, "replace")
		or_replace = true
	}
	unique := p_match_keyword(p, "unique")
	if p_is_keyword(p, "schema") || p_is_keyword(p, "domain") || p_is_keyword(p, "function") || p_is_keyword(p, "procedure") {
		if temporary || event || unique || (or_replace && !p_is_keyword(p, "function") && !p_is_keyword(p, "procedure")) {
			p_fail(p, .Sql_Syntax, "CREATE %s takes no such modifier", p.current.text)
			return nil
		}
		return parse_pg_object(p, or_replace)
	}
	if p_match_keyword(p, "trigger") {
		if or_replace || temporary || event || unique {
			p_fail(p, .Sql_Syntax, "CREATE TRIGGER takes no modifiers")
			return nil
		}
		return parse_create_trigger(p)
	}
	if p_match_keyword(p, "type") {
		if or_replace || temporary || event || unique {
			p_fail(p, .Sql_Syntax, "CREATE TYPE takes no modifiers")
			return nil
		}
		return parse_create_type(p)
	}
	if p_match_keyword(p, "virtual") {
		if or_replace || temporary || event || unique {
			p_fail(p, .Sql_Syntax, "CREATE VIRTUAL TABLE takes no modifiers")
			return nil
		}
		return parse_create_virtual_table(p)
	}
	if p_match_keyword(p, "table") {
		if or_replace {
			p_fail(p, .Sql_Unsupported, "CREATE OR REPLACE TABLE is not supported")
			return nil
		}
		if unique {
			p_fail(p, .Sql_Syntax, "CREATE UNIQUE TABLE is not a statement")
			return nil
		}
		return parse_create_table(p, temporary, event)
	}
	if p_match_keyword(p, "index") {
		if temporary {
			p_fail(p, .Sql_Unsupported, "CREATE TEMPORARY INDEX is not supported")
			return nil
		}
		return parse_create_index(p, unique)
	}
	if p_match_keyword(p, "view") {
		if unique {
			p_fail(p, .Sql_Syntax, "CREATE UNIQUE VIEW is not a statement")
			return nil
		}
		return parse_create_view(p, or_replace)
	}
	if p_match_keyword(p, "policy") {
		if unique {
			p_fail(p, .Sql_Syntax, "CREATE UNIQUE POLICY is not a statement")
			return nil
		}
		return parse_pg_policy(p, "create")
	}
	if p_is_keyword(p, "role") || p_is_keyword(p, "user") {
		p_advance(p)
		return parse_pg_role(p, "create")
	}
	if p_match_keyword(p, "sequence") {
		if or_replace || event || unique {
			p_fail(p, .Sql_Syntax, "CREATE SEQUENCE takes no modifiers")
			return nil
		}
		return parse_sequence(p, .Create_Sequence)
	}
	p_fail(p, .Sql_Syntax, "expected TABLE, INDEX, TRIGGER, VIEW or POLICY after CREATE")
	return nil
}

// parse_grant reads both GRANT shapes:
//
//	GRANT role TO identity
//	GRANT action ON table TO role
parse_grant :: proc(p: ^Parser, revoke: bool) -> Statement {
	p_advance(p)
	// The engine's own shape, `GRANT role TO 'identity'`, names an identity
	// in quotes; every other GRANT and REVOKE is PostgreSQL's (pg_access.odin).
	{
		lexer, saved := p_mark(p)
		_ = p_ident_or_keyword(p)
		identity_form := (p_match_keyword(p, "to") || p_match_keyword(p, "from")) && p.current.kind == .String
		p_reset(p, lexer, saved)
		if !identity_form do return parse_pg_grant(p, revoke)
	}
	stmt: Grant_Stmt
	stmt.revoke = revoke
	first := p_ident(p)
	// A quoted literal is always an identity; a bare word may start either shape.
	if p_current_is_string(p) {
		stmt.identity = first
		p_match_keyword(p, "to")
		stmt.role = ""
		p_fail(p, .Sql_Syntax, "GRANT expects a role name")
		return stmt
	}
	if p_match_keyword(p, "on") {
		stmt.action = first
		stmt.table = p_ident(p)
		if revoke {
			p_expect_keyword(p, "from")
		} else {
			p_expect_keyword(p, "to")
		}
		stmt.role = p_ident(p)
		return stmt
	}
	stmt.role = first
	if revoke {
		p_expect_keyword(p, "from")
	} else {
		p_expect_keyword(p, "to")
	}
	if p.current.kind != .String {
		p_fail(p, .Sql_Syntax, "GRANT needs an identity as a quoted string")
		return stmt
	}
	stmt.identity = p.current.text
	p_advance(p)
	return stmt
}

@(private)
p_current_is_string :: proc(p: ^Parser) -> bool {
	return p.current.kind == .String
}

// parse_create_trigger reads the trigger header and keeps the body as text: the
// statements are parsed again when the trigger fires, with NEW and OLD in scope.
parse_create_trigger :: proc(p: ^Parser) -> Statement {
	stmt: Create_Trigger_Stmt
	if p_match_keyword(p, "if") {
		p_expect_keyword(p, "not")
		p_expect_keyword(p, "exists")
		stmt.if_not_exists = true
	}
	stmt.name = p_ident(p)
	p.object_start = p.ident_start
	if p_match_keyword(p, "before") {
		stmt.before = true
	} else if p_match_keyword(p, "instead") {
		p_expect_keyword(p, "of")
		stmt.instead = true
	} else {
		_ = p_match_keyword(p, "after")
	}
	if p_match_keyword(p, "insert") {
		stmt.event = "insert"
	} else if p_match_keyword(p, "update") {
		stmt.event = "update"
	} else if p_match_keyword(p, "delete") {
		stmt.event = "delete"
	} else {
		p_fail(p, .Sql_Syntax, "a trigger needs INSERT, UPDATE or DELETE")
		return stmt
	}
	if p_match_keyword(p, "of") {
		if stmt.event != "update" {
			p_fail(p, .Sql_Syntax, "OF names the columns of an UPDATE trigger")
			return stmt
		}
		columns := make([dynamic]string, 0, 2, p.alloc)
		for {
			append(&columns, p_ident(p))
			if !p_match_punct(p, ",") do break
		}
		stmt.columns = columns[:]
	}
	p_expect_keyword(p, "on")
	stmt.table = p_ident(p)
	if p_match_keyword(p, "for") {
		p_expect_keyword(p, "each")
		p_expect_keyword(p, "row")
	}
	// PostgreSQL's `EXECUTE FUNCTION f()` (or PROCEDURE): the body is f's.
	if p_match_keyword(p, "execute") {
		if !p_match_keyword(p, "function") do p_expect_keyword(p, "procedure")
		stmt.body = strings.concatenate({PG_TRIGGER_FUNCTION, p_object_name(p)}, p.alloc)
		p_expect_punct(p, "(")
		p_expect_punct(p, ")")
		return stmt
	}
	if p_match_keyword(p, "when") {
		// The condition is kept as text, like the body, and parsed when it fires:
		// that is the only place NEW and OLD exist. It is parsed here too, so a
		// syntax error is reported at CREATE TRIGGER.
		when_start := p.lexer.pos - len(p.current.text)
		_ = parse_expression(p)
		if p.err.kind != .None do return stmt
		when_end := p.lexer.pos - len(p.current.text)
		if when_end <= when_start {
			p_fail(p, .Sql_Syntax, "WHEN needs a condition")
			return stmt
		}
		stmt.when_text = strings.clone(
			strings.trim_space(p.query.source[when_start:when_end]),
			p.alloc,
		)
		check, _, check_err := sql_parse_expression(stmt.when_text)
		if !error_ok(check_err) {
			p_fail(p, check_err.kind, "trigger WHEN: %s", check_err.message)
			error_free(&check_err)
			query_destroy(&check)
			return stmt
		}
		query_destroy(&check)
	}
	p_expect_keyword(p, "begin")
	body_start := p.lexer.pos - len(p.current.text)
	for !p_is_keyword(p, "end") && p.current.kind != .EOF && p.err.kind == .None {
		_ = parse_statement(p)
		_ = p_match_punct(p, ";")
	}
	if !p_is_keyword(p, "end") {
		p_fail(p, .Sql_Syntax, "CREATE TRIGGER needs END")
		return stmt
	}
	body_end := p.lexer.pos - len(p.current.text)
	p_advance(p)
	if body_end > body_start {
		stmt.body = strings.clone(strings.trim_space(p.query.source[body_start:body_end]), p.alloc)
	}
	return stmt
}

// p_mark and p_reset remember one token, so a word that is a keyword in one
// place and a column name in another can be tried and put back.
@(private)
p_mark :: proc(p: ^Parser) -> (Lexer, Token) {
	return p.lexer, p.current
}

@(private)
p_reset :: proc(p: ^Parser, lexer: Lexer, token: Token) {
	p.lexer = lexer
	p.current = token
}

// parse_type_ref reads a column type. `builtin` is false when the name is
// unknown, in which case the caller defers to the type catalog.
// p_column_constraint_ahead reports a column constraint where a type could
// be: the column was declared without one.
@(private)
p_column_constraint_ahead :: proc(p: ^Parser) -> bool {
	if p.current.kind != .Ident do return false
	for word in ([]string{"primary", "not", "null", "unique", "check", "default", "collate", "references", "generated", "as", "constraint", "autoincrement"}) {
		if strings.equal_fold(p.current.text, word) do return true
	}
	return false
}

@(private)
parse_type_ref :: proc(p: ^Parser) -> (t: Column_Type, builtin: bool, name: string) {
	t, builtin, name = parse_type_base(p)
	if !builtin do return
	// `TEXT[]` is ARRAY(TEXT). One level: the type record holds one element kind,
	// so an array of arrays is refused rather than stored as something else.
	for p_match_punct(p, "[") {
		p_expect_punct(p, "]")
		if t.kind == .Array {
			p_fail(p, .Sql_Unsupported, "an array of arrays is not supported")
			return
		}
		t = Column_Type{kind = .Array, inner_kind = t.kind, inner_width = t.width}
	}
	return
}

@(private)
parse_type_base :: proc(p: ^Parser) -> (t: Column_Type, builtin: bool, name: string) {
	name = p_ident_or_keyword(p)
	upper := strings.to_upper(name, context.temp_allocator)
	if upper == "OPTION" {
		if !p_expect_punct(p, "(") do return {}, true, name
		inner, inner_ok, inner_name := parse_type_ref(p)
		if !inner_ok {
			p_fail(p, .Sql_Syntax, "named types cannot be nested: %q", inner_name)
			return {}, true, name
		}
		p_expect_punct(p, ")")
		return Column_Type{kind = .Option, inner_kind = inner.kind, inner_width = inner.width}, true, name
	}
	if upper == "ARRAY" {
		if !p_expect_punct(p, "(") do return {}, true, name
		inner, inner_ok, inner_name := parse_type_ref(p)
		if !inner_ok {
			p_fail(p, .Sql_Syntax, "named types cannot be nested: %q", inner_name)
			return {}, true, name
		}
		p_expect_punct(p, ")")
		return Column_Type{kind = .Array, inner_kind = inner.kind, inner_width = inner.width}, true, name
	}
	if upper == "PRODUCT" {
		if !p_expect_punct(p, "(") do return {}, true, name
		components := make([dynamic]Column_Type, 0, 2, p.alloc)
		for {
			component, component_ok, component_name := parse_type_ref(p)
			if !component_ok {
				p_fail(p, .Sql_Syntax, "named types cannot be nested: %q", component_name)
				return {}, true, name
			}
			append(&components, component)
			if !p_match_punct(p, ",") do break
		}
		p_expect_punct(p, ")")
		if len(components) < 2 {
			p_fail(p, .Sql_Syntax, "PRODUCT needs at least two components")
			return {}, true, name
		}
		return Column_Type{kind = .Product, components = components[:]}, true, name
	}
	if upper == "RESULT" {
		if !p_expect_punct(p, "(") do return {}, true, name
		ok_type, ok_ok, ok_name := parse_type_ref(p)
		if !ok_ok {
			p_fail(p, .Sql_Syntax, "named types cannot be nested: %q", ok_name)
			return {}, true, name
		}
		p_expect_punct(p, ",")
		err_type, err_ok, err_name := parse_type_ref(p)
		if !err_ok {
			p_fail(p, .Sql_Syntax, "named types cannot be nested: %q", err_name)
			return {}, true, name
		}
		p_expect_punct(p, ")")
		return Column_Type {
			kind = .Result,
			inner_kind = ok_type.kind,
			inner_width = ok_type.width,
			right_kind = err_type.kind,
			right_width = err_type.width,
		}, true, name
	}
	if kind, width, found := type_kind_from_name(name); found {
		zoned := p_skip_type_words(p, upper)
		return Column_Type{kind = kind, width = zoned ? TIMESTAMP_ZONED : width}, true, name
	}
	if serial_width := pg_serial_width(upper); serial_width > 0 {
		return Column_Type{kind = .Int, width = serial_width}, true, name
	}
	return {}, false, name
}

// p_skip_type_words reads the words that finish a type the SQL standard spells
// in more than one: `DOUBLE PRECISION`, `CHARACTER VARYING`, `TIMESTAMP WITH TIME
// ZONE`, `TIME WITHOUT TIME ZONE`. The words change nothing the engine stores.
// It answers whether the type is TIMESTAMP WITH TIME ZONE, which the
// engine keeps as a timestamp in UTC that PostgreSQL's wire shows with its zone.
@(private)
p_skip_type_words :: proc(p: ^Parser, upper: string) -> (zoned: bool) {
	switch upper {
	case "DOUBLE":
		p_match_keyword(p, "precision")
	case "CHARACTER", "CHAR", "NCHAR":
		p_match_keyword(p, "varying")
	case "TIMESTAMP", "TIME", "TIMESTAMPTZ", "TIMETZ":
		zoned = upper == "TIMESTAMPTZ"
		if p_is_keyword(p, "with") || p_is_keyword(p, "without") {
			with := p_is_keyword(p, "with")
			p_advance(p)
			p_expect_keyword(p, "time")
			p_expect_keyword(p, "zone")
			zoned = with && upper == "TIMESTAMP"
		}
	}
	return
}

// p_name_list reads `a, b, c`.
@(private)
p_name_list :: proc(p: ^Parser) -> []string {
	names := make([dynamic]string, 0, 2, p.alloc)
	for {
		append(&names, strings.to_lower(p_ident_or_keyword(p), p.alloc))
		if !p_match_punct(p, ",") do break
	}
	return names[:]
}

// parse_pg_role reads CREATE, ALTER or DROP ROLE (or USER) and a role's
// attributes: LOGIN, NOLOGIN, SUPERUSER, PASSWORD '...' and the rest.
@(private)
parse_pg_role :: proc(p: ^Parser, op: string) -> Statement {
	def := new(Pg_Object_Def, p.alloc)
	def.kind = .Role
	def.op = op
	if op == "drop" && p_match_keyword(p, "if") {
		p_expect_keyword(p, "exists")
		def.if_not_exists = true
	}
	if op == "drop" {
		def.roles = p_name_list(p)
		return Pg_Utility_Stmt{kind = .Pg_Object, object = def}
	}
	def.name = strings.to_lower(p_ident(p), p.alloc)
	p_match_keyword(p, "with")
	attrs := make([dynamic]string, 0, 2, p.alloc)
	for p.err.kind == .None && p.current.kind != .EOF && !p_is_punct(p, ";") {
		word := strings.to_lower(p_ident_or_keyword(p), p.alloc)
		switch word {
		case "password":
			// Read and kept nowhere: logging in as a role is not the wire's yet.
			if p.current.kind == .String || p_is_keyword(p, "null") do p_advance(p)
		case "connection":
			p_expect_keyword(p, "limit")
			p_advance(p)
		case "valid":
			p_expect_keyword(p, "until")
			p_advance(p)
		case "in", "role", "admin", "user":
			// IN ROLE r, ROLE r, ADMIN r: memberships, kept as attributes.
			if word == "in" do p_expect_keyword(p, "role")
			for name in p_name_list(p) do append(&attrs, strings.concatenate({word == "in" ? "member of " : "has member ", name}, p.alloc))
		case:
			append(&attrs, word)
		}
	}
	def.attrs = attrs[:]
	return Pg_Utility_Stmt{kind = .Pg_Object, object = def}
}

// p_paren_text reads `( expression )` and answers the expression's text.
@(private)
p_paren_text :: proc(p: ^Parser) -> string {
	p_expect_punct(p, "(")
	start := token_offset(p.query.source, p.current.line, p.current.column)
	parse_expression(p)
	end := token_offset(p.query.source, p.current.line, p.current.column)
	p_expect_punct(p, ")")
	if start < 0 || end < start do return ""
	return strings.trim_space(p.query.source[start:end])
}

// parse_pg_policy reads CREATE or ALTER POLICY in PostgreSQL's shape: ON t
// [AS PERMISSIVE] [FOR cmd] [TO roles] [USING (e)] [WITH CHECK (e)]. The
// engine's own `CHECK (e)` is read too.
@(private)
parse_pg_policy :: proc(p: ^Parser, op: string) -> Statement {
	def := new(Pg_Object_Def, p.alloc)
	def.kind = .Policy
	def.op = op
	def.name = p_ident(p)
	p_expect_keyword(p, "on")
	def.table = p_ident(p)
	def.cmd = "all"
	for p.err.kind == .None {
		switch {
		case p_match_keyword(p, "as"):
			if !p_match_keyword(p, "permissive") do p_expect_keyword(p, "restrictive")
		case p_match_keyword(p, "for"):
			def.cmd = strings.to_lower(p_ident_or_keyword(p), p.alloc)
		case p_match_keyword(p, "to"):
			def.roles = p_name_list(p)
		case p_match_keyword(p, "using"):
			def.using_sql = p_paren_text(p)
		case p_match_keyword(p, "with"):
			p_expect_keyword(p, "check")
			def.check_sql = p_paren_text(p)
		case p_match_keyword(p, "check"):
			def.check_sql = p_paren_text(p)
		case:
			return Pg_Utility_Stmt{kind = .Pg_Object, object = def}
		}
	}
	return Pg_Utility_Stmt{kind = .Pg_Object, object = def}
}

// parse_pg_grant reads GRANT and REVOKE as PostgreSQL writes them: privileges
// (a column list after one makes it a column privilege) ON [TABLE] t, ... or
// ON ALL TABLES IN SCHEMA s, TO or FROM roles; or roles TO roles, membership.
// WITH GRANT OPTION, GRANTED BY, CASCADE and RESTRICT are read.
@(private)
parse_pg_grant :: proc(p: ^Parser, revoke: bool) -> Statement {
	def := new(Pg_Object_Def, p.alloc)
	def.kind = .Grant
	def.op = revoke ? "revoke" : "grant"
	if revoke && p_match_keyword(p, "grant") {
		p_expect_keyword(p, "option")
		p_expect_keyword(p, "for")
	}
	privileges := make([dynamic]string, 0, 2, p.alloc)
	for p.err.kind == .None {
		word := strings.to_lower(p_ident_or_keyword(p), p.alloc)
		if word == "all" do p_match_keyword(p, "privileges")
		if p_is_punct(p, "(") {
			// A column privilege: SELECT (a, b). It grants no table right.
			p_advance(p)
			columns := p_name_list(p)
			p_expect_punct(p, ")")
			word = strings.concatenate({word, "(", strings.join(columns, ",", p.alloc), ")"}, p.alloc)
		}
		append(&privileges, word)
		if !p_match_punct(p, ",") do break
	}
	def.privileges = privileges[:]
	if p_match_keyword(p, "on") {
		if p_match_keyword(p, "all") {
			p_expect_keyword(p, "tables")
			p_expect_keyword(p, "in")
			p_expect_keyword(p, "schema")
			_ = p_name_list(p)
			def.all_tables = true
		} else if p_match_keyword(p, "tables") {
			// ALTER DEFAULT PRIVILEGES ... ON TABLES.
			def.all_tables = true
		} else {
			p_match_keyword(p, "table")
			def.targets = p_name_list(p)
		}
	}
	if revoke {
		p_expect_keyword(p, "from")
	} else {
		p_expect_keyword(p, "to")
	}
	def.roles = p_name_list(p)
	for p.err.kind == .None && p.current.kind != .EOF && !p_is_punct(p, ";") {
		switch {
		case p_match_keyword(p, "with"):
			if !p_match_keyword(p, "grant") do p_match_keyword(p, "admin")
			p_expect_keyword(p, "option")
		case p_match_keyword(p, "granted"):
			p_expect_keyword(p, "by")
			_ = p_ident(p)
		case p_match_keyword(p, "cascade"), p_match_keyword(p, "restrict"):
		case:
			p_fail(p, .Sql_Syntax, "unexpected %q after GRANT", p.current.text)
		}
	}
	return Pg_Utility_Stmt{kind = .Pg_Object, object = def}
}

// parse_pg_object reads CREATE SCHEMA, CREATE DOMAIN and CREATE FUNCTION (or
// PROCEDURE), whose objects pg_routines.odin keeps.
@(private)
parse_pg_object :: proc(p: ^Parser, or_replace: bool) -> Statement {
	stmt := new(Pg_Object_Def, p.alloc)
	stmt.or_replace = or_replace
	switch {
	case p_match_keyword(p, "schema"):
		stmt.kind = .Schema
	case p_match_keyword(p, "domain"):
		stmt.kind = .Domain
	case:
		p_advance(p)
		stmt.kind = .Function
	}
	if p_match_keyword(p, "if") {
		p_expect_keyword(p, "not")
		p_expect_keyword(p, "exists")
		stmt.if_not_exists = true
	}
	stmt.name = p_object_name(p)
	switch stmt.kind {
	case .Schema:
		if p_match_keyword(p, "authorization") do _ = p_ident(p)
	case .Domain:
		p_match_keyword(p, "as")
		start := token_offset(p.lexer.src, p.current.line, p.current.column)
		_, _, _ = parse_type_ref(p)
		if p_is_punct(p, "(") do p_type_modifiers(p, nil, "")
		end := token_offset(p.lexer.src, p.current.line, p.current.column)
		if p.current.kind == .EOF do end = len(p.lexer.src)
		if start >= 0 && end >= start do stmt.base_text = strings.clone(strings.trim_space(p.lexer.src[start:end]), p.alloc)
		for p.err.kind == .None && p.current.kind != .EOF && !p_is_punct(p, ";") {
			if p_match_keyword(p, "constraint") {
				_ = p_ident(p)
			} else if p_match_keyword(p, "not") {
				p_expect_keyword(p, "null")
				stmt.not_null = true
			} else if p_match_keyword(p, "null") {
			} else if p_match_keyword(p, "check") {
				p_expect_punct(p, "(")
				check_start := token_offset(p.lexer.src, p.current.line, p.current.column)
				_ = parse_expression(p)
				check_end := token_offset(p.lexer.src, p.current.line, p.current.column)
				p_expect_punct(p, ")")
				if check_start >= 0 && check_end >= check_start do stmt.check_sql = strings.clone(strings.trim_space(p.lexer.src[check_start:check_end]), p.alloc)
			} else {
				p_fail(p, .Sql_Unsupported, "CREATE DOMAIN does not take %q", p.current.text)
			}
		}
	case .Function:
		p_expect_punct(p, "(")
		params := make([dynamic]string, 0, 2, p.alloc)
		for p.err.kind == .None && !p_is_punct(p, ")") && p.current.kind != .EOF {
			// [IN] [name] type [DEFAULT x]: a parameter's name is the word before
			// its type when two words come before the comma.
			p_match_keyword(p, "in")
			words := make([dynamic]string, 0, 2, context.temp_allocator)
			depth := 0
			for p.current.kind != .EOF && !(depth == 0 && (p_is_punct(p, ",") || p_is_punct(p, ")"))) {
				if p_is_punct(p, "(") do depth += 1
				if p_is_punct(p, ")") do depth -= 1
				if depth == 0 && (p.current.kind == .Ident || p.current.kind == .Quoted_Ident) do append(&words, p.current.text)
				p_advance(p)
			}
			name := fmt.aprintf("$%d", len(params) + 1, allocator = p.alloc)
			if len(words) >= 2 && !strings.equal_fold(words[1], "precision") && !strings.equal_fold(words[1], "varying") do name = strings.clone(words[0], p.alloc)
			append(&params, name)
			if !p_match_punct(p, ",") do break
		}
		p_expect_punct(p, ")")
		stmt.params = params[:]
		for p.err.kind == .None && p.current.kind != .EOF && !p_is_punct(p, ";") {
			if p_match_keyword(p, "returns") {
				start := token_offset(p.lexer.src, p.current.line, p.current.column)
				if p_match_keyword(p, "setof") || p_match_keyword(p, "table") {
					p_fail(p, .Sql_Unsupported, "a function that returns a set is not supported")
					return nil
				}
				_, _, _ = parse_type_ref(p)
				if p_is_punct(p, "(") do p_type_modifiers(p, nil, "")
				end := token_offset(p.lexer.src, p.current.line, p.current.column)
				if p.current.kind == .EOF do end = len(p.lexer.src)
				if start >= 0 && end >= start do stmt.returns = strings.to_lower(strings.trim_space(p.lexer.src[start:end]), p.alloc)
			} else if p_match_keyword(p, "as") {
				if p.current.kind != .String {
					p_fail(p, .Sql_Syntax, "a function's body is a string")
					return nil
				}
				stmt.body = strings.clone(p.current.text, p.alloc)
				p_advance(p)
			} else if p_match_keyword(p, "language") {
				stmt.language = strings.to_lower(p_ident_or_keyword(p), p.alloc)
			} else {
				// IMMUTABLE, STABLE, VOLATILE, STRICT, PARALLEL SAFE, SECURITY
				// DEFINER, COST n...: read, and nothing the engine keeps.
				p_advance(p)
			}
		}
		if len(stmt.language) == 0 do stmt.language = "sql"
	case .Do, .Role, .Grant, .Policy, .Row_Security, .Set_Role:
	}
	return Pg_Utility_Stmt{kind = .Pg_Object, object = stmt}
}

// p_type_modifiers reads what follows a type's name in parentheses: the
// precision and scale of NUMERIC(p, s), kept in `t` as PostgreSQL keeps them,
// and the length of VARCHAR(n) or CHAR(n). Other types' numbers, and every
// number when `t` is nil (a type the catalog resolves later), are read and
// ignored, as SQLite reads them; a number out of PostgreSQL's range leaves the
// type unlimited rather than refusing a name SQLite takes.
@(private)
p_type_modifiers :: proc(p: ^Parser, t: ^Column_Type, upper: string) {
	if !p_match_punct(p, "(") do return
	numbers: [2]int
	count := 0
	for !p_is_punct(p, ")") && p.current.kind != .EOF {
		if p.current.kind == .Number {
			if count < 2 {
				n, ok := strconv.parse_int(p.current.text, 10)
				numbers[count] = ok ? n : -1
			}
			count += 1
		} else if !p_is_punct(p, ",") {
			count = 3
		}
		p_advance(p)
	}
	p_expect_punct(p, ")")
	if t == nil || count == 0 || count > 2 do return
	#partial switch t.kind {
	case .Decimal:
		precision, scale := numbers[0], count == 2 ? numbers[1] : 0
		if precision < 1 || precision > 1000 || scale < 0 || scale > precision do return
		t.width = u8(min(precision, 255))
		t.scale = u8(min(scale, 255))
	case .String:
		switch upper {
		case "VARCHAR", "CHARACTER", "CHAR", "NCHAR", "NVARCHAR":
			if count == 1 && numbers[0] >= 1 do t.length = u32(min(numbers[0], 10485760))
		}
	}
}

// pg_serial_width is the integer width a PostgreSQL SERIAL type stands for, or 0
// when the name is not one. SERIAL is an integer column with a sequence behind
// it; the column definition turns the sequence on.
pg_serial_width :: proc(upper: string) -> u8 {
	switch upper {
	case "SMALLSERIAL", "SERIAL2":
		return 2
	case "SERIAL", "SERIAL4", "BIGSERIAL", "SERIAL8":
		return 8
	}
	return 0
}

// parse_cast_target reads the type after `CAST(x AS` or `x::`, with the length or
// precision PostgreSQL and SQLite both allow and ignore: `VARCHAR(20)`,
// `NUMERIC(10, 2)`.
@(private)
parse_cast_target :: proc(p: ^Parser) -> (Column_Type, bool) {
	type_name := p_ident_or_keyword(p)
	p.cast_name = type_name
	p.cast_named = false
	upper := strings.to_upper(type_name, context.temp_allocator)
	kind, width, type_ok := type_kind_from_name(type_name)
	if !type_ok {
		if serial := pg_serial_width(upper); serial > 0 {
			kind, width, type_ok = .Int, serial, true
		}
	}
	if !type_ok {
		// Another name is a type the catalog may hold (an enum): the value is
		// text, and the cast checks the name and the label when it runs.
		kind, width, type_ok = .String, 8, true
		p.cast_named = true
	}
	if p_skip_type_words(p, upper) do width = TIMESTAMP_ZONED
	target := Column_Type{kind = kind, width = width}
	p_type_modifiers(p, &target, upper)
	// `::TEXT[]` is a cast to an array, the same spelling a column uses.
	for p_match_punct(p, "[") {
		p_expect_punct(p, "]")
		if target.kind == .Array {
			p_fail(p, .Sql_Unsupported, "an array of arrays is not supported")
			return {}, false
		}
		target = Column_Type{kind = .Array, inner_kind = target.kind, inner_width = target.width}
	}
	return target, true
}

@(private)
parse_create_type :: proc(p: ^Parser) -> Statement {
	stmt: Create_Type_Stmt
	if p_match_keyword(p, "if") {
		p_expect_keyword(p, "not")
		p_expect_keyword(p, "exists")
		stmt.if_not_exists = true
	}
	stmt.name = p_ident(p)
	if !p_expect_keyword(p, "as") do return stmt
	if p_match_keyword(p, "enum") {
		p_expect_punct(p, "(")
		labels := make([dynamic]string, 0, 4, p.alloc)
		for p.current.kind == .String {
			append(&labels, strings.clone(p.current.text, p.alloc))
			p_advance(p)
			if !p_match_punct(p, ",") do break
		}
		p_expect_punct(p, ")")
		stmt.enum_labels = labels[:]
		stmt.base = Column_Type{kind = .String, width = 8}
		return stmt
	}
	base, base_ok, base_name := parse_type_ref(p)
	if !base_ok {
		p_fail(p, .Sql_Syntax, "unknown base type %q", base_name)
		return stmt
	}
	stmt.base = base
	return stmt
}

@(private)
parse_fk_action :: proc(p: ^Parser) -> Foreign_Key_Action {
	if p_match_keyword(p, "cascade") do return .Cascade
	if p_match_keyword(p, "restrict") do return .Restrict
	if p_match_keyword(p, "set") {
		if p_match_keyword(p, "null") do return .Set_Null
		p_expect_keyword(p, "default")
		return .Set_Default
	}
	// NO ACTION is the default: the key is checked when the statement ends.
	if p_match_keyword(p, "no") {
		p_expect_keyword(p, "action")
		return .No_Action
	}
	p_fail(p, .Sql_Syntax, "expected CASCADE, RESTRICT, SET NULL, SET DEFAULT or NO ACTION")
	return .Restrict
}

@(private)
// parse_load_extension reads `LOAD EXTENSION name AT 'host:port' [USING a, b]`
// and `UNLOAD EXTENSION [IF EXISTS] name`.
parse_load_extension :: proc(p: ^Parser, unload: bool) -> Statement {
	stmt: Load_Extension_Stmt
	stmt.unload = unload
	p_expect_keyword(p, "extension")
	if unload && p_match_keyword(p, "if") {
		p_expect_keyword(p, "exists")
		stmt.if_exists = true
	}
	stmt.name = p_ident(p)
	if unload do return stmt
	p_expect_keyword(p, "at")
	if p.current.kind != .String {
		p_fail(p, .Sql_Syntax, "LOAD EXTENSION needs a 'host:port' string")
		return stmt
	}
	stmt.address = p.current.text
	p_advance(p)
	if p_match_keyword(p, "using") {
		reducers := make([dynamic]string, 0, 2, p.alloc)
		for {
			append(&reducers, p_ident(p))
			if !p_match_punct(p, ",") do break
		}
		stmt.reducers = reducers[:]
	}
	return stmt
}

// parse_create_virtual_table reads `CREATE VIRTUAL TABLE [IF NOT EXISTS] name
// USING module(column, ...)`.
parse_create_virtual_table :: proc(p: ^Parser) -> Statement {
	stmt: Create_Virtual_Table_Stmt
	p_expect_keyword(p, "table")
	if p_match_keyword(p, "if") {
		p_expect_keyword(p, "not")
		p_expect_keyword(p, "exists")
		stmt.if_not_exists = true
	}
	stmt.name = p_ident(p)
	p.object_start = p.ident_start
	p_expect_keyword(p, "using")
	stmt.module = p_ident(p)
	// Without arguments the module gets none.
	if !p_match_punct(p, "(") do return stmt
	columns := make([dynamic]string, 0, 2, p.alloc)
	arguments := make([dynamic]string, 0, 2, p.alloc)
	// An argument is any text up to a comma outside parentheses, as SQLite
	// passes it; its first word is a column for fts5 and rtree. Options there
	// (tokenize=..., prefix=...) are accepted and ignored: one tokenizer.
	for p.err.kind == .None && p.current.kind != .EOF {
		start := p.prev_end
		depth := 0
		for p.current.kind != .EOF {
			if depth == 0 && (p_is_punct(p, ",") || p_is_punct(p, ")")) do break
			if p_is_punct(p, "(") do depth += 1
			if p_is_punct(p, ")") do depth -= 1
			p_advance(p)
		}
		argument := p_text_since(p, start)
		if len(argument) > 0 {
			append(&arguments, argument)
			first := argument
			if space := strings.index_any(first, " \t\n\r="); space >= 0 do first = first[:space]
			append(&columns, strings.trim(first, "\"`[]'"))
		}
		if p_match_punct(p, ",") do continue
		break
	}
	p_expect_punct(p, ")")
	stmt.columns = columns[:]
	stmt.arguments = arguments[:]
	return stmt
}

parse_create_table :: proc(p: ^Parser, ephemeral: bool, event: bool) -> Statement {
	stmt: Create_Table_Stmt
	stmt.ephemeral = ephemeral
	stmt.event = event
	if p_match_keyword(p, "if") {
		p_expect_keyword(p, "not")
		p_expect_keyword(p, "exists")
		stmt.if_not_exists = true
	}
	stmt.name = p_object_name(p)
	p.object_start = p.ident_start
	// CREATE TABLE name AS SELECT ...: the columns come from the query.
	if p_match_keyword(p, "as") {
		if !p_is_keyword(p, "select") && !p_is_keyword(p, "values") {
			p_fail(p, .Sql_Syntax, "near \"%s\": syntax error", p.current.text)
			return stmt
		}
		if select_stmt, ok := parse_select(p).(Select_Stmt); ok {
			stmt.as_select = new_clone(select_stmt, p.alloc)
		}
		return stmt
	}
	if !p_expect_punct(p, "(") do return stmt
	columns := make([dynamic]Column_Def, 0, 4, p.alloc)
	constraints := make([dynamic]Table_Constraint, 0, 1, p.alloc)
	for {
		constraint_name := ""
		if p_match_keyword(p, "constraint") {
			constraint_name = p_ident(p)
		}
		if p_is_keyword(p, "foreign") {
			constraint: Table_Constraint
			constraint.name = constraint_name
			constraint.is_foreign = true
			p_expect_keyword(p, "foreign")
			p_expect_keyword(p, "key")
			p_expect_punct(p, "(")
			cols := make([dynamic]string, 0, 2, p.alloc)
			for {
				append(&cols, p_ident(p))
				if !p_match_punct(p, ",") do break
			}
			p_expect_punct(p, ")")
			constraint.columns = cols[:]
			p_expect_keyword(p, "references")
			constraint.ref_table = p_ident(p)
			p_expect_punct(p, "(")
			refs := make([dynamic]string, 0, 2, p.alloc)
			for {
				append(&refs, p_ident(p))
				if !p_match_punct(p, ",") do break
			}
			p_expect_punct(p, ")")
			constraint.ref_columns = refs[:]
			constraint.on_delete, constraint.on_update, constraint.deferred = parse_fk_clauses(p)
			append(&constraints, constraint)
			if !p_match_punct(p, ",") do break
			continue
		}
		if p_match_keyword(p, "check") {
			if !p_is_punct(p, "(") {
				p_fail(p, .Sql_Syntax, "CHECK needs a parenthesized expression")
				break
			}
			append(&constraints, Table_Constraint{name = constraint_name, is_check = true, check_sql = p_capture_paren_source(p)})
			if !p_match_punct(p, ",") do break
			continue
		}
		if p_is_keyword(p, "primary") || p_is_keyword(p, "unique") || len(constraint_name) > 0 {
			constraint: Table_Constraint
			constraint.name = constraint_name
			constraint.primary = p_match_keyword(p, "primary")
			if constraint.primary {
				p_expect_keyword(p, "key")
			} else {
				if !p_expect_keyword(p, "unique") do break
			}
			p_expect_punct(p, "(")
			cols := make([dynamic]string, 0, 2, p.alloc)
			for {
				append(&cols, p_ident(p))
				// A key column may carry a direction; it orders the key's storage in
				// SQLite and changes no answer, so it is accepted.
				if !p_match_keyword(p, "asc") do p_match_keyword(p, "desc")
				if !p_match_punct(p, ",") do break
			}
			p_expect_punct(p, ")")
			constraint.columns = cols[:]
			constraint.conflict = p_conflict_clause(p)
			if p.err.kind != .None do break
			append(&constraints, constraint)
			if !p_match_punct(p, ",") do break
			continue
		}
		column: Column_Def
		column.name = p_ident(p)
		type_start := p.prev_end
		// A column may have no type at all, as SQLite allows: it then keeps any
		// value as it arrives.
		untyped := p_is_punct(p, ",") || p_is_punct(p, ")") || p_column_constraint_ahead(p)
		parsed, builtin, type_name := Column_Type{kind = .Any}, true, ""
		if !untyped do parsed, builtin, type_name = parse_type_ref(p)
		if !builtin {
			// A type SQLite reads by its words (UNSIGNED BIG INT, VARYING
			// CHARACTER) takes every word up to the length or a constraint.
			words := make([dynamic]string, 0, 3, context.temp_allocator)
			append(&words, type_name)
			for (p.current.kind == .Ident || p.current.kind == .Quoted_Ident) && !p_column_constraint_ahead(p) {
				append(&words, p.current.text)
				p_advance(p)
			}
			if len(words) > 1 do type_name = strings.join(words[:], " ", p.alloc)
		}
		if builtin {
			column.type = parsed
			if pg_serial_width(strings.to_upper(type_name, context.temp_allocator)) > 0 {
				column.autoinc = true
				column.pg_serial = true
				column.sequence = default_sequence()
			}
		} else {
			// Not a builtin: defer to the type catalog when the statement runs.
			column.type_name = type_name
		}
		if !untyped && p_is_punct(p, "(") {
			// A NUMERIC's precision and scale and a VARCHAR's length are kept;
			// another type's are read and ignored, as SQLite reads them.
			p_type_modifiers(p, builtin ? &column.type : nil, strings.to_upper(type_name, context.temp_allocator))
		}
		if !untyped do column.declared = p_text_since(p, type_start)
		column_checks := make([dynamic]Check_Constraint, 0, 0, p.alloc)
		pending_name := ""
		for {
			// `CONSTRAINT name` may precede any column constraint; it names a CHECK
			// in error messages and is otherwise only a label.
			if p_match_keyword(p, "constraint") {
				pending_name = p_ident(p)
				continue
			}
			if p_match_keyword(p, "primary") {
				p_expect_keyword(p, "key")
				column.primary = true
				if !p_match_keyword(p, "asc") do p_match_keyword(p, "desc")
				column.primary_conflict = p_conflict_clause(p)
				continue
			}
			if p_match_keyword(p, "check") {
				if !p_is_punct(p, "(") {
					p_fail(p, .Sql_Syntax, "CHECK needs a parenthesized expression")
					break
				}
				append(&column_checks, Check_Constraint{name = pending_name, sql = p_capture_paren_source(p), column = column.name})
				pending_name = ""
				continue
			}
			if p_match_keyword(p, "references") {
				// A column-level foreign key: the same as FOREIGN KEY (column).
				fk: Table_Constraint
				fk.name = pending_name
				pending_name = ""
				fk.is_foreign = true
				cols := make([]string, 1, p.alloc)
				cols[0] = column.name
				fk.columns = cols
				fk.ref_table = p_ident(p)
				if p_match_punct(p, "(") {
					refs := make([dynamic]string, 0, 1, p.alloc)
					for {
						append(&refs, p_ident(p))
						if !p_match_punct(p, ",") do break
					}
					p_expect_punct(p, ")")
					fk.ref_columns = refs[:]
				}
				fk.on_delete, fk.on_update, fk.deferred = parse_fk_clauses(p)
				append(&constraints, fk)
				continue
			}
			if p_match_keyword(p, "autoincrement") || p_match_keyword(p, "auto_increment") {
				column.autoinc = true
				column.sequence = default_sequence()
				for {
					if p_match_keyword(p, "start") {
						if number, ok := p_sequence_number(p); ok do column.sequence.start = number
						continue
					}
					if p_match_keyword(p, "increment") {
						if number, ok := p_sequence_number(p); ok do column.sequence.increment = number
						continue
					}
					if p_match_keyword(p, "minvalue") {
						if number, ok := p_sequence_number(p); ok do column.sequence.min = number
						continue
					}
					if p_match_keyword(p, "maxvalue") {
						if number, ok := p_sequence_number(p); ok do column.sequence.max = number
						continue
					}
					break
				}
				continue
			}
			if p_match_keyword(p, "unique") {
				column.unique = true
				column.unique_conflict = p_conflict_clause(p)
				continue
			}
			if p_match_keyword(p, "not") {
				p_expect_keyword(p, "null")
				column.not_null = true
				column.not_null_conflict = p_conflict_clause(p)
				continue
			}
			if p_match_keyword(p, "null") {
				continue
			}
			if p_match_keyword(p, "default") {
				start := token_offset(p.lexer.src, p.current.line, p.current.column)
				column.default = parse_unary(p)
				end := p.current.kind == .EOF ? len(p.lexer.src) : token_offset(p.lexer.src, p.current.line, p.current.column)
				if start >= 0 && end >= start && end <= len(p.lexer.src) {
					column.default_sql = strings.trim_space(p.lexer.src[start:end])
				}
				continue
			}
			if p_match_keyword(p, "collate") {
				column.collation = p_ident_or_keyword(p)
				continue
			}
			if p_match_keyword(p, "generated") || (p_is_keyword(p, "as")) {
				if p_is_keyword(p, "as") {
					p_advance(p)
				} else {
					if !p_match_keyword(p, "always") && p_match_keyword(p, "by") {
						p_expect_keyword(p, "default")
					}
					if !p_expect_keyword(p, "as") do break
				}
				// `GENERATED { ALWAYS | BY DEFAULT } AS IDENTITY` is the standard
				// spelling of an autoincrement column. BY DEFAULT and ALWAYS both
				// give a value when the insert names none; ALWAYS does not refuse an
				// explicit one here.
				if p_match_keyword(p, "identity") {
					column.autoinc = true
					column.pg_serial = true
					column.sequence = default_sequence()
					if p_match_punct(p, "(") {
						for !p_is_punct(p, ")") && p.current.kind != .EOF do p_advance(p)
						p_expect_punct(p, ")")
					}
					continue
				}
				if !p_is_punct(p, "(") {
					p_fail(p, .Sql_Syntax, "GENERATED AS needs a parenthesized expression")
					break
				}
				column.generated = true
				column.generated_sql = p_capture_paren_text(p)
				p_match_keyword(p, "stored")
				p_match_keyword(p, "virtual")
				continue
			}
			break
		}
		column.checks = column_checks[:]
		append(&columns, column)
		if !p_match_punct(p, ",") do break
	}
	if len(columns) > SQL_MAX_COLUMN do p_fail(p, .Sql_Syntax, "too many columns on %s", stmt.name)
	stmt.constraints = constraints[:]
	p_expect_punct(p, ")")
	stmt.columns = columns[:]
	// Table options after the closing parenthesis.
	for {
		if p_match_keyword(p, "strict") {
			stmt.strict = true
			continue
		}
		if p_match_keyword(p, "without") {
			p_expect_keyword(p, "rowid")
			stmt.without_rowid = true
			_ = p_match_punct(p, ",")
			continue
		}
		// PostgreSQL's declarative partitioning: `PARTITION BY RANGE (a)`. The
		// table is one table that holds every row; the key is read and kept
		// nowhere, as no partition of it can be created (DE-109).
		if p_match_keyword(p, "partition") {
			p_expect_keyword(p, "by")
			if !p_match_keyword(p, "range") && !p_match_keyword(p, "list") && !p_match_keyword(p, "hash") {
				p_fail(p, .Sql_Syntax, "expected RANGE, LIST or HASH after PARTITION BY")
				return stmt
			}
			p_expect_punct(p, "(")
			depth := 1
			for depth > 0 && p.current.kind != .EOF {
				if p_is_punct(p, "(") do depth += 1
				if p_is_punct(p, ")") do depth -= 1
				p_advance(p)
			}
			continue
		}
		if p_match_punct(p, ",") do continue
		break
	}
	return stmt
}

// sql_parse_expression parses one expression in isolation. The result points
// into the returned query arena, so the caller destroys the query when done.
sql_parse_expression :: proc(text: string) -> (Query, ^Expr, Error) {
	source := fmt.aprintf("SELECT %s", text)
	defer delete(source)
	query, parse_err := sql_parse(source)
	if parse_err.kind != .None do return {}, nil, parse_err
	select_stmt, ok := query.statement.(Select_Stmt)
	if !ok || len(select_stmt.projections) == 0 {
		query_destroy(&query)
		return {}, nil, errf(.Sql_Syntax, "cannot parse the expression %s", text)
	}
	return query, select_stmt.projections[0].expr, ERROR_NONE
}

// p_capture_paren_text reads a parenthesized expression as SQL text, which is
// what a GENERATED column stores. Tokens are joined with single spaces and a
// string token is re-quoted, because the lexer keeps only its contents.
@(private)
p_capture_paren_text :: proc(p: ^Parser) -> string {
	depth := 0
	builder := strings.builder_make(p.alloc)
	for p.current.kind != .EOF {
		token := p.current
		if token.kind == .Punct && token.text == "(" {
			depth += 1
			if depth == 1 {
				p_advance(p)
				continue
			}
		}
		if token.kind == .Punct && token.text == ")" {
			depth -= 1
			if depth == 0 {
				p_advance(p)
				break
			}
		}
		if strings.builder_len(builder) > 0 && !(token.kind == .Punct && (token.text == ")" || token.text == ",")) do strings.write_byte(&builder, ' ')
		if token.kind == .String {
			strings.write_byte(&builder, '\'')
			for c in transmute([]u8)token.text {
				if c == '\'' do strings.write_byte(&builder, '\'')
				strings.write_byte(&builder, c)
			}
			strings.write_byte(&builder, '\'')
		} else {
			strings.write_string(&builder, token.text)
		}
		p_advance(p)
	}
	return strings.to_string(builder)
}

// p_capture_paren_source returns the source text between a `(` and its matching
// `)`, exactly as written: quotes, case and spacing included. A CHECK keeps this
// text, because SQLite's error message quotes it and a quoted identifier has to
// survive being parsed again.
@(private)
p_capture_paren_source :: proc(p: ^Parser) -> string {
	if !p_is_punct(p, "(") do return ""
	open := token_offset(p.lexer.src, p.current.line, p.current.column)
	depth := 0
	for p.current.kind != .EOF {
		if p.current.kind == .Punct && p.current.text == "(" do depth += 1
		if p.current.kind == .Punct && p.current.text == ")" {
			depth -= 1
			if depth == 0 {
				close := token_offset(p.lexer.src, p.current.line, p.current.column)
				p_advance(p)
				if open + 1 > close do return ""
				return strings.clone(strings.trim_space(p.lexer.src[open + 1:close]), p.alloc)
			}
		}
		p_advance(p)
	}
	p_fail(p, .Sql_Syntax, "unbalanced parentheses")
	return ""
}

@(private)
parse_create_index :: proc(p: ^Parser, unique: bool) -> Statement {
	stmt: Create_Index_Stmt
	stmt.unique = unique
	if p_match_keyword(p, "if") {
		p_expect_keyword(p, "not")
		p_expect_keyword(p, "exists")
		stmt.if_not_exists = true
	}
	stmt.name = p_object_name(p)
	p.object_start = p.ident_start
	p_expect_keyword(p, "on")
	stmt.table = p_ident(p)
	if p_match_keyword(p, "using") {
		method := p_ident_or_keyword(p)
		switch strings.to_upper(method, context.temp_allocator) {
		case "BTREE":
			stmt.algorithm = .Btree
		case "HASH":
			stmt.algorithm = .Hash
		case "DIRECT":
			stmt.algorithm = .Direct
		case:
			p_fail(p, .Sql_Syntax, "unknown index method %q", method)
			return stmt
		}
	}
	p_expect_punct(p, "(")
	columns := make([dynamic]string, 0, 2, p.alloc)
	exprs := make([dynamic]string, 0, 2, p.alloc)
	any_expression := false
	for {
		// A key part is a column or an expression. It is parsed as an expression
		// and kept as a column when that is all it is; otherwise its text is kept.
		start := token_offset(p.lexer.src, p.current.line, p.current.column)
		part := parse_expression(p)
		end := p.current.kind == .EOF ? len(p.lexer.src) : token_offset(p.lexer.src, p.current.line, p.current.column)
		if part == nil do return stmt
		if column, is_column := part^.(Column_Expr); is_column && len(column.table) == 0 {
			append(&columns, column.name)
			append(&exprs, "")
		} else {
			append(&columns, "")
			append(&exprs, strings.trim_space(p.lexer.src[start:end]))
			any_expression = true
		}
		// ASC/DESC order an index's storage, which answers no query differently:
		// every ORDER BY is applied by the executor or matched to the walk.
		if !p_match_keyword(p, "asc") do p_match_keyword(p, "desc")
		if !p_match_punct(p, ",") do break
		if len(columns) >= SQL_MAX_COLUMN {
			p_fail(p, .Sql_Syntax, "too many columns in index")
			break
		}
	}
	p_expect_punct(p, ")")
	stmt.columns = columns[:]
	if any_expression do stmt.exprs = exprs[:]
	// A partial index: `WHERE <expression>` to the end of the statement.
	if p_is_keyword(p, "where") {
		p_advance(p)
		start := token_offset(p.lexer.src, p.current.line, p.current.column)
		if parse_expression(p) == nil do return stmt
		end := p.current.kind == .EOF ? len(p.lexer.src) : token_offset(p.lexer.src, p.current.line, p.current.column)
		stmt.where_sql = strings.trim_right(strings.trim_space(p.lexer.src[start:end]), ";")
	}
	return stmt
}

@(private)
parse_create_view :: proc(p: ^Parser, or_replace: bool) -> Statement {
	stmt: Create_View_Stmt
	stmt.or_replace = or_replace
	if p_match_keyword(p, "if") {
		p_expect_keyword(p, "not")
		p_expect_keyword(p, "exists")
		stmt.if_not_exists = true
	}
	stmt.name = p_ident(p)
	p.object_start = p.ident_start
	p_expect_keyword(p, "as")
	// The body is stored as SQL: replaying it through the parser keeps the view
	// definition independent from the AST layout.
	start := token_offset(p.query.source, p.current.line, p.current.column)
	parse_select(p)
	end := token_offset(p.query.source, p.current.line, p.current.column)
	stmt.sql = strings.trim_space(p.query.source[start:end])
	return stmt
}

@(private)
token_offset :: proc(source: string, line, column: int) -> int {
	if line <= 1 do return clamp(column - 1, 0, len(source))
	offset := 0
	current := 1
	for offset < len(source) && current < line {
		if source[offset] == '\n' do current += 1
		offset += 1
	}
	return clamp(offset + column - 1, 0, len(source))
}

parse_create_policy :: proc(p: ^Parser) -> Statement {
	stmt: Create_Policy_Stmt
	stmt.name = p_ident(p)
	p_expect_keyword(p, "on")
	stmt.table = p_ident(p)
	for {
		if p_match_keyword(p, "using") {
			p_expect_punct(p, "(")
			start := token_offset(p.query.source, p.current.line, p.current.column)
			parse_expression(p)
			end := token_offset(p.query.source, p.current.line, p.current.column)
			stmt.using_sql = strings.trim_space(p.query.source[start:end])
			p_expect_punct(p, ")")
			continue
		}
		if p_match_keyword(p, "check") {
			p_expect_punct(p, "(")
			start := token_offset(p.query.source, p.current.line, p.current.column)
			parse_expression(p)
			end := token_offset(p.query.source, p.current.line, p.current.column)
			stmt.check_sql = strings.trim_space(p.query.source[start:end])
			p_expect_punct(p, ")")
			continue
		}
		break
	}
	return stmt
}

parse_drop :: proc(p: ^Parser) -> Statement {
	p_expect_keyword(p, "drop")
	if p_match_keyword(p, "trigger") {
		stmt: Drop_Trigger_Stmt
		if p_match_keyword(p, "if") {
			p_expect_keyword(p, "exists")
			stmt.if_exists = true
		}
		stmt.name = p_ident(p)
		return stmt
	}
	if p_match_keyword(p, "policy") {
		stmt: Drop_Policy_Stmt
		if p_match_keyword(p, "if") {
			p_expect_keyword(p, "exists")
			stmt.if_exists = true
		}
		stmt.name = p_ident(p)
		// PostgreSQL's `DROP POLICY name ON table`: a policy's name is its
		// table's, and the engine's are one namespace, so the table is checked.
		if p_match_keyword(p, "on") {
			def := new(Pg_Object_Def, p.alloc)
			def.kind = .Policy
			def.op = "drop"
			def.name = stmt.name
			def.table = p_ident(p)
			def.if_not_exists = stmt.if_exists
			return Pg_Utility_Stmt{kind = .Pg_Object, object = def}
		}
		return stmt
	}
	if p_is_keyword(p, "role") || p_is_keyword(p, "user") {
		p_advance(p)
		return parse_pg_role(p, "drop")
	}
	if p_is_keyword(p, "sequence") || p_is_keyword(p, "type") {
		stmt := Pg_Utility_Stmt{kind = p_is_keyword(p, "type") ? .Drop_Type : .Drop_Sequence}
		p_advance(p)
		if p_match_keyword(p, "if") {
			p_expect_keyword(p, "exists")
			stmt.if_exists = true
		}
		names := make([dynamic]string, 0, 1, p.alloc)
		for {
			append(&names, p_object_name(p))
			if !p_match_punct(p, ",") do break
		}
		stmt.names = names[:]
		if !p_match_keyword(p, "cascade") do p_match_keyword(p, "restrict")
		return stmt
	}
	if p_match_keyword(p, "view") {
		stmt: Drop_View_Stmt
		if p_match_keyword(p, "if") {
			p_expect_keyword(p, "exists")
			stmt.if_exists = true
		}
		stmt.name = p_ident(p)
		if !p_match_keyword(p, "cascade") do p_match_keyword(p, "restrict")
		return stmt
	}
	if p_match_keyword(p, "index") {
		stmt: Drop_Index_Stmt
		if p_match_keyword(p, "if") {
			p_expect_keyword(p, "exists")
			stmt.if_exists = true
		}
		stmt.name = p_object_name(p)
		if p_match_keyword(p, "on") do stmt.table = p_ident(p)
		return stmt
	}
	p_expect_keyword(p, "table")
	stmt: Drop_Table_Stmt
	if p_match_keyword(p, "if") {
		p_expect_keyword(p, "exists")
		stmt.if_exists = true
	}
	stmt.name = p_object_name(p)
	// PostgreSQL's CASCADE drops the views that read the table with it;
	// RESTRICT is what a DROP does anyway.
	if p_match_keyword(p, "cascade") {
		stmt.cascade = true
	} else {
		p_match_keyword(p, "restrict")
	}
	return stmt
}

// --- Expressions -----------------------------------------------------------

parse_expression :: proc(p: ^Parser) -> ^Expr {
	return expr_or_placeholder(p, parse_expression_node(p))
}

@(private)
parse_expression_node :: proc(p: ^Parser) -> ^Expr {
	// The outermost expression is level one: the check runs before the counter
	// moves, so `MAX_EXPRESSION_DEPTH` nested parentheses parse and one more does
	// not, which is the boundary the test states.
	if p.expression_depth >= MAX_EXPRESSION_DEPTH {
		p_fail(
			p,
			.Sql_Unsupported,
			"expression nests deeper than %d levels",
			MAX_EXPRESSION_DEPTH,
		)
		return nil
	}
	p.expression_depth += 1
	defer p.expression_depth -= 1
	return parse_or(p)
}

@(private)
parse_or :: proc(p: ^Parser) -> ^Expr {
	left := parse_and(p)
	for p_match_keyword(p, "or") {
		right := parse_and(p)
		left = expr_binary(p, .Or, left, right)
	}
	return left
}

@(private)
parse_and :: proc(p: ^Parser) -> ^Expr {
	left := parse_not(p)
	for p_match_keyword(p, "and") {
		right := parse_not(p)
		left = expr_binary(p, .And, left, right)
	}
	return left
}

// p_nest opens one more level of an operator that nests by recursion
// (`NOT NOT ...`, `- - ...`): such a chain is an expression as deep as it is
// long and costs the stack the same, so it counts toward MAX_EXPRESSION_DEPTH
// like parentheses do (AUDIT-14 R-9). The caller closes it with p_unnest.
@(private)
p_nest :: proc(p: ^Parser) -> bool {
	if p.expression_depth >= MAX_EXPRESSION_DEPTH {
		p_fail(p, .Sql_Unsupported, "expression nests deeper than %d levels", MAX_EXPRESSION_DEPTH)
		return false
	}
	p.expression_depth += 1
	return true
}

@(private)
p_unnest :: proc(p: ^Parser) {
	p.expression_depth -= 1
}

@(private)
parse_not :: proc(p: ^Parser) -> ^Expr {
	if p_match_keyword(p, "not") {
		if !p_nest(p) do return nil
		defer p_unnest(p)
		operand := parse_not(p)
		return expr_unary(p, .Not, operand)
	}
	return parse_comparison(p)
}

// p_call2 builds a two-argument call, which is what the array operators parse to.
@(private)
p_call2 :: proc(p: ^Parser, name: string, first, second: ^Expr) -> ^Expr {
	args := make([]^Expr, 2, p.alloc)
	args[0] = first
	args[1] = second
	e := node_call(p, name, args)
	return e
}

// p_quantified reads `ANY|SOME|ALL (array)` after a comparison. `x = ANY (a)` is
// "x is one of the elements"; `x <> ALL (a)` is "x is none of them".
@(private)
p_quantified :: proc(p: ^Parser, left: ^Expr, op: Binary_Op) -> ^Expr {
	every := p_is_keyword(p, "all")
	if op == .Eq && every {
		p_fail(p, .Sql_Unsupported, "x = ALL (array) is not supported: write NOT (x <> ANY (array))")
		p_advance(p)
		return left
	}
	if op == .Ne && !every {
		p_fail(p, .Sql_Unsupported, "x <> ANY (array) is not supported: write NOT (x = ALL (array))")
		p_advance(p)
		return left
	}
	p_advance(p)
	p_expect_punct(p, "(")
	operand := parse_expression(p)
	p_expect_punct(p, ")")
	call := p_call2(p, "array_contains", operand, left)
	if every {
		e := new(Expr, p.alloc)
		e^ = Unary_Expr{op = .Not, operand = call}
		return e
	}
	return call
}

// parse_operand parses an additive expression and any COLLATE that follows it.
@(private)
parse_operand :: proc(p: ^Parser) -> ^Expr {
	expr := parse_bitwise(p)
	for p_match_keyword(p, "collate") {
		name := p_ident_or_keyword(p)
		e := new(Expr, p.alloc)
		e^ = Collate_Expr{operand = expr, name = name}
		if !expr_deepen(p, e, expr) do return nil
		expr = e
	}
	return expr
}

parse_comparison :: proc(p: ^Parser) -> ^Expr {
	left := parse_operand(p)
	for {
		// PostgreSQL's array operators are set relations: contains, is contained
		// by, overlaps. They parse to calls so the expression tree keeps its
		// shape, and so a NULL operand answers NULL like every other operator.
		if p_match_punct(p, "@>") {
			left = p_call2(p, "array_contains", left, parse_operand(p))
			continue
		}
		if p_match_punct(p, "<@") {
			left = p_call2(p, "array_contained", left, parse_operand(p))
			continue
		}
		// `doc ? 'key'` is PostgreSQL's "has the key". After an operand a bare
		// `?` cannot be a parameter, so it is read as the operator.
		if p.current.kind == .Punct && p.current.text == "?" {
			p_advance(p)
			left = p_call2(p, "jsonb_exists", left, parse_operand(p))
			continue
		}
		if p_match_punct(p, "&&") {
			left = p_call2(p, "array_overlap", left, parse_operand(p))
			continue
		}
		if p_match_punct(p, "=") || p_match_punct(p, "==") {
			// `x = ANY (array)` is the quantified comparison; other operators
			// would need a matrix of them, so they are refused with the spelling
			// that works.
			if p_is_keyword(p, "any") || p_is_keyword(p, "some") || p_is_keyword(p, "all") {
				left = p_quantified(p, left, .Eq)
				continue
			}
			left = p_compare(p, .Eq, left, parse_operand(p))
			continue
		}
		if p_match_punct(p, "!=") || p_match_punct(p, "<>") {
			if p_is_keyword(p, "all") {
				left = p_quantified(p, left, .Ne)
				continue
			}
			left = p_compare(p, .Ne, left, parse_operand(p))
			continue
		}
		if p_match_punct(p, "<=") {
			left = p_compare(p, .Le, left, parse_operand(p))
			continue
		}
		if p_match_punct(p, ">=") {
			left = p_compare(p, .Ge, left, parse_operand(p))
			continue
		}
		if p_match_punct(p, "<") {
			left = p_compare(p, .Lt, left, parse_operand(p))
			continue
		}
		if p_match_punct(p, ">") {
			left = p_compare(p, .Gt, left, parse_operand(p))
			continue
		}
		// SQLite's postfix spellings: `x ISNULL`, `x NOTNULL`, `x NOT NULL`.
		if p_is_keyword(p, "isnull") || p_is_keyword(p, "notnull") {
			negated := p_is_keyword(p, "notnull")
			p_advance(p)
			e := new(Expr, p.alloc)
			e^ = Is_Null_Expr{operand = left, negated = negated}
			if !expr_deepen(p, e, left) do return nil
			left = e
			continue
		}
		if p_is_keyword(p, "not") {
			lexer, token := p_mark(p)
			p_advance(p)
			if p_match_keyword(p, "null") {
				e := new(Expr, p.alloc)
				e^ = Is_Null_Expr{operand = left, negated = true}
				if !expr_deepen(p, e, left) do return nil
				left = e
				continue
			}
			p_reset(p, lexer, token)
		}
		if p_match_keyword(p, "is") {
			negated := p_match_keyword(p, "not")
			if p_match_keyword(p, "null") {
				e := new(Expr, p.alloc)
				e^ = Is_Null_Expr{operand = left, negated = negated}
				if !expr_deepen(p, e, left) do return nil
				left = e
				continue
			}
			// `x IS [NOT] TRUE` asks for x's truth, as SQLite reads it.
			if p_is_keyword(p, "true") || p_is_keyword(p, "false") {
				truth := p_is_keyword(p, "true")
				p_advance(p)
				left = expr_unary(p, truth ? .Is_True : .Is_False, left)
				if left == nil do return nil
				if negated {
					left = expr_unary(p, .Not, left)
					if left == nil do return nil
				}
				continue
			}
			// `a IS [NOT] DISTINCT FROM b` is `a IS NOT b` (or `a IS b`) by
			// definition; any other right side is SQLite's null-safe comparison.
			if p_match_keyword(p, "distinct") {
				p_expect_keyword(p, "from")
				negated = !negated
			}
			left = p_compare(p, negated ? .Is_Not : .Is, left, parse_operand(p))
			continue
		}
		// PostgreSQL's regular expression matches: `~`, `~*` (ignoring case),
		// and their negations `!~`, `!~*`. SQLite has `~` only as a prefix.
		if p_is_punct(p, "~") || p_is_punct(p, "~*") || p_is_punct(p, "!~") || p_is_punct(p, "!~*") {
			left = p_regex_match(p, left)
			continue
		}
		negated := false
		if p_is_keyword(p, "not") {
			// NOT BETWEEN / NOT IN / NOT LIKE
			p_advance(p)
			negated = true
			if !p_is_keyword(p, "between") && !p_is_keyword(p, "in") && !p_is_keyword(p, "like") && !p_is_keyword(p, "ilike") && !p_is_keyword(p, "glob") && !p_is_keyword(p, "similar") && !p_is_keyword(p, "regexp") {
				p_fail(p, .Sql_Syntax, "expected BETWEEN, IN or LIKE after NOT")
				return left
			}
		}
		// `x [NOT] SIMILAR TO pattern [ESCAPE e]`: SQL's regular expressions.
		if p_match_keyword(p, "similar") {
			left = p_similar_to(p, left, negated)
			continue
		}
		if p_match_keyword(p, "between") {
			// BETWEEN SYMMETRIC takes its bounds in either order.
			symmetric := p_match_keyword(p, "symmetric")
			if !symmetric do p_match_keyword(p, "asymmetric")
			low := parse_operand(p)
			p_expect_keyword(p, "and")
			high := parse_operand(p)
			if symmetric do low, high = p_symmetric_bounds(p, low, high)
			e := new(Expr, p.alloc)
			e^ = Between_Expr{operand = left, low = low, high = high, negated = negated, low_id = p_node_id(p), high_id = p_node_id(p)}
			if !expr_deepen(p, e, left, low, high) do return nil
			left = e
			continue
		}
		if p_match_keyword(p, "in") {
			p_expect_punct(p, "(")
			if p_is_keyword(p, "select") || p_is_keyword(p, "values") || p_is_keyword(p, "with") {
				subquery := parse_scalar_subquery(p)
				p_expect_punct(p, ")")
				e := new(Expr, p.alloc)
				e^ = In_Expr{operand = left, subquery = subquery, negated = negated, id = p_node_id(p)}
				if !expr_deepen(p, e, left) do return nil
				left = e
				continue
			}
			items := make([dynamic]^Expr, 0, 4, p.alloc)
			if !p_is_punct(p, ")") {
				for {
					append(&items, parse_expression(p))
					if !p_match_punct(p, ",") do break
				}
			}
			p_expect_punct(p, ")")
			if _, is_row := row_value_items(left); is_row {
				// `(a, b) IN ((1, 2), (3, 4))` is `(a, b) = (1, 2) OR (a, b) = (3, 4)`.
				any: ^Expr
				for item in items {
					term := p_compare(p, .Eq, left, item)
					any = any == nil ? term : expr_binary(p, .Or, any, term)
				}
				if any == nil do any = expr_literal(p, value_bool(false))
				left = negated ? expr_unary(p, .Not, any) : any
				continue
			}
			e := new(Expr, p.alloc)
			e^ = In_Expr{operand = left, items = items[:], negated = negated, id = p_node_id(p)}
			if !expr_deepen(p, e, left) do return nil
			left = e
			continue
		}
		// `x [NOT] REGEXP y` is SQLite's call of the function regexp(y, x), which
		// SQLite itself does not define: a program registers it (Django does),
		// and without one the call has no function, in SQLite's words.
		if p_match_keyword(p, "regexp") {
			pattern := parse_operand(p)
			args := make([]^Expr, 2, p.alloc)
			args[0], args[1] = pattern, left
			call := node_call(p, "REGEXP", args)
			if !expr_deepen(p, call, left, pattern) do return nil
			left = negated ? expr_unary(p, .Not, call) : call
			continue
		}
		if p_is_keyword(p, "match") {
			p_advance(p)
			pattern := parse_operand(p)
			e := new(Expr, p.alloc)
			e^ = Match_Expr{operand = left, pattern = pattern}
			left = e
			continue
		}
		if p_is_keyword(p, "like") || p_is_keyword(p, "ilike") || p_is_keyword(p, "glob") {
			case_insensitive := p_is_keyword(p, "ilike")
			is_glob := p_is_keyword(p, "glob")
			p_advance(p)
			pattern := parse_operand(p)
			escape: u8 = 0
			if p_match_keyword(p, "escape") {
				if p.current.kind != .String || len(p.current.text) != 1 {
					p_fail(p, .Sql_Syntax, "ESCAPE needs a one-character string")
					return left
				}
				escape = p.current.text[0]
				p_advance(p)
			}
			e := new(Expr, p.alloc)
			e^ = Like_Expr {
				glob             = is_glob,
				operand          = left,
				pattern          = pattern,
				negated          = negated,
				case_insensitive = case_insensitive,
				escape           = escape,
			}
			if !expr_deepen(p, e, left, pattern) do return nil
			left = e
			continue
		}
		if negated {
			p_fail(p, .Sql_Syntax, "unexpected NOT")
		}
		break
	}
	return left
}

// parse_bitwise reads `& | << >>`, which SQLite binds looser than `+` and
// tighter than the comparisons, all at one level, left to right.
@(private)
parse_bitwise :: proc(p: ^Parser) -> ^Expr {
	left := parse_additive(p)
	for {
		if p_match_punct(p, "&") {
			left = expr_binary(p, .Bit_And, left, parse_additive(p))
			continue
		}
		if p_match_punct(p, "|") {
			left = expr_binary(p, .Bit_Or, left, parse_additive(p))
			continue
		}
		if p_match_punct(p, "<<") {
			left = expr_binary(p, .Shift_Left, left, parse_additive(p))
			continue
		}
		if p_match_punct(p, ">>") {
			left = expr_binary(p, .Shift_Right, left, parse_additive(p))
			continue
		}
		break
	}
	return left
}

@(private)
parse_additive :: proc(p: ^Parser) -> ^Expr {
	left := parse_multiplicative(p)
	for {
		if p_match_punct(p, "+") {
			left = expr_binary(p, .Add, left, parse_multiplicative(p))
			continue
		}
		if p_match_punct(p, "-") {
			left = expr_binary(p, .Sub, left, parse_multiplicative(p))
			continue
		}
		if p_match_punct(p, "||") {
			left = expr_binary(p, .Concat, left, parse_multiplicative(p))
			continue
		}
		break
	}
	return left
}

@(private)
parse_multiplicative :: proc(p: ^Parser) -> ^Expr {
	left := parse_unary(p)
	for {
		if p_match_punct(p, "*") {
			left = expr_binary(p, .Mul, left, parse_unary(p))
			continue
		}
		if p_match_punct(p, "/") {
			left = expr_binary(p, .Div, left, parse_unary(p))
			continue
		}
		if p_match_punct(p, "%") {
			left = expr_binary(p, .Mod, left, parse_unary(p))
			continue
		}
		break
	}
	return left
}

@(private)
parse_unary :: proc(p: ^Parser) -> ^Expr {
	return expr_or_placeholder(p, parse_unary_node(p))
}

@(private)
parse_unary_node :: proc(p: ^Parser) -> ^Expr {
	if p_is_punct(p, "-") || p_is_punct(p, "+") || p_is_punct(p, "~") {
		op := Unary_Op.Neg
		if p_is_punct(p, "+") do op = .Plus
		if p_is_punct(p, "~") do op = .Bit_Not
		p_advance(p)
		if !p_nest(p) do return nil
		defer p_unnest(p)
		operand := parse_unary(p)
		// -9223372036854775808 is the smallest integer, not the negation of a
		// number past the largest one (which SQLite reads as a real).
		if op == .Neg && operand != nil {
			if literal, is_literal := operand^.(Literal_Expr); is_literal && literal.value.kind == .Uint && literal.value.u == u64(max(i64)) + 1 {
				return expr_literal(p, value_int(min(i64)))
			}
		}
		return expr_unary(p, op, operand)
	}
	expr := parse_primary(p)
	// `x[i]` is PostgreSQL's array element, one-based as in PostgreSQL. It binds
	// like a cast, tighter than any operator.
	for expr != nil && p_match_punct(p, "[") {
		index := parse_expression(p)
		p_expect_punct(p, "]")
		args := make([]^Expr, 2, p.alloc)
		args[0] = expr
		args[1] = index
		e := node_call(p, "array_get", args)
		expr = e
	}
	// `x::type` is PostgreSQL's cast. It binds tighter than any operator, so
	// `-1::text` is `-(1::text)` and `a::int + 1` casts `a` alone.
	for expr != nil && p_match_punct(p, "::") {
		// `x::regclass` is a relation's oid and `x::regclass::text` its name;
		// regtype the same for a type (pg_catalog.odin).
		if call, is_reg := p_reg_cast(p, expr); is_reg {
			expr = call
			continue
		}
		target, target_ok := parse_cast_target(p)
		if !target_ok do return nil
		e := new(Expr, p.alloc)
		e^ = Cast_Expr{operand = expr, target = target, type_name = p.cast_name, named = p.cast_named}
		if !expr_deepen(p, e, expr) do return nil
		expr = e
	}
	// `json -> path` and `json ->> path` are SQLite's spellings of a JSON lookup:
	// the first answers JSON text, the second the SQL value json_extract gives.
	for expr != nil && (p_is_punct(p, "->") || p_is_punct(p, "->>") || p_is_punct(p, "#>") || p_is_punct(p, "#>>")) {
		// PostgreSQL's `doc #> '{a,b}'` and `#>>` follow a path of keys.
		if p_is_punct(p, "#>") || p_is_punct(p, "#>>") {
			path_name := p_is_punct(p, "#>") ? "jsonb_path_json" : "jsonb_path_text"
			p_advance(p)
			path_args := make([]^Expr, 2, p.alloc)
			path_args[0] = expr
			path_args[1] = parse_primary(p)
			expr = node_call(p, path_name, path_args)
			continue
		}
		name := p_is_punct(p, "->") ? "json_arrow" : "json_arrow_value"
		p_advance(p)
		// `doc ->> -1` counts from the end of an array: the sign is the path's.
		path := p_is_punct(p, "-") ? parse_unary(p) : parse_primary(p)
		args := make([]^Expr, 2, p.alloc)
		args[0] = expr
		args[1] = path
		e := node_call(p, name, args)
		expr = e
	}
	return expr
}

@(private)
parse_primary :: proc(p: ^Parser) -> ^Expr {
	return expr_or_placeholder(p, parse_primary_node(p))
}

@(private)
parse_primary_node :: proc(p: ^Parser) -> ^Expr {
	token := p.current
	switch token.kind {
	case .Number:
		p_advance(p)
		if len(token.text) > 2 && (token.text[1] == 'x' || token.text[1] == 'X') {
			// Sixteen digits at most, read as the 64 bits of a two's complement
			// integer: 0xffffffffffffffff is -1, as in SQLite.
			digits := token.text[2:]
			if len(digits) > 16 {
				p_fail(p, .Sql_Syntax, "hex literal too big: %s", token.text)
				return nil
			}
			bits: u64
			for c in digits {
				d, _ := hex_digit_value(c)
				bits = bits << 4 | u64(d)
			}
			return expr_literal(p, value_int(i64(bits)))
		}
		value, ok := value_parse_number(token.text)
		if !ok {
			p_fail(p, .Sql_Syntax, "invalid number %q", token.text)
			return nil
		}
		literal := expr_literal(p, value)
		if value.kind == .Float {
			if exact, exact_ok := decimal_parse_value(token.text); exact_ok do literal^ = Literal_Expr{value = value, decimal = exact}
		}
		return literal
	case .String:
		p_advance(p)
		return expr_literal(p, value_string(strings.clone(token.text, p.alloc)))
	case .Blob:
		p_advance(p)
		// In the query's arena, like a text literal: in the heap every x'..' stayed.
		bytes := make([]u8, len(token.text) / 2, p.alloc)
		for i in 0 ..< len(bytes) {
			high, high_ok := hex_digit_value(rune(token.text[i * 2]))
			low, low_ok := hex_digit_value(rune(token.text[i * 2 + 1]))
			if !high_ok || !low_ok {
				p_fail(p, .Sql_Syntax, "invalid blob literal")
				return nil
			}
			bytes[i] = u8(high << 4 | low)
		}
		return expr_literal(p, value_bytes(bytes))
	case .Ident:
		if p_is_keyword(p, "null") {
			p_advance(p)
			return expr_literal(p, value_null())
		}
		if p_is_keyword(p, "true") {
			p_advance(p)
			return expr_literal(p, value_bool(true))
		}
		if p_is_keyword(p, "false") {
			p_advance(p)
			return expr_literal(p, value_bool(false))
		}
		// `$1`, `$2`, … are PostgreSQL's numbered parameters: `$n` binds the n-th
		// value, may repeat, and the statement takes as many as the largest n.
		if len(token.text) > 1 && token.text[0] == '$' {
			number, number_ok := strconv.parse_int(token.text[1:], 10)
			if number_ok && number >= 1 {
				p_advance(p)
				e := new(Expr, p.alloc)
				e^ = Param_Expr{index = number - 1}
				p_param_slot(p, number - 1, token.text)
				return e
			}
		}
		// A trigger's RAISE(IGNORE) or RAISE(ABORT | FAIL | ROLLBACK, message). The
		// action is a keyword, not a column, so it is kept as text.
		if p_is_keyword(p, "raise") && p_next_punct(p, "(") {
			p_advance(p)
			p_expect_punct(p, "(")
			action := strings.to_lower(p.current.text, p.alloc)
			if action != "ignore" && action != "rollback" && action != "abort" && action != "fail" {
				p_fail(p, .Sql_Syntax, "near %q: syntax error", p.current.text)
				return nil
			}
			p_advance(p)
			args := make([]^Expr, action == "ignore" ? 1 : 2, p.alloc)
			args[0] = expr_literal(p, value_string(action))
			if action != "ignore" {
				p_expect_punct(p, ",")
				// The message is a string literal, as SQLite's grammar has it.
				if p.current.kind != .String {
					p_fail(p, .Sql_Syntax, "near %q: syntax error", p.current.text)
					return nil
				}
				args[1] = expr_literal(p, value_string(strings.clone(p.current.text, p.alloc)))
				p_advance(p)
				if !p_is_punct(p, ")") {
					p_fail(p, .Sql_Syntax, "near %q: syntax error", p.current.text)
					return nil
				}
			}
			p_expect_punct(p, ")")
			e := node_call(p, RAISE_CALL, args)
			return e
		}
		// SQLite's time keywords: the current UTC moment as text, as datetime(),
		// date() and time() of 'now' give it.
		if p_is_keyword(p, "current_timestamp") || p_is_keyword(p, "current_date") || p_is_keyword(p, "current_time") {
			function := "datetime"
			if p_is_keyword(p, "current_date") do function = "date"
			if p_is_keyword(p, "current_time") do function = "time"
			p_advance(p)
			if p_match_punct(p, "(") do p_expect_punct(p, ")")
			args := make([]^Expr, 1, p.alloc)
			args[0] = expr_literal(p, value_string("now"))
			e := node_call(p, function, args)
			return e
		}
		// The SQL-standard session values are written without parentheses:
		// `SELECT current_user`. They are calls, not column names.
		if p_is_keyword(p, "current_user") || p_is_keyword(p, "session_user") ||
		   p_is_keyword(p, "current_schema") || p_is_keyword(p, "current_catalog") {
			name := strings.to_lower(p.current.text, p.alloc)
			p_advance(p)
			if p_match_punct(p, "(") do p_expect_punct(p, ")")
			e := node_call(p, name, nil)
			return e
		}
		// `ARRAY[...]` builds an array from its elements. `array` is also a
		// perfectly good column name, so the bracket decides: without one the
		// token is put back and read as a name.
		if p_is_keyword(p, "array") {
			lexer, saved := p_mark(p)
			p_advance(p)
			if p_match_punct(p, "[") {
				items := make([dynamic]^Expr, 0, 2, p.alloc)
				if !p_is_punct(p, "]") {
					for {
						append(&items, parse_expression(p))
						if !p_match_punct(p, ",") do break
					}
				}
				p_expect_punct(p, "]")
				e := node_call(p, "array_make", items[:])
				return e
			}
			p_reset(p, lexer, saved)
		}
		// SQL's typed literals: `DATE '2020-01-02'`, `TIMESTAMP '...'`,
		// `TIME '...'`, `INTERVAL '1 day'`, read as the cast they are.
		if p_is_keyword(p, "date") || p_is_keyword(p, "time") || p_is_keyword(p, "timestamp") || p_is_keyword(p, "timestamptz") || p_is_keyword(p, "interval") {
			if literal := p_typed_literal(p); literal != nil do return literal
		}
		if p_is_keyword(p, "cast") do return parse_cast_call(p)
		if p_is_keyword(p, "exists") {
			p_advance(p)
			p_expect_punct(p, "(")
			subquery := parse_scalar_subquery(p)
			p_expect_punct(p, ")")
			e := new(Expr, p.alloc)
			e^ = Subquery_Expr{select = subquery, exists = true}
			return e
		}
		if p_is_keyword(p, "case") {
			return parse_case_expression(p)
		}
		name := p_ident(p)
		// A call has its own frame: its locals would otherwise sit in every
		// level of a nested expression.
		if p_is_punct(p, "(") do return parse_call(p, name)
		if p_match_punct(p, ".") {
			if p_match_punct(p, "*") {
				e := new(Expr, p.alloc)
				e^ = Star_Expr{table = name}
				return e
			}
			column_name := p_ident(p)
			// `pg_catalog.format_type(...)`: a function named with its schema.
			if p_is_punct(p, "(") && pg_function_schema(name) do return parse_call(p, column_name)
			// A dotted chain is a qualified column: `database.table.column`
			// keeps everything before the last part as the table name, which is
			// how an attached table is named (`side.other_items.name`).
			// PostgreSQL's schema in front, `pg_catalog.pg_class.relname`, is
			// dropped: the table is named on its own in the FROM.
			table := name
			for p_match_punct(p, ".") {
				if table == name && pg_function_schema(name) do table = column_name
				else do table = strings.concatenate({table, ".", column_name}, p.alloc)
				column_name = p_ident(p)
			}
			column := node_column(p, table, column_name)
			return column
		}
		column := node_column(p, "", name)
		return column
	case .Quoted_Ident:
		name := p_ident(p)
		if p_match_punct(p, ".") {
			if p_match_punct(p, "*") {
				e := new(Expr, p.alloc)
				e^ = Star_Expr{table = name}
				return e
			}
			column_name := p_ident(p)
			table := name
			for p_match_punct(p, ".") {
				table = strings.concatenate({table, ".", column_name}, p.alloc)
				column_name = p_ident(p)
			}
			column := node_column(p, table, column_name)
			return column
		}
		column := node_column(p, "", name)
		return column
	case .Punct:
		if token.text == "?" {
			p_advance(p)
			e := new(Expr, p.alloc)
			e^ = Param_Expr{index = p.param_count}
			p_param_slot(p, p.param_count, "")
			return e
		}
		// `?NNN` binds the n-th value; it may repeat, and a bare `?` after it
		// takes the next number, as in SQLite.
		if len(token.text) > 1 && token.text[0] == '?' {
			number, number_ok := strconv.parse_int(token.text[1:], 10)
			if !number_ok || number < 1 || number > SQL_MAX_PARAMETER {
				p_fail(p, .Sql_Syntax, "variable number must be between ?1 and ?%d", SQL_MAX_PARAMETER)
				return nil
			}
			p_advance(p)
			e := new(Expr, p.alloc)
			e^ = Param_Expr{index = number - 1}
			p_param_slot(p, number - 1, token.text)
			return e
		}
		// `:name`, `@name` and `$name` take the next number the first time a name
		// appears and the same number every time after.
		if len(token.text) > 1 && (token.text[0] == ':' || token.text[0] == '@' || token.text[0] == '$') {
			p_advance(p)
			index := p.param_count
			for name, slot in p.param_names {
				if name == token.text {
					index = slot
					break
				}
			}
			e := new(Expr, p.alloc)
			e^ = Param_Expr{index = index}
			p_param_slot(p, index, token.text)
			return e
		}
		if token.text == "*" {
			p_advance(p)
			e := new(Expr, p.alloc)
			e^ = Star_Expr{}
			return e
		}
		if token.text == "(" {
			p_advance(p)
			if p_is_keyword(p, "select") || p_is_keyword(p, "values") || p_is_keyword(p, "with") {
				subquery := parse_scalar_subquery(p)
				p_expect_punct(p, ")")
				e := new(Expr, p.alloc)
				e^ = Subquery_Expr{select = subquery}
				return e
			}
			inner := parse_expression(p)
			if p_is_punct(p, ",") {
				// A row value, `(a, b)`. Comparisons and IN take it apart into
				// scalar terms; anywhere else it is refused when evaluated.
				items := make([dynamic]^Expr, 0, 2, p.alloc)
				append(&items, inner)
				for p_match_punct(p, ",") do append(&items, parse_expression(p))
				p_expect_punct(p, ")")
				e := node_call(p, ROW_VALUE_CALL, items[:])
				return e
			}
			p_expect_punct(p, ")")
			return inner
		}
		p_fail(p, .Sql_Syntax, "unexpected token %q", token.text)
		return nil
	case .EOF:
		p_fail(p, .Sql_Syntax, "unexpected end of statement")
		return nil
	}
	p_fail(p, .Sql_Syntax, "unexpected token %q", token.text)
	return nil
}

// ROW_VALUE_CALL names the node a row value `(a, b)` parses to. It has a space,
// so no function a statement can call has this name.
ROW_VALUE_CALL :: "row value"

// RAISE_CALL names the node a trigger's RAISE(...) parses to; like
// ROW_VALUE_CALL it has a space, so no function a program registers is it.
RAISE_CALL :: "raise action"

row_value_items :: proc(e: ^Expr) -> ([]^Expr, bool) {
	if e == nil do return nil, false
	call, is_call := e^.(Call_Expr)
	if !is_call || call.name != ROW_VALUE_CALL do return nil, false
	return call.args, true
}

// p_compare builds a comparison, taking row values apart into the scalar terms
// SQL defines them by: `(a, b) = (c, d)` is `a = c AND b = d`, `(a, b) < (c, d)`
// is `a < c OR (a = c AND b < d)`, and IS / IS NOT likewise. NULL then behaves as
// it does in SQLite, because it does in each term.
@(private)
p_compare :: proc(p: ^Parser, op: Binary_Op, left, right: ^Expr) -> ^Expr {
	l, left_row := row_value_items(left)
	r, right_row := row_value_items(right)
	if !left_row && !right_row do return expr_binary(p, op, left, right)
	if left_row != right_row || len(l) != len(r) {
		p_fail(p, .Sql_Syntax, "row value misused")
		return nil
	}
	#partial switch op {
	case .Eq, .Is:
		all: ^Expr
		for i in 0 ..< len(l) {
			term := expr_binary(p, op, l[i], r[i])
			all = all == nil ? term : expr_binary(p, .And, all, term)
		}
		return all
	case .Ne, .Is_Not:
		any: ^Expr
		for i in 0 ..< len(l) {
			term := expr_binary(p, op, l[i], r[i])
			any = any == nil ? term : expr_binary(p, .Or, any, term)
		}
		return any
	case .Lt, .Le, .Gt, .Ge:
		// Built from the last column back: the last term uses the operator as
		// written, every earlier one its strict form or equality and the rest.
		strict := op == .Le ? Binary_Op.Lt : op == .Ge ? Binary_Op.Gt : op
		result := expr_binary(p, op, l[len(l) - 1], r[len(r) - 1])
		for i := len(l) - 2; i >= 0; i -= 1 {
			equal_then := expr_binary(p, .And, expr_binary(p, .Eq, l[i], r[i]), result)
			result = expr_binary(p, .Or, expr_binary(p, strict, l[i], r[i]), equal_then)
		}
		return result
	}
	p_fail(p, .Sql_Syntax, "row value misused")
	return nil
}

// expr_or_placeholder stands a NULL literal where an expression failed to
// parse. The parse has failed (p.err says why) and the tree is never run, but
// the code that reads it on the way out looks inside each node: a nil there
// crashed the process on text that ends where an expression was due
// (`SELECT 1 GROUP BY`, `ALTER TABLE t ADD COLUMN c DEFAULT`; AUDIT-14 S-1).
@(private)
expr_or_placeholder :: proc(p: ^Parser, e: ^Expr) -> ^Expr {
	if e != nil do return e
	if p.err.kind == .None do p_fail(p, .Sql_Syntax, "expected an expression, found %q", p.current.text)
	return expr_literal(p, Value{kind = .Null})
}

@(private)
expr_literal :: proc(p: ^Parser, value: Value) -> ^Expr {
	e := new(Expr, p.alloc)
	e^ = Literal_Expr{value = value}
	return e
}

@(private)
expr_binary :: proc(p: ^Parser, op: Binary_Op, left, right: ^Expr) -> ^Expr {
	if left == nil || right == nil do return left
	// A chain nests without parentheses: it is held to the same depth as
	// they are, which is also the depth evaluation allows.
	if p.binary_depth == nil do p.binary_depth = make(map[^Expr]int, 16, p.alloc)
	depth := 1 + max(p.binary_depth[left], p.binary_depth[right])
	if p.expression_depth + depth > MAX_EXPRESSION_DEPTH {
		p_fail(p, .Sql_Unsupported, "expression nests deeper than %d levels", MAX_EXPRESSION_DEPTH)
		return nil
	}
	e := new(Expr, p.alloc)
	e^ = Binary_Expr{op = op, left = left, right = right, id = p_node_id(p)}
	p.binary_depth[e] = depth
	return e
}

@(private)
expr_unary :: proc(p: ^Parser, op: Unary_Op, operand: ^Expr) -> ^Expr {
	if operand == nil do return nil
	e := new(Expr, p.alloc)
	e^ = Unary_Expr{op = op, operand = operand}
	if !expr_deepen(p, e, operand) do return nil
	return e
}

// expr_deepen records how deep the subtree of `e` is, from its children, and
// fails the parse past MAX_EXPRESSION_DEPTH. The postfix operators (COLLATE,
// IS NULL, BETWEEN, IN, LIKE, a cast) and the prefix ones build a chain in a
// loop, so the parse never recursed, but resolving and running the tree did:
// 1600 `ISNULL`s in a row overflowed the stack (AUDIT-14 R-9).
@(private)
expr_deepen :: proc(p: ^Parser, e: ^Expr, children: ..^Expr) -> bool {
	if p.binary_depth == nil do p.binary_depth = make(map[^Expr]int, 16, p.alloc)
	depth := 1
	for child in children {
		if child != nil do depth = max(depth, 1 + p.binary_depth[child])
	}
	if p.expression_depth + depth > MAX_EXPRESSION_DEPTH {
		p_fail(p, .Sql_Unsupported, "expression nests deeper than %d levels", MAX_EXPRESSION_DEPTH)
		return false
	}
	p.binary_depth[e] = depth
	return true
}

// parse_case_expression parses CASE [operand] WHEN ... THEN ... [ELSE ...] END.
// Both forms go through the same expression evaluator, so a CASE works in a
// projection, a WHERE clause, a policy, a trigger or a generated column.
@(private)
parse_case_expression :: proc(p: ^Parser) -> ^Expr {
	p_advance(p) // CASE
	operand: ^Expr
	if !p_is_keyword(p, "when") {
		operand = parse_expression(p)
	}
	branches := make([dynamic]Case_When, 0, 2, p.alloc)
	for p_match_keyword(p, "when") {
		condition := parse_expression(p)
		p_expect_keyword(p, "then")
		result := parse_expression(p)
		append(&branches, Case_When{condition = condition, result = result})
	}
	if len(branches) == 0 {
		p_fail(p, .Sql_Syntax, "CASE needs at least one WHEN branch")
		return nil
	}
	fallback: ^Expr
	if p_match_keyword(p, "else") {
		fallback = parse_expression(p)
	}
	p_expect_keyword(p, "end")
	expression := new(Expr, p.alloc)
	expression^ = Case_Expr{operand = operand, branches = branches[:], fallback = fallback}
	return expression
}

// Window_Definition is one `name AS (spec)` of a WINDOW clause.
Window_Definition :: struct {
	name: string,
	spec: Window_Expr,
}

// parse_order_items reads the terms of an ORDER BY, after BY.
@(private)
parse_order_items :: proc(p: ^Parser) -> []Order_Item {
	items := make([dynamic]Order_Item, 0, 2, p.alloc)
	for p.err.kind == .None {
		item: Order_Item
		item.expr = parse_expression(p)
		if p_match_keyword(p, "desc") {
			item.descending = true
		} else {
			_ = p_match_keyword(p, "asc")
		}
		item.nulls = parse_nulls_order(p)
		append(&items, item)
		if !p_match_punct(p, ",") do break
		if len(items) >= SQL_MAX_COLUMN {
			p_fail(p, .Sql_Syntax, "too many terms in ORDER BY clause")
			break
		}
	}
	return items[:]
}

// parse_window_spec reads a window's parentheses after the opening one:
// [base] [PARTITION BY ...] [ORDER BY ...] [frame], and the closing one. It
// answers the name of the window it builds on, if any.
@(private)
parse_window_spec :: proc(p: ^Parser, window: ^Window_Expr) -> (base: string) {
	if p.current.kind == .Ident || p.current.kind == .Quoted_Ident {
		is_clause := false
		for keyword in ([]string{"partition", "order", "rows", "range", "groups"}) {
			if p_is_keyword(p, keyword) do is_clause = true
		}
		if !is_clause do base = p_ident(p)
	}
	if p_match_keyword(p, "partition") {
		p_expect_keyword(p, "by")
		parts := make([dynamic]^Expr, 0, 2, p.alloc)
		for p.err.kind == .None {
			append(&parts, parse_expression(p))
			if !p_match_punct(p, ",") do break
		}
		window.partition = parts[:]
	}
	if p_match_keyword(p, "order") {
		p_expect_keyword(p, "by")
		window.order_by = parse_order_items(p)
	}
	// An explicit frame, or the default one when it is absent: from the
	// partition start to the last peer of each row.
	frame: Window_Frame
	if p_match_keyword(p, "rows") {
		frame.has = true
		frame.unit = .Rows
	} else if p_match_keyword(p, "range") {
		frame.has = true
		frame.unit = .Range
	} else if p_match_keyword(p, "groups") {
		frame.has = true
		frame.unit = .Groups
	}
	if frame.has {
		if p_match_keyword(p, "between") {
			frame.start = parse_frame_bound(p)
			p_expect_keyword(p, "and")
			frame.end = parse_frame_bound(p)
		} else {
			frame.start = parse_frame_bound(p)
			frame.end = Frame_Bound{kind = .Current_Row}
		}
		if p_match_keyword(p, "exclude") {
			switch {
			case p_match_keyword(p, "no"):
				p_expect_keyword(p, "others")
			case p_match_keyword(p, "current"):
				p_expect_keyword(p, "row")
				frame.exclude = .Current_Row
			case p_match_keyword(p, "group"):
				frame.exclude = .Group
			case p_match_keyword(p, "ties"):
				frame.exclude = .Ties
			case:
				p_fail(p, .Sql_Syntax, "EXCLUDE takes NO OTHERS, CURRENT ROW, GROUP or TIES")
			}
		}
		window.frame = frame
	}
	p_expect_punct(p, ")")
	return
}

// window_chain gives a window that names a defined one what it takes from it,
// with SQLite's rules: `OVER name` takes the definition whole; `OVER (name
// ...)` keeps its PARTITION BY, may add an ORDER BY it lacks and a frame, and
// may not build on a definition that has a frame.
@(private)
window_chain :: proc(
	p: ^Parser,
	window: ^Window_Expr,
	name: string,
	parenthesized: bool,
	definitions: []Window_Definition,
) -> bool {
	base: ^Window_Expr
	for &definition in definitions {
		if strings.equal_fold(definition.name, name) do base = &definition.spec
	}
	if base == nil {
		p_fail(p, .Sql_Syntax, "no such window: %s", name)
		return false
	}
	if !parenthesized {
		window.partition = base.partition
		window.order_by = base.order_by
		window.frame = base.frame
		return true
	}
	if len(window.partition) > 0 {
		p_fail(p, .Sql_Syntax, "cannot override PARTITION clause of window: %s", name)
		return false
	}
	if len(window.order_by) > 0 && len(base.order_by) > 0 {
		p_fail(p, .Sql_Syntax, "cannot override ORDER BY clause of window: %s", name)
		return false
	}
	if base.frame.has {
		p_fail(p, .Sql_Syntax, "cannot override frame specification of window: %s", name)
		return false
	}
	window.partition = base.partition
	if len(window.order_by) == 0 do window.order_by = base.order_by
	return true
}

// parse_call reads a function call after its name: the arguments, an
// aggregate's ORDER BY and FILTER, and a window's OVER.
@(private)
parse_call :: #force_no_inline proc(p: ^Parser, name: string) -> ^Expr {
	if special, is_special := parse_special_call(p, name); is_special do return special
	p_advance(p)
	call := new(Expr, p.alloc)
	call_expr: Call_Expr
	call_expr.name = name
	call_expr.id = p_node_id(p)
	if p_match_punct(p, "*") {
		call_expr.star = true
	} else if !p_is_punct(p, ")") {
		if p_match_keyword(p, "distinct") do call_expr.is_distinct = true
		args := make([dynamic]^Expr, 0, 2, p.alloc)
		for {
			append(&args, parse_expression(p))
			if !p_match_punct(p, ",") do break
		}
		call_expr.args = args[:]
		// An aggregate's own ORDER BY: `group_concat(x, ',' ORDER BY y)`.
		if p_match_keyword(p, "order") {
			p_expect_keyword(p, "by")
			call_expr.order_by = parse_order_items(p)
		}
	}
	p_expect_punct(p, ")")
	// An ordered-set aggregate, PostgreSQL's `percentile_cont(0.5) WITHIN GROUP
	// (ORDER BY x)`, is the engine's percentile_cont(x, 0.5); mode() is the
	// most frequent x.
	if p_is_keyword(p, "within") {
		p_advance(p)
		p_expect_keyword(p, "group")
		p_expect_punct(p, "(")
		p_expect_keyword(p, "order")
		p_expect_keyword(p, "by")
		items := parse_order_items(p)
		p_expect_punct(p, ")")
		if p.err.kind != .None do return nil
		if len(items) != 1 || items[0].descending {
			p_fail(p, .Sql_Unsupported, "WITHIN GROUP takes one ascending ORDER BY expression")
			return nil
		}
		args := make([]^Expr, len(call_expr.args) + 1, p.alloc)
		args[0] = items[0].expr
		copy(args[1:], call_expr.args)
		call_expr.args = args
	}
	// json_agg and jsonb_agg are json_group_array written with PostgreSQL's
	// spacing (and, for jsonb, its key order): `[1, 2]`.
	pg_text := ""
	if strings.equal_fold(name, "jsonb_agg") || strings.equal_fold(name, "json_agg") {
		pg_text = strings.equal_fold(name, "jsonb_agg") ? "pg_jsonb_text" : "pg_json_text"
		call_expr.name = "json_group_array"
	}
	defer if pg_text != "" && p.err.kind == .None {
		wrapped := new(Expr, p.alloc)
		wrapped^ = call^
		args := make([]^Expr, 1, p.alloc)
		args[0] = wrapped
		call^ = Call_Expr{name = pg_text, args = args, id = p_node_id(p)}
	}
	// FILTER (WHERE ...) only when a parenthesis follows: `filter` is
	// also a name a column or an alias may have.
	if p_is_keyword(p, "filter") {
		lexer, saved := p_mark(p)
		p_advance(p)
		if p_match_punct(p, "(") {
			p_expect_keyword(p, "where")
			call_expr.filter = parse_expression(p)
			p_expect_punct(p, ")")
		} else {
			p_reset(p, lexer, saved)
		}
	}
	if p_match_keyword(p, "over") {
		window := new(Expr, p.alloc)
		window_expr: Window_Expr
		window_expr.name = call_expr.name
		window_expr.args = call_expr.args
		window_expr.star = call_expr.star
		window_expr.is_distinct = call_expr.is_distinct
		window_expr.filter = call_expr.filter
		if len(call_expr.order_by) > 0 {
			p_fail(p, .Sql_Syntax, "ORDER BY may not be used with window function %s()", call_expr.name)
			return nil
		}
		if !p_is_punct(p, "(") {
			// OVER name: a window of the WINDOW clause, whole.
			base := p_ident(p)
			window^ = window_expr
			append(&p.windows, Pending_Window{expr = window, base = base})
			return window
		}
		p_expect_punct(p, "(")
		base := parse_window_spec(p, &window_expr)
		window^ = window_expr
		if len(base) > 0 do append(&p.windows, Pending_Window{expr = window, base = base, parenthesized = true})
		return window
	}
	// iif(c1, v1, c2, v2, ..., else) is SQLite's CASE WHEN c1 THEN v1 ... END:
	// each condition read for its truth, and only the branch taken evaluated.
	// As a function it took '0' for true and evaluated both branches (AUDIT-16
	// SQL-5).
	if len(call_expr.args) >= 2 && !call_expr.star && !call_expr.is_distinct && call_expr.filter == nil && (strings.equal_fold(name, "iif") || strings.equal_fold(name, "if")) {
		args := call_expr.args
		branches := make([]Case_When, len(args) / 2, p.alloc)
		for &branch, i in branches do branch = Case_When{condition = args[2 * i], result = args[2 * i + 1]}
		fallback: ^Expr
		if len(args) % 2 == 1 do fallback = args[len(args) - 1]
		call^ = Case_Expr{branches = branches, fallback = fallback}
		return call
	}
	call^ = call_expr
	return call
}

// pg_function_schema says a qualifier before a function's name is one of
// PostgreSQL's schemas, which every function of the engine is in.
@(private)
pg_function_schema :: proc(name: string) -> bool {
	return strings.equal_fold(name, "pg_catalog") || strings.equal_fold(name, "public")
}

// parse_cast_call reads CAST(x AS type). Its own frame keeps parse_primary's
// small. The object-identifier types are calls, as with `::`:
// `CAST(x AS REGCLASS)` is pg_regclass(x), and `CAST(CAST(x AS REGCLASS) AS
// TEXT)` the relation's name again, which is how SQLAlchemy writes them.
@(private)
parse_cast_call :: #force_no_inline proc(p: ^Parser) -> ^Expr {
	p_advance(p)
	p_expect_punct(p, "(")
	operand := parse_expression(p)
	p_expect_keyword(p, "as")
	if call, is_reg := p_reg_cast(p, operand); is_reg {
		p_expect_punct(p, ")")
		return call
	}
	target, target_ok := parse_cast_target(p)
	if !target_ok do return nil
	p_expect_punct(p, ")")
	if operand != nil && target.kind == .String {
		if call, is_call := &operand^.(Call_Expr); is_call {
			if call.name == "pg_regclass" {
				call.name = "pg_regclass_name"
				return operand
			}
			if call.name == "pg_regtype" {
				call.name = "pg_regtype_name"
				return operand
			}
		}
	}
	e := new(Expr, p.alloc)
	e^ = Cast_Expr{operand = operand, target = target, type_name = p.cast_name, named = p.cast_named}
	if !expr_deepen(p, e, operand) do return nil
	return e
}

// p_reg_cast reads a cast to one of PostgreSQL's object-identifier types:
// `::regclass` names a relation by its oid, and a following `::text` (or
// `::name`, `::varchar`) its name again; `::regtype` a type. They are calls,
// since the engine has no such type to hold the value. `::oid` is a number.
@(private)
p_reg_cast :: proc(p: ^Parser, operand: ^Expr) -> (^Expr, bool) {
	is_reg := p_is_keyword(p, "regclass") || p_is_keyword(p, "regtype")
	if !is_reg && !p_is_keyword(p, "oid") do return nil, false
	if p_is_keyword(p, "oid") {
		p_advance(p)
		e := new(Expr, p.alloc)
		e^ = Cast_Expr{operand = operand, target = Column_Type{kind = .Int, width = 8}, type_name = "oid"}
		return e, true
	}
	function := p_is_keyword(p, "regclass") ? "pg_regclass" : "pg_regtype"
	p_advance(p)
	lexer, saved := p_mark(p)
	if p_match_punct(p, "::") {
		if p_is_keyword(p, "text") || p_is_keyword(p, "name") || p_is_keyword(p, "varchar") {
			p_advance(p)
			function = function == "pg_regclass" ? "pg_regclass_name" : "pg_regtype_name"
		} else {
			p_reset(p, lexer, saved)
		}
	}
	args := make([]^Expr, 1, p.alloc)
	args[0] = operand
	return node_call(p, function, args), true
}

// parse_set reads SET after its keyword. `SET name = expr` sets a session
// variable; PostgreSQL's settings take its forms: `TO` as well as `=`, a list
// of words or strings (`SET search_path TO "$user", public`), DEFAULT,
// `SET SESSION` and `SET LOCAL` (the latter to the end of the transaction),
// `SET TIME ZONE`,
// `SET NAMES` and `SET TRANSACTION ...`, which sets the transaction's
// characteristics the single writer already gives every transaction.
@(private)
parse_set :: proc(p: ^Parser) -> Statement {
	stmt: Set_Stmt
	if !p_match_keyword(p, "session") do stmt.local = p_match_keyword(p, "local")
	if p_match_keyword(p, "characteristics") {
		p_expect_keyword(p, "as")
	}
	if p_match_keyword(p, "transaction") {
		// ISOLATION LEVEL ..., READ ONLY | READ WRITE, [NOT] DEFERRABLE.
		stmt.name = "transaction_isolation"
		words := make([dynamic]string, 0, 4, p.alloc)
		for p.current.kind == .Ident || (p.current.kind == .Punct && p.current.text == ",") {
			if p.current.kind == .Ident do append(&words, strings.to_lower(p.current.text, p.alloc))
			p_advance(p)
		}
		text := strings.join(words[:], " ", p.alloc)
		level := "serializable"
		if strings.contains(text, "read committed") do level = "read committed"
		if strings.contains(text, "repeatable read") do level = "repeatable read"
		if strings.contains(text, "read uncommitted") do level = "read uncommitted"
		stmt.value = expr_literal(p, value_string(strings.clone(level, p.alloc)))
		return stmt
	}
	if p_match_keyword(p, "time") {
		p_expect_keyword(p, "zone")
		stmt.name = "TimeZone"
	} else if p_match_keyword(p, "names") {
		stmt.name = "client_encoding"
	} else {
		stmt.name = p_ident(p)
		if !p_match_punct(p, "=") do p_expect_keyword(p, "to")
	}
	if p_match_keyword(p, "default") do return stmt
	if _, is_setting := pg_setting(stmt.name); !is_setting && stmt.name != "TimeZone" && stmt.name != "client_encoding" {
		stmt.value = parse_expression(p)
		return stmt
	}
	// A setting's value is words, numbers and strings, as written.
	parts := make([dynamic]string, 0, 2, p.alloc)
	for {
		#partial switch p.current.kind {
		case .Quoted_Ident:
			append(&parts, strings.concatenate({"\"", p.current.text, "\""}, p.alloc))
		case .Ident, .String, .Number:
			append(&parts, strings.clone(p.current.text, p.alloc))
		case .Punct:
			if p.current.text != "-" {
				p_fail(p, .Sql_Syntax, "unexpected token %q", p.current.text)
				return stmt
			}
			p_advance(p)
			append(&parts, strings.concatenate({"-", p.current.text}, p.alloc))
		case:
			p_fail(p, .Sql_Syntax, "SET %s needs a value", stmt.name)
			return stmt
		}
		p_advance(p)
		if !p_match_punct(p, ",") do break
	}
	stmt.value = expr_literal(p, value_string(strings.join(parts[:], ", ", p.alloc)))
	return stmt
}

// p_skip_locking_clause reads PostgreSQL's row-locking clauses after a
// SELECT: `FOR UPDATE`, `FOR NO KEY UPDATE`, `FOR SHARE`, `FOR KEY SHARE`,
// each with `OF table, ...` and `NOWAIT` or `SKIP LOCKED`. A transaction here
// writes alone, so the rows it reads are its until it ends: nothing to lock.
@(private)
p_skip_locking_clause :: proc(p: ^Parser) {
	for p_is_keyword(p, "for") {
		lexer, saved := p_mark(p)
		p_advance(p)
		if !(p_is_keyword(p, "update") || p_is_keyword(p, "share") || p_is_keyword(p, "no") || p_is_keyword(p, "key")) {
			p_reset(p, lexer, saved)
			return
		}
		p_match_keyword(p, "no")
		p_match_keyword(p, "key")
		if !p_match_keyword(p, "update") do p_expect_keyword(p, "share")
		if p_match_keyword(p, "of") {
			for {
				p_ident(p)
				if !p_match_punct(p, ",") do break
			}
		}
		if !p_match_keyword(p, "nowait") && p_match_keyword(p, "skip") do p_expect_keyword(p, "locked")
	}
}

// parse_special_call reads the calls SQL spells with keywords between their
// arguments: `position(a IN b)`, `substring(s FROM i FOR n)`,
// `trim(BOTH x FROM s)`, `extract(field FROM t)`. The current token is the
// opening parenthesis; a call written the ordinary way is left alone.
@(private)
parse_special_call :: proc(p: ^Parser, name: string) -> (^Expr, bool) {
	lowered := strings.to_lower(name, context.temp_allocator)
	if lowered != "position" && lowered != "substring" && lowered != "trim" && lowered != "extract" do return nil, false
	lexer, saved := p_mark(p)
	p_advance(p)
	switch lowered {
	case "position":
		needle := parse_bitwise(p)
		if !p_match_keyword(p, "in") do break
		haystack := parse_bitwise(p)
		p_expect_punct(p, ")")
		args := make([]^Expr, 2, p.alloc)
		args[0], args[1] = haystack, needle
		return node_call(p, "instr", args), true
	case "substring":
		text := parse_expression(p)
		if !p_is_keyword(p, "from") && !p_is_keyword(p, "for") do break
		start := expr_literal(p, value_int(1))
		length: ^Expr
		if p_match_keyword(p, "from") do start = parse_expression(p)
		if p_match_keyword(p, "for") do length = parse_expression(p)
		p_expect_punct(p, ")")
		args := make([dynamic]^Expr, 0, 3, p.alloc)
		append(&args, text, start)
		if length != nil do append(&args, length)
		return node_call(p, "substr", args[:]), true
	case "trim":
		function := "trim"
		keyword := false
		if p_match_keyword(p, "both") {
			keyword = true
		} else if p_match_keyword(p, "leading") {
			function, keyword = "ltrim", true
		} else if p_match_keyword(p, "trailing") {
			function, keyword = "rtrim", true
		}
		chars: ^Expr
		text: ^Expr
		if p_match_keyword(p, "from") {
			text = parse_expression(p)
		} else {
			first := parse_expression(p)
			if p_match_keyword(p, "from") {
				chars = first
				text = parse_expression(p)
			} else if keyword {
				text = first
			} else {
				break
			}
		}
		p_expect_punct(p, ")")
		args := make([dynamic]^Expr, 0, 2, p.alloc)
		append(&args, text)
		if chars != nil do append(&args, chars)
		return node_call(p, function, args[:]), true
	case "extract":
		if p.current.kind != .Ident && p.current.kind != .String do break
		field := strings.to_lower(p.current.text, p.alloc)
		p_advance(p)
		if !p_match_keyword(p, "from") do break
		source := parse_expression(p)
		p_expect_punct(p, ")")
		args := make([]^Expr, 2, p.alloc)
		args[0] = expr_literal(p, value_string(field))
		args[1] = source
		return node_call(p, "pg_extract", args), true
	}
	p_reset(p, lexer, saved)
	return nil, false
}

// p_signed_integer reads an integer literal with an optional sign.
@(private)
p_signed_integer :: proc(p: ^Parser) -> i64 {
	negative := p_match_punct(p, "-")
	if !negative do p_match_punct(p, "+")
	if p.current.kind != .Number {
		p_fail(p, .Sql_Syntax, "expected a number, found %q", p.current.text)
		return 0
	}
	value, ok := value_parse_number(p.current.text)
	n, int_ok := value_to_i64(value)
	if !ok || !int_ok {
		p_fail(p, .Sql_Syntax, "expected an integer, found %q", p.current.text)
		return 0
	}
	p_advance(p)
	return negative ? -n : n
}

// parse_sequence reads CREATE SEQUENCE or ALTER SEQUENCE after the keyword
// SEQUENCE: a name and PostgreSQL's options in any order.
@(private)
parse_sequence :: proc(p: ^Parser, kind: Pg_Utility_Kind) -> Statement {
	stmt := Pg_Utility_Stmt{kind = kind}
	if p_match_keyword(p, "if") {
		if kind == .Create_Sequence {
			p_expect_keyword(p, "not")
			stmt.if_not_exists = true
		} else {
			stmt.if_exists = true
		}
		p_expect_keyword(p, "exists")
	}
	stmt.name = p_object_name(p)
	for p.current.kind == .Ident {
		switch {
		case p_match_keyword(p, "as"):
			p_ident_or_keyword(p)
		case p_match_keyword(p, "increment"):
			p_match_keyword(p, "by")
			stmt.sequence.step = p_signed_integer(p)
		case p_match_keyword(p, "minvalue"):
			stmt.sequence.min_value = p_signed_integer(p)
			stmt.has_min = true
		case p_match_keyword(p, "maxvalue"):
			stmt.sequence.max_value = p_signed_integer(p)
			stmt.has_max = true
		case p_match_keyword(p, "no"):
			if !p_match_keyword(p, "minvalue") && !p_match_keyword(p, "maxvalue") do p_expect_keyword(p, "cycle")
		case p_match_keyword(p, "start"):
			p_match_keyword(p, "with")
			stmt.sequence.start = p_signed_integer(p)
			stmt.has_start = true
		case p_match_keyword(p, "restart"):
			stmt.restart = true
			p_match_keyword(p, "with")
			if p.current.kind == .Number || p_is_punct(p, "-") do stmt.restart_value = expr_literal(p, value_int(p_signed_integer(p)))
		case p_match_keyword(p, "cache"):
			p_signed_integer(p)
		case p_match_keyword(p, "cycle"):
			stmt.sequence.cycle = true
		case p_match_keyword(p, "owned"):
			p_expect_keyword(p, "by")
			if !p_match_keyword(p, "none") {
				table := p_ident(p)
				p_expect_punct(p, ".")
				column := p_ident(p)
				stmt.sequence.owner = strings.concatenate({table, ".", column}, p.alloc)
			}
		case:
			p_fail(p, .Sql_Syntax, "unexpected sequence option %q", p.current.text)
			return stmt
		}
	}
	return stmt
}

// parse_comment reads COMMENT ON <kind> <name> IS <text or NULL>.
@(private)
parse_comment :: proc(p: ^Parser) -> Statement {
	p_expect_keyword(p, "comment")
	p_expect_keyword(p, "on")
	stmt := Pg_Utility_Stmt{kind = .Comment}
	if p_match_keyword(p, "column") {
		table := p_ident(p)
		p_expect_punct(p, ".")
		stmt.column = p_ident(p)
		// `schema.table.column`
		if p_match_punct(p, ".") {
			table = stmt.column
			stmt.column = p_ident(p)
		}
		stmt.name = table
	} else {
		if p_match_keyword(p, "materialized") {
			p_expect_keyword(p, "view")
		} else if !(p_match_keyword(p, "table") || p_match_keyword(p, "view") || p_match_keyword(p, "index") || p_match_keyword(p, "sequence") || p_match_keyword(p, "schema") || p_match_keyword(p, "database") || p_match_keyword(p, "type")) {
			p_fail(p, .Sql_Unsupported, "COMMENT ON %s is not supported", p.current.text)
			return stmt
		}
		stmt.name = p_object_name(p)
	}
	stmt.name = strings.trim_prefix(stmt.name, "public.")
	p_expect_keyword(p, "is")
	stmt.comment = parse_expression(p)
	return stmt
}

// p_open_join_groups reads the parentheses that open a group of joins, not a
// derived table: any number of them, when the token after them is not
// SELECT, VALUES or WITH. It answers how many it read.
@(private)
p_open_join_groups :: proc(p: ^Parser) -> int {
	if !p_is_punct(p, "(") do return 0
	lexer, saved := p_mark(p)
	count := 0
	for p_match_punct(p, "(") do count += 1
	if p_is_keyword(p, "select") || p_is_keyword(p, "values") || p_is_keyword(p, "with") || p.current.kind != .Ident && p.current.kind != .Quoted_Ident {
		p_reset(p, lexer, saved)
		return 0
	}
	// `(t)` alone, a table in parentheses, is a group of one.
	return count
}

// p_close_join_group reads the parenthesis that closes a group, and the ON
// the group takes when it followed a JOIN: an inner join's condition, which
// joins the group's first table, may stand anywhere in the flat list.
@(private)
p_close_join_group :: proc(p: ^Parser, groups: ^[dynamic]int, joins: []Join_Clause) -> bool {
	p_expect_punct(p, ")")
	opened := pop(groups)
	if opened < 0 || opened >= len(joins) do return true
	// A group a LEFT JOIN opened: the joins in it are inner, and its ON is
	// answered once every table of it has a row.
	if joins[opened].kind == .Left && opened < len(joins) - 1 {
		last := len(joins) - 1
		for member in joins[opened + 1:] {
			if (member.kind != .Inner && member.kind != .Cross) || member.span > 0 {
				p_fail(p, .Sql_Unsupported, "an outer join inside a group after a LEFT JOIN is not supported")
				return false
			}
		}
		joins[opened].span = last - opened
		if p_match_keyword(p, "on") {
			condition := parse_expression(p)
			if joins[last].on == nil {
				joins[last].on = condition
			} else {
				joins[last].on = expr_binary(p, .And, joins[last].on, condition)
			}
		}
		return p.err.kind == .None
	}
	if p_match_keyword(p, "on") {
		condition := parse_expression(p)
		if joins[opened].on == nil {
			joins[opened].on = condition
		} else {
			joins[opened].on = expr_binary(p, .And, joins[opened].on, condition)
		}
	}
	return p.err.kind == .None
}

// The forms below parse in procedures of their own: their locals would
// otherwise sit in the frame of every level of a nested expression, and the
// depth the parser allows is measured in those frames.

// p_typed_literal reads `DATE '...'` and its kin as a cast, or answers nil
// (and reads nothing) when no string follows the type's name.
@(private)
p_typed_literal :: #force_no_inline proc(p: ^Parser) -> ^Expr {
	lexer, saved := p_mark(p)
	type_name := strings.clone(p.current.text, p.alloc)
	p_advance(p)
	if p.current.kind == .String {
		if kind, width, known := type_kind_from_name(type_name); known {
			operand := expr_literal(p, value_string(strings.clone(p.current.text, p.alloc)))
			p_advance(p)
			e := new(Expr, p.alloc)
			e^ = Cast_Expr{operand = operand, target = Column_Type{kind = kind, width = width}, type_name = type_name}
			return e
		}
	}
	p_reset(p, lexer, saved)
	return nil
}

// p_regex_match reads `~`, `~*`, `!~` or `!~*` and its pattern.
@(private)
p_regex_match :: #force_no_inline proc(p: ^Parser, left: ^Expr) -> ^Expr {
	op := p.current.text
	p_advance(p)
	args := make([]^Expr, 3, p.alloc)
	args[0] = left
	args[1] = parse_bitwise(p)
	args[2] = expr_literal(p, value_string(strings.has_suffix(op, "*") ? "i" : ""))
	matched := node_call(p, "pg_regex_match", args)
	return op[0] == '!' ? expr_unary(p, .Not, matched) : matched
}

// p_similar_to reads SIMILAR TO's pattern and escape after SIMILAR.
@(private)
p_similar_to :: #force_no_inline proc(p: ^Parser, left: ^Expr, negated: bool) -> ^Expr {
	p_expect_keyword(p, "to")
	args := make([dynamic]^Expr, 0, 3, p.alloc)
	append(&args, left)
	append(&args, parse_bitwise(p))
	if p_match_keyword(p, "escape") do append(&args, parse_bitwise(p))
	matched := node_call(p, "pg_similar", args[:])
	return negated ? expr_unary(p, .Not, matched) : matched
}

// p_symmetric_bounds orders BETWEEN SYMMETRIC's bounds when it runs.
@(private)
p_symmetric_bounds :: #force_no_inline proc(p: ^Parser, low, high: ^Expr) -> (^Expr, ^Expr) {
	bounds := make([]^Expr, 2, p.alloc)
	bounds[0], bounds[1] = low, high
	return node_call(p, "pg_symmetric_low", bounds), node_call(p, "pg_symmetric_high", bounds)
}

// parse_prepared reads SQL's PREPARE name [(types)] AS statement, EXECUTE
// name [(args)] and DEALLOCATE [PREPARE] name | ALL. The prepared statement
// is kept as text: it is parsed again, with its $n bound, when it runs.
@(private)
parse_prepared :: proc(p: ^Parser) -> Statement {
	stmt: Pg_Utility_Stmt
	switch {
	case p_match_keyword(p, "prepare"):
		stmt.kind = .Prepare
		stmt.name = p_ident(p)
		if p_match_punct(p, "(") {
			for !p_is_punct(p, ")") && p.current.kind != .EOF do p_advance(p)
			p_expect_punct(p, ")")
		}
		p_expect_keyword(p, "as")
		start := p.current.start
		for p.current.kind != .EOF do p_advance(p)
		stmt.text = strings.clone(strings.trim_space(p.query.source[start:]), p.alloc)
		if len(stmt.text) == 0 do p_fail(p, .Sql_Syntax, "PREPARE needs a statement")
	case p_match_keyword(p, "execute"):
		stmt.kind = .Execute
		stmt.name = p_ident(p)
		if p_match_punct(p, "(") {
			args := make([dynamic]^Expr, 0, 2, p.alloc)
			if !p_is_punct(p, ")") {
				for {
					append(&args, parse_expression(p))
					if !p_match_punct(p, ",") do break
				}
			}
			p_expect_punct(p, ")")
			stmt.args = args[:]
		}
	case:
		p_advance(p)
		stmt.kind = .Deallocate
		p_match_keyword(p, "prepare")
		if p_match_keyword(p, "all") {
			stmt.name = ""
		} else {
			stmt.name = p_ident(p)
		}
	}
	return stmt
}
