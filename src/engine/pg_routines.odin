package engine

import "core:mem"
import "core:strings"

// PostgreSQL's schemas, domains, functions and DO blocks, as far as a program
// and an ORM's migrations use them. They live in one catalog, `_pg_object`:
//
//   schema    a name. The engine has one namespace: `s.t` of a schema `s` is
//             the table `t` (pg_schema_unqualify), and two schemas cannot hold
//             two tables of one name.
//   domain    a named type (`_type`) plus its CHECK and NOT NULL, which every
//             column of the type takes when its table is created.
//   function  its parameter names, return type, language and body. A SQL
//             function is its body's one value, the parameters bound by name
//             or by `$n`; a PL/pgSQL one runs its statements (pg_plpgsql_run).
//
// PL/pgSQL is read as a list of SQL statements between BEGIN and END, with
// PERFORM (a SELECT whose rows are dropped), RETURN NEW, OLD or NULL, and NEW
// and OLD in a trigger function. DECLARE, IF, LOOP, RAISE and the rest are
// refused when the body is first read, so nothing runs half of a function.

PG_OBJECT_TABLE :: "_pg_object"
// PG_TRIGGER_FUNCTION starts the body of a trigger that EXECUTE FUNCTION
// names, before the function's name (Create_Trigger_Stmt.body).
PG_TRIGGER_FUNCTION :: "\x01execute function "
PG_OBJECT_SQL :: "CREATE TABLE IF NOT EXISTS _pg_object (kind TEXT NOT NULL, name TEXT NOT NULL, params TEXT, returns TEXT, language TEXT, body TEXT, PRIMARY KEY (kind, name))"

Pg_Function :: struct {
	name:     string,
	params:   []string,
	returns:  string,
	language: string,
	body:     string,
}

@(private)
pg_objects_ensure :: proc(tx: ^Tx) -> Error {
	if _, table_err := tx_table(tx, PG_OBJECT_TABLE); table_err.kind == .None {
		return ERROR_NONE
	} else {
		error_free(&table_err)
	}
	return pg_quiet_run(tx, PG_OBJECT_SQL, nil)
}

// pg_object_row reads one object of the catalog: params, returns, language and
// body, in the temporary allocator.
@(private)
pg_object_row :: proc(tx: ^Tx, kind, name: string) -> (row: [4]string, found: bool) {
	if _, table_err := tx_table(tx, PG_OBJECT_TABLE); table_err.kind != .None {
		error_free(&table_err)
		return
	}
	result, err := pg_quiet_execute(tx, "SELECT params, returns, language, body FROM _pg_object WHERE kind = ? AND name = ?", []Value{value_string(kind), value_string(strings.to_lower(name, context.temp_allocator))})
	if err.kind != .None {
		error_free(&err)
		return
	}
	defer sql_result_destroy(&result)
	if len(result.rows) == 0 do return
	for value, i in result.rows[0] do row[i] = strings.clone(value_to_text(value), context.temp_allocator)
	return row, true
}

