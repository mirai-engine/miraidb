package engine

import "core:fmt"
import "core:hash"
import "core:slice"
import "core:strings"
import "core:sync"

// PostgreSQL's sequences and comments, kept in tables of the engine's own so
// they are logged, replayed and rolled back with the transaction that writes
// them. A sequence's nextval and setval are not taken back by a rollback, as
// PostgreSQL's are not: the store keeps what each gave (Store.sequences_given)
// and reads it before the row. A process that starts again reads the rows,
// so a value a rolled-back transaction took may be given again after it.
//
// A sequence is a row of _pg_sequence: its last value, whether nextval has
// given it (is_called), the step and bounds, and the column that owns it
// (`table.column`) when SERIAL made it. A SERIAL or IDENTITY column that is
// not the table's whole primary key reads its default from one
// (`nextval('t_c_seq')`); one that is keeps the table's own counter, as an
// INTEGER PRIMARY KEY does.
//
// A comment is a row of _pg_comment: the object's name, the column ("" for
// the object itself) and the text.

PG_SEQUENCE_TABLE :: "_pg_sequence"
PG_COMMENT_TABLE :: "_pg_comment"

// Sequence_Given is a sequence's last value and whether nextval gave it, as
// the store keeps them past a rollback.
Sequence_Given :: struct {
	last:   i64,
	called: bool,
}

// pg_sequence_given_set keeps what a sequence gave, or forgets it (forget)
// when its row says again what it gives: a RESTART, a DROP.
@(private)
pg_sequence_given_set :: proc(store: ^Store, name: string, given: Sequence_Given, forget := false) {
	sync.mutex_lock(&store.sequences_mutex)
	defer sync.mutex_unlock(&store.sequences_mutex)
	context.allocator = store.alloc
	lower := strings.to_lower(name, context.temp_allocator)
	key: string
	found := false
	for kept in store.sequences_given {
		if kept == lower {
			key, found = kept, true
			break
		}
	}
	if forget {
		if found {
			delete_key(&store.sequences_given, key)
			delete(key)
		}
		return
	}
	if !found {
		if store.sequences_given == nil do store.sequences_given = make(map[string]Sequence_Given)
		key = strings.clone(lower)
	}
	store.sequences_given[key] = given
}

Pg_Sequence :: struct {
	name:      string,
	last:      i64,
	step:      i64,
	start:     i64,
	min_value: i64,
	max_value: i64,
	called:    bool,
	cycle:     bool,
	owner:     string,
}

// pg_quiet_execute runs one of the engine's own statements in the
// transaction, without counting it in changes().
@(private)
pg_quiet_execute :: proc(tx: ^Tx, sql: string, params: []Value) -> (Sql_Result, Error) {
	catalog_scope()
	session := tx_session(tx)
	saved_last, saved_total := session.last_changes, session.total_changes
	defer session.last_changes, session.total_changes = saved_last, saved_total
	return sql_execute_in_tx_params(tx, sql, params)
}

@(private)
pg_quiet_run :: proc(tx: ^Tx, sql: string, params: []Value) -> Error {
	// nextval runs inside an expression, whose context allocates from the
	// statement's arena: the nested statement's staging is freed with the
	// store's allocator when the transaction ends, so it is made with it.
	context.allocator = tx.store.alloc
	result, err := pg_quiet_execute(tx, sql, params)
	if err.kind != .None do return err
	sql_result_destroy(&result)
	return ERROR_NONE
}

// pg_sequences reads every sequence the transaction sees.
pg_sequences :: proc(tx: ^Tx, alloc := context.temp_allocator) -> []Pg_Sequence {
	if tx_table_probe(tx, PG_SEQUENCE_TABLE) == nil do return nil
	rows := make([dynamic]Row, context.temp_allocator)
	if collect_err := tx_collect(tx, PG_SEQUENCE_TABLE, &rows); collect_err.kind != .None {
		error_drop(collect_err)
		return nil
	}
	out := make([dynamic]Pg_Sequence, 0, len(rows), alloc)
	for row in rows {
		if len(row.values) < 9 do continue
		// A table counter's floor (pg_counters_keep) is no sequence.
		if row.values[0].kind == .String && strings.has_prefix(row.values[0].s, PG_COUNTER_PREFIX) do continue
		int_at :: proc(row: Row, i: int) -> i64 {
			n, _ := value_to_i64(row.values[i])
			return n
		}
		append(&out, Pg_Sequence {
			name = strings.clone(row.values[0].s, alloc),
			last = int_at(row, 1),
			step = int_at(row, 2),
			start = int_at(row, 3),
			min_value = int_at(row, 4),
			max_value = int_at(row, 5),
			called = int_at(row, 6) != 0,
			cycle = int_at(row, 7) != 0,
			owner = row.values[8].kind == .String ? strings.clone(row.values[8].s, alloc) : "",
		})
	}
	return out[:]
}

