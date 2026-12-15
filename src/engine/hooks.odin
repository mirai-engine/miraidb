package engine

import "core:strings"

// --- Hooks an embedding layer installs -------------------------------------
//
// The classic embedded API lets a program watch its connection: a callback per
// row a statement changes (sqlite3_update_hook), one that can veto a commit
// (sqlite3_commit_hook) and one when a transaction rolls back
// (sqlite3_rollback_hook). They are the connection's, as in SQLite (A5): the
// engine calls those of the session a transaction runs in, so a hook sees its
// own connection's changes and not another's. The sqlite3_* facade is what
// installs them. With none installed each check is one nil comparison.

Row_Change :: enum u8 {
	Insert,
	Update,
	Delete,
}

// Row_Change_Hook runs after a row of a user table changed, with the database
// (`main`, `temp` or an attached one's name), the table's name and the row's id
// as SQLite names it: the INTEGER PRIMARY KEY when the
// table has one. It runs for rows a trigger changes too, and not for the rows a
// REPLACE removes, nor for the engine's catalog tables, as in SQLite.
Row_Change_Hook :: #type proc(ctx: rawptr, change: Row_Change, database: string, table: string, rowid: i64)

// Row_Event is a row a statement is about to change, as SQLite's preupdate
// hook sees it: the change, the table, the rowid before and after it (as SQLite
// names it: the INTEGER PRIMARY KEY when the table has one) and the values
// before and after it (nil on the side that does not exist), and how deep in
// triggers the change runs (0 for the statement's own rows). `replaced` marks
// the delete of a row an INSERT or UPDATE OR REPLACE removes. Everything in it
// is good until the hook returns.
Row_Event :: struct {
	change:    Row_Change,
	// database is where the table lives, as SQLite's hooks name it: `main`,
	// `temp` for a temporary table, or an attached database's name.
	database:  string,
	table:     string,
	old_rowid: i64,
	new_rowid: i64,
	old:       []Value,
	new:       []Value,
	depth:     int,
	replaced:  bool,
	// without_rowid is a WITHOUT ROWID table: SQLite reports its rowids as 0.
	without_rowid: bool,
}

// Row_Event_Hook runs for each row of a user table a statement changes, after
// its BEFORE triggers and before the row is written and its AFTER triggers run,
// where SQLite runs the preupdate hook: for the rows a trigger changes and the
// rows a REPLACE removes too, and not for the engine's catalog tables (A3.5).
Row_Event_Hook :: #type proc(ctx: rawptr, event: ^Row_Event)

// Commit_Hook runs when a transaction that changed something is about to
// commit; answering true turns the commit into a rollback.
Commit_Hook :: #type proc(ctx: rawptr) -> bool

// Rollback_Hook runs when a transaction is rolled back by ROLLBACK or by a
// vetoed commit. It does not run for a statement that fails on its own, nor
// for a connection that closes with a transaction open, as in SQLite.
Rollback_Hook :: #type proc(ctx: rawptr)

Session_Hooks :: struct {
	row_change:     Row_Change_Hook,
	row_change_ctx: rawptr,
	row_event:      Row_Event_Hook,
	row_event_ctx:  rawptr,
	commit:         Commit_Hook,
	commit_ctx:     rawptr,
	rollback:       Rollback_Hook,
	rollback_ctx:   rawptr,
	// authorizer is asked about every action of a statement while it is
	// prepared (authorize.odin).
	authorizer:     Authorizer,
	authorizer_ctx: rawptr,
}

Collation_Needed_Hook :: #type proc(ctx: rawptr, name: string)

// catalog_table_name reports a table the engine keeps for itself, whose
// changes are not the program's.
@(private)
catalog_table_name :: proc(name: string) -> bool {
	for candidate in ([]string {
		META_TABLE, ATTACH_TABLE, CLIENT_TABLE, EXTENSION_TABLE, VIRTUAL_TABLE, REDUCER_TABLE,
		SCHEDULE_TABLE, REQUEST_TABLE, POLICY_TABLE, ROLE_TABLE, GRANT_TABLE, TYPE_TABLE,
		TOKEN_TABLE, TRIGGER_TABLE, VAR_TABLE, VIEW_TABLE, SQL_TEXT_TABLE, HEADER_TABLE, SEQUENCE_TABLE,
	}) {
		if strings.equal_fold(name, candidate) do return true
	}
	return false
}

// hook_rowid is the id SQLite would report for row `id` of `name` as the
// transaction sees it.
@(private)
hook_rowid :: proc(tx: ^Tx, name: string, id: Row_Id) -> i64 {
	table := tx_table_probe(tx, name)
	if table == nil do return i64(id)
	row, found := tx_get(tx, name, id)
	if !found do return i64(id)
	value, ok := rowid_value(Source{table = table, row = row})
	if !ok do return i64(id)
	return value.i
}

// hook_session is the session whose hooks a transaction reports to: the
// transaction of an attached database reports to the connection that wrote
// through it, as SQLite's hooks see every database of the connection.
hook_session :: #force_inline proc(tx: ^Tx) -> ^Session {
	root := tx
	for root.attach_parent != nil do root = root.attach_parent
	return tx_session(root)
}

// hook_database names the database a changed table lives in.
@(private)
hook_database :: proc(tx: ^Tx, name: string) -> string {
	if len(tx.attach_name) > 0 do return tx.attach_name
	if table := tx_table_probe(tx, name); table != nil && table.schema.ephemeral do return "temp"
	return "main"
}

@(private)
hook_row_change :: proc(tx: ^Tx, change: Row_Change, name: string, rowid: i64) {
	hooks := &hook_session(tx).hooks
	if hooks.row_change == nil || catalog_table_name(name) do return
	// SQLite's update hook is not invoked for a WITHOUT ROWID table.
	if table := tx_table_probe(tx, name); table != nil && table.schema.without_rowid do return
	hooks.row_change(hooks.row_change_ctx, change, hook_database(tx, name), name, rowid)
}

// hook_row_event reports a row about to change to the row event hook: `old`
// and `new` are the row before and after (an empty Row on the side that does
// not exist).
@(private)
hook_row_event :: proc(tx: ^Tx, change: Row_Change, name: string, table: ^Table, old, new: Row, replaced := false) {
	hooks := &hook_session(tx).hooks
	if hooks.row_event == nil || catalog_table_name(name) do return
	event := Row_Event {
		change   = change,
		database = hook_database(tx, name),
		table    = name,
		old      = old.values,
		new      = new.values,
		depth    = tx.trigger_depth,
		replaced = replaced,
		without_rowid = table != nil && table.schema.without_rowid,
	}
	if !event.without_rowid {
		if change != .Insert do event.old_rowid = hook_row_rowid(table, old)
		if change != .Delete do event.new_rowid = hook_row_rowid(table, new)
	}
	hooks.row_event(hooks.row_event_ctx, &event)
}

@(private)
hook_row_rowid :: proc(table: ^Table, row: Row) -> i64 {
	value, ok := rowid_value(Source{table = table, row = row})
	if !ok do return i64(row.id)
	return value.i
}

// session_fire_rollback runs the connection's rollback hook; the embedding
// layer calls it for a ROLLBACK statement.
session_fire_rollback :: proc(session: ^Session) {
	if session == nil || session.hooks.rollback == nil do return
	session.hooks.rollback(session.hooks.rollback_ctx)
}