sql_exec_pg_object :: proc(tx: ^Tx, stmt: ^Pg_Object_Def) -> (Sql_Result, Error) {
	ack := Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}
	#partial switch stmt.kind {
	case .Role, .Grant, .Policy, .Row_Security, .Set_Role:
		return sql_exec_pg_access(tx, stmt)
	}
	if stmt.kind == .Do {
		if stmt.language != "plpgsql" do return {}, errf(.Sql_Unsupported, "language \"%s\" does not exist", stmt.language)
		return ack, pg_plpgsql_run(tx, stmt.body, nil)
	}
	if err := pg_objects_ensure(tx); err.kind != .None do return {}, err
	kind := ""
	switch stmt.kind {
	case .Schema:
		kind = "schema"
	case .Domain:
		kind = "domain"
	case .Function:
		kind = "function"
		if stmt.language != "sql" && stmt.language != "plpgsql" do return {}, errf(.Sql_Unsupported, "language \"%s\" does not exist", stmt.language)
		if stmt.language == "plpgsql" {
			// Read now, so a body this engine cannot run is refused here.
			if _, parse_err := pg_plpgsql_statements(stmt.body); parse_err.kind != .None do return {}, parse_err
		} else {
			check_query, parse_err := sql_parse(pg_sql_body(stmt.body))
			if parse_err.kind != .None do return {}, parse_err
			query_destroy(&check_query)
		}
	case .Do, .Role, .Grant, .Policy, .Row_Security, .Set_Role:
	}
	name := strings.to_lower(stmt.name, context.temp_allocator)
	if _, exists := pg_object_row(tx, kind, name); exists {
		switch {
		case stmt.if_not_exists:
			return ack, ERROR_NONE
		case stmt.or_replace:
			if err := pg_quiet_run(tx, "DELETE FROM _pg_object WHERE kind = ? AND name = ?", []Value{value_string(kind), value_string(name)}); err.kind != .None do return {}, err
		case:
			return {}, errf(.Table_Exists, "%s \"%s\" already exists", kind, stmt.name)
		}
	}
	if stmt.kind == .Domain {
		base, base_ok := type_parse_text(stmt.base_text)
		if !base_ok do return {}, errf(.Invalid_Type, "type \"%s\" does not exist", stmt.base_text)
		if _, type_err := sql_exec_create_type(tx, Create_Type_Stmt{name = stmt.name, base = base}); type_err.kind != .None do return {}, type_err
	}
	params := strings.join(stmt.params, ",", context.temp_allocator)
	returns := stmt.kind == .Domain ? (stmt.not_null ? "not null" : "") : stmt.returns
	body := stmt.kind == .Domain ? stmt.check_sql : stmt.body
	insert_err := pg_quiet_run(tx, "INSERT INTO _pg_object (kind, name, params, returns, language, body) VALUES (?, ?, ?, ?, ?, ?)", []Value{value_string(kind), value_string(name), value_string(params), value_string(returns), value_string(stmt.language), value_string(body)})
	if insert_err.kind != .None do return {}, insert_err
	return ack, ERROR_NONE
}

// pg_domain answers a domain's CHECK and NOT NULL.
pg_domain :: proc(tx: ^Tx, name: string) -> (check: string, not_null: bool, found: bool) {
	row, exists := pg_object_row(tx, "domain", name)
	if !exists do return
	return row[3], row[1] == "not null", true
}

// pg_domain_check_for is a domain's CHECK for one column: each VALUE outside
// a quoted string becomes the column's name.
pg_domain_check_for :: proc(check, column: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	quoted := strings.concatenate({"\"", column, "\""}, context.temp_allocator)
	for i := 0; i < len(check); {
		c := check[i]
		if c == '\'' || c == '"' {
			end := i + 1
			for end < len(check) && check[end] != c do end += 1
			end = min(end + 1, len(check))
			strings.write_string(&b, check[i:end])
			i = end
			continue
		}
		if is_ident_start(c) {
			end := i + 1
			for end < len(check) && is_ident_char(check[end]) do end += 1
			word := check[i:end]
			strings.write_string(&b, strings.equal_fold(word, "value") ? quoted : word)
			i = end
			continue
		}
		strings.write_byte(&b, c)
		i += 1
	}
	return strings.to_string(b)
}

// pg_schema_known says `name` is a schema: `public`, or one CREATE SCHEMA made.
pg_schema_known :: proc(tx: ^Tx, name: string) -> bool {
	if strings.equal_fold(name, "public") do return true
	_, found := pg_object_row(tx, "schema", name)
	return found
}

// pg_function_find is a function CREATE FUNCTION made.
pg_function_find :: proc(tx: ^Tx, name: string) -> (Pg_Function, bool) {
	row, found := pg_object_row(tx, "function", name)
	if !found do return {}, false
	params: []string
	if len(row[0]) > 0 do params = strings.split(row[0], ",", context.temp_allocator)
	return Pg_Function{name = name, params = params, returns = row[1], language = row[2], body = row[3]}, true
}

// pg_sql_body is a SQL function's body without the `;` that ends it.
@(private)
pg_sql_body :: proc(body: string) -> string {
	text := strings.trim_space(body)
	for strings.has_suffix(text, ";") do text = strings.trim_space(text[:len(text) - 1])
	return text
}