// pg_sequence_find reads one sequence by name; `public.` and quotes are
// allowed, as a regclass is.
pg_sequence_find :: proc(tx: ^Tx, name: string) -> (Pg_Sequence, bool) {
	wanted := strings.trim_prefix(strings.trim_space(name), "public.")
	if len(wanted) >= 2 && wanted[0] == '"' && wanted[len(wanted) - 1] == '"' do wanted = wanted[1:len(wanted) - 1]
	for sequence in pg_sequences(tx) {
		if strings.equal_fold(sequence.name, wanted) do return sequence, true
	}
	return {}, false
}

// pg_sequence_create makes a sequence. min and max default to the bounds of
// the step's direction, start to the bound it starts from.
pg_sequence_create :: proc(tx: ^Tx, s: Pg_Sequence, if_not_exists := false) -> Error {
	if _, exists := pg_sequence_find(tx, s.name); exists {
		if if_not_exists do return ERROR_NONE
		return errf(.Table_Exists, "relation \"%s\" already exists", s.name)
	}
	if tx_table_probe(tx, s.name) != nil do return errf(.Table_Exists, "relation \"%s\" already exists", s.name)
	if s.step == 0 do return errf(.Invalid_Argument, "INCREMENT must not be zero")
	if s.min_value > s.max_value do return errf(.Invalid_Argument, "MINVALUE (%d) must be less than MAXVALUE (%d)", s.min_value, s.max_value)
	if s.start < s.min_value || s.start > s.max_value do return errf(.Invalid_Argument, "START value (%d) cannot be outside the sequence's bounds", s.start)
	if tx_table_probe(tx, PG_SEQUENCE_TABLE) == nil {
		create_err := pg_quiet_run(tx, "CREATE TABLE _pg_sequence (name TEXT PRIMARY KEY NOT NULL, last INTEGER NOT NULL, step INTEGER NOT NULL, start INTEGER NOT NULL, min_value INTEGER NOT NULL, max_value INTEGER NOT NULL, called INTEGER NOT NULL, cycle INTEGER NOT NULL, owner TEXT)", nil)
		if create_err.kind != .None do return create_err
	}
	owner := len(s.owner) > 0 ? value_string(s.owner) : value_null()
	// A sequence of this name a rolled-back transaction made is not this one.
	pg_sequence_given_set(tx.store, s.name, {}, forget = true)
	return pg_quiet_run(tx, "INSERT INTO _pg_sequence VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?)", []Value {
		value_string(s.name), value_int(s.start), value_int(s.step), value_int(s.start),
		value_int(s.min_value), value_int(s.max_value), value_int(s.cycle ? 1 : 0), owner,
	})
}

// pg_sequence_defaults fills the bounds and the start a CREATE SEQUENCE left
// out, as PostgreSQL does for a bigint sequence.
pg_sequence_defaults :: proc(s: ^Pg_Sequence, has_min, has_max, has_start: bool) {
	if s.step == 0 do s.step = 1
	if !has_min do s.min_value = s.step > 0 ? 1 : min(i64)
	if !has_max do s.max_value = s.step > 0 ? max(i64) : -1
	if !has_start do s.start = s.step > 0 ? s.min_value : s.max_value
}

// pg_sequence_next is nextval: the next value, past the bound an error unless
// the sequence cycles.
pg_sequence_next :: proc(tx: ^Tx, name: string) -> (i64, Error) {
	s, found := pg_sequence_find(tx, name)
	if !found do return 0, errf(.Table_Not_Found, "relation \"%s\" does not exist", name)
	// What this process gave last counts over the row, which a rollback may
	// have put back; the lock makes two sessions' nextval give two values.
	store := tx.store
	sync.mutex_lock(&store.sequences_mutex)
	if given, has := store.sequences_given[strings.to_lower(s.name, context.temp_allocator)]; has {
		s.last = given.last
		s.called = given.called
	}
	sync.mutex_unlock(&store.sequences_mutex)
	// Before its first nextval (or after setval(..., false) or a RESTART)
	// the sequence gives the value it holds; after, the one a step on.
	next := s.last
	if s.called {
		next = s.last + s.step
		overflow := (s.step > 0 && s.last > s.max_value - s.step) || (s.step < 0 && s.last < s.min_value - s.step)
		if overflow || next > s.max_value || next < s.min_value {
			if !s.cycle do return 0, errf(.Invalid_Argument, "nextval: reached %s value of sequence \"%s\" (%d)", s.step > 0 ? "maximum" : "minimum", s.name, s.step > 0 ? s.max_value : s.min_value)
			next = s.step > 0 ? s.min_value : s.max_value
		}
	}
	pg_sequence_given_set(store, s.name, Sequence_Given{last = next, called = true})
	if err := pg_quiet_run(tx, "UPDATE _pg_sequence SET last = ?, called = 1 WHERE name = ?", []Value{value_int(next), value_string(s.name)}); err.kind != .None {
		return 0, err
	}
	tx.sequences_advanced = true
	pg_sequence_remember(tx_session(tx), s.name, next)
	return next, ERROR_NONE
}

// pg_sequence_set is setval: the value nextval gave last, or (is_called
// false) the one it gives next.
pg_sequence_set :: proc(tx: ^Tx, name: string, value: i64, called: bool) -> Error {
	s, found := pg_sequence_find(tx, name)
	if !found do return errf(.Table_Not_Found, "relation \"%s\" does not exist", name)
	if value < s.min_value || value > s.max_value {
		return errf(.Invalid_Argument, "setval: value %d is out of bounds for sequence \"%s\" (%d..%d)", value, s.name, s.min_value, s.max_value)
	}
	err := pg_quiet_run(tx, "UPDATE _pg_sequence SET last = ?, called = ? WHERE name = ?", []Value{value_int(value), value_int(called ? 1 : 0), value_string(s.name)})
	if err.kind == .None {
		pg_sequence_given_set(tx.store, s.name, Sequence_Given{last = value, called = called})
		if called do pg_sequence_remember(tx_session(tx), s.name, value)
	}
	return err
}

// pg_sequence_restart is ALTER SEQUENCE ... RESTART and TRUNCATE ... RESTART
// IDENTITY: the next nextval gives `start` again.
pg_sequence_restart :: proc(tx: ^Tx, name: string, start: i64, has_start: bool) -> Error {
	s, found := pg_sequence_find(tx, name)
	if !found do return errf(.Table_Not_Found, "relation \"%s\" does not exist", name)
	value := has_start ? start : s.start
	pg_sequence_given_set(tx.store, s.name, {}, forget = true)
	return pg_quiet_run(tx, "UPDATE _pg_sequence SET last = ?, called = 0 WHERE name = ?", []Value{value_int(value), value_string(s.name)})
}

pg_sequence_drop :: proc(tx: ^Tx, name: string, if_exists: bool) -> Error {
	s, found := pg_sequence_find(tx, name)
	if !found {
		if if_exists do return ERROR_NONE
		return errf(.Table_Not_Found, "sequence \"%s\" does not exist", name)
	}
	pg_sequence_given_set(tx.store, s.name, {}, forget = true)
	return pg_quiet_run(tx, "DELETE FROM _pg_sequence WHERE name = ?", []Value{value_string(s.name)})
}

// pg_sequences_owned_by lists the sequences a table's columns own.
pg_sequences_owned_by :: proc(tx: ^Tx, table: string) -> [dynamic]string {
	out := make([dynamic]string, 0, 1, context.temp_allocator)
	prefix := strings.concatenate({table, "."}, context.temp_allocator)
	for s in pg_sequences(tx) {
		if len(s.owner) > len(prefix) && strings.equal_fold(s.owner[:len(prefix)], prefix) do append(&out, s.name)
	}
	return out
}

// pg_sequence_remember keeps what currval and lastval answer: the session's
// last nextval of each sequence.
pg_sequence_remember :: proc(session: ^Session, name: string, value: i64) {
	// The session keeps it past the statement: not in a statement's arena,
	// which a function's context allocates from.
	context.allocator = session.store.alloc
	key := strings.concatenate({"pg_currval.", strings.to_lower(name, context.temp_allocator)}, context.temp_allocator)
	session_set_variable(session, key, value_int(value))
	session_set_variable(session, "pg_lastval", value_int(value))
}

// pg_serial_column_default is the default a SERIAL column that is not its
// table's whole primary key reads from its sequence.
pg_serial_sequence_name :: proc(table, column: string, alloc := context.allocator) -> string {
	return fmt.aprintf("%s_%s_seq", table, column, allocator = alloc)
}