// pg_function_call runs a SQL function: `SELECT (<body>) FROM (VALUES (?1,
// ?2, ...)) AS _args(x, y, ...)`, so the body reads its parameters by name as
// the columns of the row it is correlated with, or by `$n` as parameters.
pg_function_call :: proc(tx: ^Tx, function: Pg_Function, args: []Value) -> (Value, Error) {
	if len(args) != len(function.params) {
		return {}, errf(.Invalid_Argument, "function %s takes %d arguments, not %d", function.name, len(function.params), len(args))
	}
	if function.language != "sql" do return {}, errf(.Sql_Unsupported, "a %s function is called by a trigger, not in an expression", function.language)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "SELECT (")
	strings.write_string(&b, pg_sql_body(function.body))
	strings.write_string(&b, ")")
	if len(args) > 0 {
		strings.write_string(&b, " FROM (VALUES (")
		for _, i in args {
			if i > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, "?")
			strings.write_int(&b, i + 1)
		}
		strings.write_string(&b, ")) AS _args(")
		for name, i in function.params {
			if i > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, strings.has_prefix(name, "$") ? strings.concatenate({"_arg", name[1:]}, context.temp_allocator) : sql_quoted_name(name))
		}
		strings.write_string(&b, ")")
	}
	result, err := pg_quiet_execute(tx, strings.to_string(b), args)
	if err.kind != .None do return {}, err
	defer sql_result_destroy(&result)
	if len(result.rows) == 0 || len(result.rows[0]) == 0 do return value_null(), ERROR_NONE
	return value_clone(result.rows[0][0], context.allocator), ERROR_NONE
}

// pg_plpgsql_statements reads a PL/pgSQL body this engine runs: BEGIN, SQL
// statements, END, with PERFORM and RETURN. It answers the SQL statements in
// order; RETURN ends the list.
pg_plpgsql_statements :: proc(body: string) -> ([]string, Error) {
	text := strings.trim_space(body)
	lower := strings.to_lower(text, context.temp_allocator)
	if strings.has_prefix(lower, "declare") do return nil, errf(.Sql_Unsupported, "PL/pgSQL DECLARE is not supported")
	if !strings.has_prefix(lower, "begin") do return nil, errf(.Sql_Syntax, "a PL/pgSQL body starts with BEGIN")
	text = strings.trim_space(text[len("begin"):])
	for strings.has_suffix(text, ";") do text = strings.trim_space(text[:len(text) - 1])
	if !strings.has_suffix(strings.to_lower(text, context.temp_allocator), "end") do return nil, errf(.Sql_Syntax, "a PL/pgSQL body ends with END")
	text = text[:len(text) - len("end")]
	out := make([dynamic]string, 0, 4, context.temp_allocator)
	for piece in pg_split_statements(text) {
		statement := strings.trim_space(piece)
		if len(statement) == 0 do continue
		word := strings.to_lower(statement[:min(len(statement), 8)], context.temp_allocator)
		first := strings.fields(word, context.temp_allocator)
		head := len(first) > 0 ? first[0] : ""
		switch head {
		case "return":
			return out[:], ERROR_NONE
		case "perform":
			append(&out, strings.concatenate({"SELECT ", statement[len("perform"):]}, context.temp_allocator))
		case "if", "loop", "for", "while", "raise", "declare", "begin", "exception", "case", "execute", "get", "foreach", "exit", "continue":
			return nil, errf(.Sql_Unsupported, "PL/pgSQL %s is not supported", strings.to_upper(head, context.temp_allocator))
		case:
			append(&out, statement)
		}
	}
	return out[:], ERROR_NONE
}

// pg_split_statements splits text at the `;` that are outside quotes.
@(private)
pg_split_statements :: proc(text: string) -> []string {
	out := make([dynamic]string, 0, 4, context.temp_allocator)
	start := 0
	for i := 0; i < len(text); i += 1 {
		c := text[i]
		if c == '\'' || c == '"' {
			for i += 1; i < len(text) && text[i] != c; i += 1 {}
			continue
		}
		if c == ';' {
			append(&out, text[start:i])
			start = i + 1
		}
	}
	append(&out, text[start:])
	return out[:]
}

// pg_plpgsql_run runs a PL/pgSQL body's statements in the transaction.
pg_plpgsql_run :: proc(tx: ^Tx, body: string, params: []Value) -> Error {
	statements, parse_err := pg_plpgsql_statements(body)
	if parse_err.kind != .None do return parse_err
	for statement in statements {
		result, err := sql_execute_in_tx_params(tx, statement, params)
		if err.kind != .None do return err
		sql_result_destroy(&result)
	}
	return ERROR_NONE
}