// pg_default_sequence reads the sequence a default calls nextval on.
pg_default_sequence :: proc(default_sql: string) -> (string, bool) {
	text := strings.trim_space(default_sql)
	if !strings.has_prefix(strings.to_lower(text, context.temp_allocator), "nextval('") do return "", false
	rest := text[len("nextval('"):]
	end := strings.index_byte(rest, '\'')
	if end < 0 do return "", false
	return rest[:end], true
}

// --- comments ---------------------------------------------------------------

// pg_comment_set is COMMENT ON: a NULL text removes the comment.
pg_comment_set :: proc(tx: ^Tx, object, column: string, text: Value) -> Error {
	if tx_table_probe(tx, PG_COMMENT_TABLE) == nil {
		if text.kind == .Null do return ERROR_NONE
		create_err := pg_quiet_run(tx, "CREATE TABLE _pg_comment (object TEXT NOT NULL, sub TEXT NOT NULL, comment TEXT NOT NULL, PRIMARY KEY (object, sub))", nil)
		if create_err.kind != .None do return create_err
	}
	lowered_object := strings.to_lower(object, context.temp_allocator)
	lowered_column := strings.to_lower(column, context.temp_allocator)
	if text.kind == .Null {
		return pg_quiet_run(tx, "DELETE FROM _pg_comment WHERE object = ? AND sub = ?", []Value{value_string(lowered_object), value_string(lowered_column)})
	}
	return pg_quiet_run(tx, "INSERT INTO _pg_comment VALUES (?, ?, ?) ON CONFLICT (object, sub) DO UPDATE SET comment = excluded.comment", []Value {
		value_string(lowered_object), value_string(lowered_column), value_string(value_to_text(text)),
	})
}

// pg_comments_forget drops the comments of an object that is gone: all of
// them for an empty column, or that column's.
pg_comments_forget :: proc(tx: ^Tx, object, column: string) -> Error {
	if tx_table_probe(tx, PG_COMMENT_TABLE) == nil do return ERROR_NONE
	lowered_object := value_string(strings.to_lower(object, context.temp_allocator))
	if len(column) == 0 do return pg_quiet_run(tx, "DELETE FROM _pg_comment WHERE object = ?", []Value{lowered_object})
	return pg_quiet_run(tx, "DELETE FROM _pg_comment WHERE object = ? AND sub = ?", []Value{lowered_object, value_string(strings.to_lower(column, context.temp_allocator))})
}

// pg_comments_on_alter keeps the comments with what ALTER TABLE renamed, and
// drops a dropped column's, as PostgreSQL keeps a comment with its object.
pg_comments_on_alter :: proc(tx: ^Tx, stmt: Alter_Table_Stmt) -> Error {
	if tx_table_probe(tx, PG_COMMENT_TABLE) == nil do return ERROR_NONE
	table := value_string(strings.to_lower(stmt.table, context.temp_allocator))
	switch {
	case len(stmt.drop_column) > 0:
		return pg_comments_forget(tx, stmt.table, stmt.drop_column)
	case len(stmt.rename_to) > 0 && len(stmt.rename_column) > 0:
		return pg_quiet_run(tx, "UPDATE _pg_comment SET sub = ? WHERE object = ? AND sub = ?", []Value {
			value_string(strings.to_lower(stmt.rename_to, context.temp_allocator)), table, value_string(strings.to_lower(stmt.rename_column, context.temp_allocator)),
		})
	case len(stmt.rename_to) > 0:
		return pg_quiet_run(tx, "UPDATE _pg_comment SET object = ? WHERE object = ?", []Value{value_string(strings.to_lower(stmt.rename_to, context.temp_allocator)), table})
	}
	return ERROR_NONE
}

Pg_Comment :: struct {
	object:  string,
	column:  string,
	comment: string,
}

// pg_comments reads every comment the transaction sees.
pg_comments :: proc(tx: ^Tx) -> []Pg_Comment {
	if tx_table_probe(tx, PG_COMMENT_TABLE) == nil do return nil
	rows := make([dynamic]Row, context.temp_allocator)
	if collect_err := tx_collect(tx, PG_COMMENT_TABLE, &rows); collect_err.kind != .None {
		error_drop(collect_err)
		return nil
	}
	out := make([dynamic]Pg_Comment, 0, len(rows), context.temp_allocator)
	for row in rows {
		if len(row.values) < 3 do continue
		append(&out, Pg_Comment{object = row.values[0].s, column = row.values[1].s, comment = row.values[2].s})
	}
	return out[:]
}

// pg_comment_of is the comment on an object (column "" for the object).
pg_comment_of :: proc(tx: ^Tx, object, column: string) -> (string, bool) {
	for c in pg_comments(tx) {
		if strings.equal_fold(c.object, object) && strings.equal_fold(c.column, column) do return c.comment, true
	}
	return "", false
}

// sql_exec_pg_utility runs CREATE, ALTER and DROP SEQUENCE and COMMENT ON.
sql_exec_pg_utility :: proc(tx: ^Tx, stmt: Pg_Utility_Stmt, params: []Value) -> (Sql_Result, Error) {
	ack := Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}
	switch stmt.kind {
	case .Pg_Object:
		return sql_exec_pg_object(tx, stmt.object)
	case .Create_Sequence:
		s := stmt.sequence
		s.name = stmt.name
		pg_sequence_defaults(&s, stmt.has_min, stmt.has_max, stmt.has_start)
		if err := pg_sequence_create(tx, s, stmt.if_not_exists); err.kind != .None do return {}, err
	case .Alter_Sequence:
		if _, found := pg_sequence_find(tx, stmt.name); !found {
			if stmt.if_exists do return ack, ERROR_NONE
			return {}, errf(.Table_Not_Found, "relation \"%s\" does not exist", stmt.name)
		}
		if stmt.sequence.step != 0 {
			if err := pg_quiet_run(tx, "UPDATE _pg_sequence SET step = ? WHERE name = ?", []Value{value_int(stmt.sequence.step), value_string(stmt.name)}); err.kind != .None do return {}, err
		}
		if stmt.has_start {
			if err := pg_quiet_run(tx, "UPDATE _pg_sequence SET start = ? WHERE name = ?", []Value{value_int(stmt.sequence.start), value_string(stmt.name)}); err.kind != .None do return {}, err
		}
		if stmt.restart {
			start := i64(0)
			if stmt.restart_value != nil {
				ctx := eval_context(Eval_Ctx{tx = tx, params = params})
				value, eval_err := eval_expr(&ctx, stmt.restart_value)
				if eval_err.kind != .None do return {}, eval_err
				start, _ = value_to_i64(value)
			}
			if err := pg_sequence_restart(tx, stmt.name, start, stmt.restart_value != nil); err.kind != .None do return {}, err
		}
	case .Drop_Sequence:
		for name in stmt.names {
			if err := pg_sequence_drop(tx, name, stmt.if_exists); err.kind != .None do return {}, err
		}
	case .Drop_Type:
		for name in stmt.names {
			if err := pg_type_drop(tx, name, stmt.if_exists); err.kind != .None do return {}, err
		}
	case .Comment:
		ctx := eval_context(Eval_Ctx{tx = tx, params = params})
		text, eval_err := eval_expr(&ctx, stmt.comment)
		if eval_err.kind != .None do return {}, eval_err
		if tx_table_probe(tx, stmt.name) == nil {
			_, is_view := view_sql(tx, stmt.name)
			_, is_sequence := pg_sequence_find(tx, stmt.name)
			if !is_view && !is_sequence && len(stmt.column) == 0 {
				return {}, errf(.Table_Not_Found, "relation \"%s\" does not exist", stmt.name)
			}
		}
		if err := pg_comment_set(tx, stmt.name, stmt.column, text); err.kind != .None do return {}, err
	case .Prepare, .Execute, .Deallocate:
		return pg_prepared_run(tx, stmt, params)
	}
	return ack, ERROR_NONE
}

// tx_restart_identity starts a table's own counter over, for TRUNCATE ...
// RESTART IDENTITY: what SQLite does when its sqlite_sequence row is set to 0.
tx_restart_identity :: proc(tx: ^Tx, table: string) -> Error {
	counted := tx_table_probe(tx, table)
	if counted == nil || counted.schema.auto_increment_column < 0 do return ERROR_NONE
	return pg_quiet_run(tx, "UPDATE sqlite_sequence SET seq = 0 WHERE name = ?", []Value{value_string(counted.schema.name)})
}

// pg_source_writes says a query's text calls nextval or setval, which write
// a sequence: such a SELECT needs a write transaction. A mention in a string
// or a name errs on the side of the write, which is only slower.
pg_source_writes :: proc(source: string) -> bool {
	for i := 0; i + 6 <= len(source); i += 1 {
		c := source[i] | 0x20
		if c != 'n' && c != 's' do continue
		word := c == 'n' ? "nextval" : "setval"
		if i + len(word) > len(source) do continue
		matched := true
		for j in 0 ..< len(word) {
			if source[i + j] | 0x20 != word[j] {
				matched = false
				break
			}
		}
		if matched do return true
	}
	return false
}

// --- PREPARE and EXECUTE ---------------------------------------------------------