// pg_trigger_function_body is the body of a trigger that EXECUTE FUNCTION
// names: the PL/pgSQL function's statements, as a trigger's body between BEGIN
// and END holds them, where NEW and OLD are the row's.
pg_trigger_function_body :: proc(tx: ^Tx, name: string) -> (string, Error) {
	function, found := pg_function_find(tx, name)
	if !found do return "", errf(.Invalid_Argument, "function %s() does not exist", name)
	if function.language != "plpgsql" || function.returns != "trigger" {
		return "", errf(.Invalid_Argument, "function %s must return type trigger", name)
	}
	statements, err := pg_plpgsql_statements(function.body)
	if err.kind != .None do return "", err
	b := strings.builder_make(context.temp_allocator)
	for statement in statements {
		strings.write_string(&b, statement)
		strings.write_string(&b, ";\n")
	}
	return strings.to_string(b), ERROR_NONE
}

// pg_schema_unqualify reads a schema's name off the objects a PostgreSQL
// connection's statement names: `INSERT INTO s.t` and `FROM s.t` of a schema
// `s` name the table `t`. A qualifier that is no schema stays, for ATTACH.
// It also reads `FROM generate_series(...) x` as PostgreSQL does, where the
// alias names the one column too (pg_series_alias).
pg_schema_unqualify :: proc(session: ^Session, query: ^Query) {
	if session == nil || !session.postgres || query == nil do return
	statement := &query.statement
	reader: ^Tx
	defer if reader != nil do tx_end(reader)
	known :: proc(session: ^Session, reader: ^^Tx, schema: string) -> bool {
		if len(schema) == 0 do return false
		if strings.equal_fold(schema, "public") do return true
		if session_attached_get(session, schema) != nil do return false
		if reader^ == nil do reader^ = tx_begin_read(session.store)
		return pg_schema_known(reader^, schema)
	}
	name :: proc(session: ^Session, reader: ^^Tx, qualified: ^string) {
		if schema, object, is_qualified := attach_split(qualified^); is_qualified && known(session, reader, schema) do qualified^ = object
	}
	ref :: proc(session: ^Session, reader: ^^Tx, r: ^Table_Ref) {
		if len(r.schema) > 0 && known(session, reader, r.schema) do r.schema = ""
	}
	#partial switch &s in statement^ {
	case Insert_Stmt:
		name(session, &reader, &s.table)
	case Update_Stmt:
		name(session, &reader, &s.table)
	case Delete_Stmt:
		name(session, &reader, &s.table)
	case Create_Table_Stmt:
		name(session, &reader, &s.name)
	case Drop_Table_Stmt:
		name(session, &reader, &s.name)
	case Create_Index_Stmt:
		name(session, &reader, &s.table)
	case Select_Stmt:
		ref(session, &reader, &s.from)
		for &join in s.joins do ref(session, &reader, &join.table)
		// The query was moved out of sql_parse, so its own allocator still
		// names the arena where it was: the arena is reached where it is now.
		alloc := arena_allocator_owned(&query.arena)
		pg_series_alias(&s.from, alloc)
		for &join in s.joins do pg_series_alias(&join.table, alloc)
	}
}

// pg_series_alias makes `generate_series(a, b) x` the derived table
// `(SELECT * FROM generate_series(a, b)) x(x)`: in PostgreSQL the alias of a
// function that returns one column names that column. No expression node is
// made: one outside the parse would have no number of the query's.
@(private)
pg_series_alias :: proc(ref: ^Table_Ref, alloc: mem.Allocator) {
	if ref.args == nil || len(ref.alias) == 0 || len(ref.columns) > 0 || ref.subquery != nil do return
	if !strings.equal_fold(ref.name, "generate_series") || len(ref.schema) > 0 do return
	items := make([]Select_Item, 1, alloc)
	items[0] = Select_Item{star = true}
	sub := new(Select_Stmt, alloc)
	sub.projections = items
	sub.from = Table_Ref{name = ref.name, args = ref.args}
	columns := make([]string, 1, alloc)
	columns[0] = ref.alias
	ref^ = Table_Ref{name = ref.alias, subquery = sub, lateral = ref.lateral, columns = columns}
}