// The statements PREPARE keeps are the session's, by name: their text, kept
// with the session's variables under a prefix no SET can write.
PG_PREPARED_PREFIX :: "pg_prepared."

@(private)
pg_prepared_key :: proc(name: string) -> string {
	return strings.concatenate({PG_PREPARED_PREFIX, strings.to_lower(name, context.temp_allocator)}, context.temp_allocator)
}

// pg_prepared_forget drops what SQL's PREPARE kept under `name`, or every one
// for an empty name, and says whether there was one.
pg_prepared_forget :: proc(session: ^Session, name: string) -> bool {
	context.allocator = session.store.alloc
	if len(name) == 0 {
		names := session_variable_names(session, context.temp_allocator)
		for kept in names do if strings.has_prefix(kept, PG_PREPARED_PREFIX) do session_unset_variable(session, kept)
		return true
	}
	key := pg_prepared_key(name)
	if _, exists := session.variables[key]; !exists do return false
	session_unset_variable(session, key)
	return true
}

// pg_prepared_run answers PREPARE, EXECUTE and DEALLOCATE. EXECUTE runs the
// kept text in the statement's transaction, its arguments bound to $1, $2, ...
pg_prepared_run :: proc(tx: ^Tx, stmt: Pg_Utility_Stmt, params: []Value) -> (Sql_Result, Error) {
	session := tx_session(tx)
	ack := Sql_Result{kind = .Ack, commit_seq = tx.store.commit_seq}
	switch stmt.kind {
	case .Prepare:
		key := pg_prepared_key(stmt.name)
		if _, exists := session.variables[key]; exists do return {}, errf(.Invalid_Argument, "prepared statement \"%s\" already exists", stmt.name)
		context.allocator = tx.store.alloc
		if err := session_set_variable(session, key, value_string(stmt.text)); err.kind != .None do return {}, err
		return ack, ERROR_NONE
	case .Deallocate:
		if !pg_prepared_forget(session, stmt.name) && len(stmt.name) > 0 {
			return {}, errf(.Invalid_Argument, "prepared statement \"%s\" does not exist", stmt.name)
		}
		return ack, ERROR_NONE
	case .Execute:
		kept, exists := session.variables[pg_prepared_key(stmt.name)]
		if !exists || kept.kind != .String do return {}, errf(.Invalid_Argument, "prepared statement \"%s\" does not exist", stmt.name)
		ctx := eval_context(Eval_Ctx{tx = tx, params = params})
		args := make([]Value, len(stmt.args), tx.alloc)
		for arg, i in stmt.args {
			value, eval_err := eval_expr(&ctx, arg)
			if eval_err.kind != .None do return {}, eval_err
			args[i] = value_clone(value, tx.alloc)
		}
		text := strings.clone(kept.s, tx.alloc)
		return sql_execute_in_tx_params(tx, text, args)
	case .Create_Sequence, .Alter_Sequence, .Drop_Sequence, .Comment, .Drop_Type, .Pg_Object:
	}
	return ack, ERROR_NONE
}

// --- enums ------------------------------------------------------------------------

// An enum is a named text type (the type table holds it) whose labels are
// rows of _pg_enum, in their order.
PG_ENUM_TABLE :: "_pg_enum"

pg_enum_create :: proc(tx: ^Tx, name: string, labels: []string) -> Error {
	if tx_table_probe(tx, PG_ENUM_TABLE) == nil {
		create_err := pg_quiet_run(tx, "CREATE TABLE _pg_enum (type TEXT NOT NULL, label TEXT NOT NULL, sort INTEGER NOT NULL, PRIMARY KEY (type, label))", nil)
		if create_err.kind != .None do return create_err
	}
	for label, i in labels {
		for other in labels[:i] {
			if other == label do return errf(.Invalid_Argument, "enum label \"%s\" used more than once", label)
		}
		if err := pg_quiet_run(tx, "INSERT INTO _pg_enum VALUES (?, ?, ?)", []Value{value_string(name), value_string(label), value_int(i64(i + 1))}); err.kind != .None {
			return err
		}
	}
	return ERROR_NONE
}

Pg_Enum :: struct {
	name:   string,
	labels: [dynamic]string,
}

// pg_enums reads every enum the transaction sees, labels in order.
pg_enums :: proc(tx: ^Tx) -> []Pg_Enum {
	if tx_table_probe(tx, PG_ENUM_TABLE) == nil do return nil
	rows := make([dynamic]Row, context.temp_allocator)
	if collect_err := tx_collect(tx, PG_ENUM_TABLE, &rows); collect_err.kind != .None {
		error_drop(collect_err)
		return nil
	}
	slice.sort_by(rows[:], proc(a, b: Row) -> bool {
		if a.values[0].s != b.values[0].s do return a.values[0].s < b.values[0].s
		return a.values[2].i < b.values[2].i
	})
	out := make([dynamic]Pg_Enum, 0, 2, context.temp_allocator)
	for row in rows {
		if len(out) == 0 || out[len(out) - 1].name != row.values[0].s {
			append(&out, Pg_Enum{name = row.values[0].s, labels = make([dynamic]string, 0, 4, context.temp_allocator)})
		}
		append(&out[len(out) - 1].labels, row.values[1].s)
	}
	return out[:]
}

// pg_enum_check refuses a value that is not one of its enum's labels; a type
// that is not an enum takes any value of its base.
pg_enum_check :: proc(tx: ^Tx, type_name: string, value: Value) -> Error {
	if value.kind == .Null || tx_table_probe(tx, PG_ENUM_TABLE) == nil do return ERROR_NONE
	for e in pg_enums(tx) {
		if !strings.equal_fold(e.name, type_name) do continue
		text := value.kind == .String ? value.s : value_to_text(value)
		for label in e.labels do if label == text do return ERROR_NONE
		return errf(.Invalid_Argument, "invalid input value for enum %s: \"%s\"", e.name, text)
	}
	return ERROR_NONE
}

// pg_type_drop removes a type CREATE TYPE made, and an enum's labels with it.
// A column declared with it keeps it: the drop is refused, as PostgreSQL
// refuses it without CASCADE (which would drop the columns).
pg_type_drop :: proc(tx: ^Tx, name: string, if_exists: bool) -> Error {
	found := false
	if tx_table_probe(tx, "_type") != nil {
		existing, query_err := sql_execute_in_tx_params(tx, "SELECT 1 FROM _type WHERE name = ?", []Value{value_string(name)})
		if query_err.kind != .None do return query_err
		found = len(existing.rows) > 0
		sql_result_destroy(&existing)
	}
	if !found {
		if if_exists do return ERROR_NONE
		return errf(.Invalid_Argument, "type \"%s\" does not exist", name)
	}
	for table_name in tx_table_names(tx, context.temp_allocator) {
		table := tx_table_probe(tx, table_name)
		if table == nil do continue
		for column in table.schema.columns {
			if strings.equal_fold(column.named_type, name) {
				return errf(.Invalid_Argument, "cannot drop type %s because column %s of table %s uses it", name, column.name, table_name)
			}
		}
	}
	if err := pg_quiet_run(tx, "DELETE FROM _type WHERE name = ?", []Value{value_string(name)}); err.kind != .None do return err
	if tx_table_probe(tx, PG_ENUM_TABLE) != nil {
		if err := pg_quiet_run(tx, "DELETE FROM _pg_enum WHERE type = ?", []Value{value_string(name)}); err.kind != .None do return err
	}
	return ERROR_NONE
}

// pg_enum_cast_check is a cast to a type no builtin names: it is an enum the
// catalog holds, and the value one of its labels, or the cast fails as
// PostgreSQL's does.
pg_enum_cast_check :: proc(tx: ^Tx, type_name: string, value: Value) -> Error {
	if tx != nil {
		for e in pg_enums(tx) {
			if strings.equal_fold(e.name, type_name) do return pg_enum_check(tx, e.name, value)
		}
	}
	return errf(.Invalid_Type, "type \"%s\" does not exist", type_name)
}

PG_ENUM_OID_BASE :: u32(0x6000_0000)

pg_enum_oid :: proc(name: string) -> u32 {
	lowered := strings.to_lower(name, context.temp_allocator)
	return PG_ENUM_OID_BASE | (hash.fnv32a(transmute([]u8)lowered) & 0x0FFF_FFFF)
}

// pg_counters_keep keeps, past a rollback, the values a PostgreSQL
// connection's transaction took from its tables' counters: a SERIAL key that
// gave 1 to a rolled-back insert gives 2 next, as a sequence does (DE-113).
// The writer is still held, which is what guards the counters.
pg_counters_keep :: proc(tx: ^Tx) {
	for name, writes in tx.state.writes {
		table := tx.store.tables[name] or_else nil
		if table == nil || table.schema.auto_increment_column == NO_COLUMN do continue
		if writes.next_sequence <= table.next_sequence do continue
		table.next_sequence = writes.next_sequence
		pg_counter_floor_set(tx.store, name, table.next_sequence)
		tx.sequences_advanced = true
	}
}

// pg_counter_floor_set remembers a table counter's lowest next value, for
// pg_sequences_settle to write down.
@(private)
pg_counter_floor_set :: proc(store: ^Store, table: string, next: i64) {
	pg_sequence_given_set(store, strings.concatenate({PG_COUNTER_PREFIX, table}, context.temp_allocator), Sequence_Given{last = next, called = false})
}

// PG_COUNTER_PREFIX names, in sequences_given and `_pg_sequence`, the floor of
// a table's own counter: no sequence has a name that starts with a space.
PG_COUNTER_PREFIX :: " counter "

// pg_sequences_settle writes down, after a rollback, what the sequences and
// counters gave: a sequence's row as nextval left it, and a table counter's
// floor as a row of its own, so a process started again does not give a value
// twice. It is its own small transaction, as PostgreSQL logs a sequence apart
// from the transaction that moved it.
pg_sequences_settle :: proc(store: ^Store) {
	given := make([dynamic]struct {
		name: string,
		value: Sequence_Given,
	}, 0, 4, context.temp_allocator)
	sync.mutex_lock(&store.sequences_mutex)
	for name, value in store.sequences_given do append(&given, struct {
		name: string,
		value: Sequence_Given,
	}{strings.clone(name, context.temp_allocator), value})
	sync.mutex_unlock(&store.sequences_mutex)
	if len(given) == 0 do return
	tx := tx_begin_write(store)
	if tx == nil do return
	catalog_scope()
	ok := true
	for g in given {
		if strings.has_prefix(g.name, PG_COUNTER_PREFIX) {
			if tx_table_probe(tx, PG_SEQUENCE_TABLE) == nil do continue
			pg_quiet_run(tx, "DELETE FROM _pg_sequence WHERE name = ?", []Value{value_string(g.name)})
			if err := pg_quiet_run(tx, "INSERT INTO _pg_sequence (name, last, step, start, min_value, max_value, called, cycle, owner) VALUES (?, ?, 1, 1, 1, 9223372036854775807, 0, 0, '')", []Value{value_string(g.name), value_int(g.value.last)}); err.kind != .None {
				error_free(&err)
				ok = false
			}
			continue
		}
		if err := pg_quiet_run(tx, "UPDATE _pg_sequence SET last = ?, called = ? WHERE name = ? AND (last < ? OR called = 0)", []Value{value_int(g.value.last), value_int(g.value.called ? 1 : 0), value_string(g.name), value_int(g.value.last)}); err.kind != .None {
			error_free(&err)
			ok = false
		}
	}
	if !ok {
		tx_rollback(tx)
		return
	}
	if err := tx_commit(tx); err.kind != .None do error_free(&err)
}

// pg_counter_floor is the lowest value a table's counter may give next, as a
// rollback left it; read from `_pg_sequence` once per process.
pg_counter_floor :: proc(tx: ^Tx, table: string) -> (i64, bool) {
	store := tx.store
	key := strings.to_lower(strings.concatenate({PG_COUNTER_PREFIX, table}, context.temp_allocator), context.temp_allocator)
	sync.mutex_lock(&store.sequences_mutex)
	loaded := store.counter_floors_read
	store.counter_floors_read = true
	sync.mutex_unlock(&store.sequences_mutex)
	if !loaded {
		for s in pg_counter_rows(tx) do pg_sequence_given_set(store, s.name, Sequence_Given{last = s.last})
	}
	sync.mutex_lock(&store.sequences_mutex)
	defer sync.mutex_unlock(&store.sequences_mutex)
	given, has := store.sequences_given[key]
	return given.last, has
}

// pg_counter_rows reads the counters' floors `_pg_sequence` keeps.
@(private)
pg_counter_rows :: proc(tx: ^Tx) -> []Pg_Sequence {
	if tx_table_probe(tx, PG_SEQUENCE_TABLE) == nil do return nil
	rows := make([dynamic]Row, context.temp_allocator)
	if collect_err := tx_collect(tx, PG_SEQUENCE_TABLE, &rows); collect_err.kind != .None {
		error_drop(collect_err)
		return nil
	}
	out := make([dynamic]Pg_Sequence, 0, 2, context.temp_allocator)
	for row in rows {
		if len(row.values) < 2 || row.values[0].kind != .String || !strings.has_prefix(row.values[0].s, PG_COUNTER_PREFIX) do continue
		last, _ := value_to_i64(row.values[1])
		append(&out, Pg_Sequence{name = strings.clone(row.values[0].s, context.temp_allocator), last = last})
	}
	return out[:]
}
