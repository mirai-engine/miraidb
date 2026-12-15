package engine

import "core:mem"
import "core:strings"

// Foreign key enforcement. Every change goes through tx_insert, tx_update and
// tx_delete, so checking here covers SQL, modules and any other caller. Replay
// applies committed operations directly and does not re-check them.

FK_MAX_DEPTH :: 16

@(private)
Fk_Child :: struct {
	table: ^Table,
	fk:    Foreign_Key,
}

// fk_parent_exists reports whether the parent table has a row whose referenced
// columns equal the child's key.
@(private)
fk_parent_exists :: proc(tx: ^Tx, fk: Foreign_Key, child_values: []Value) -> (bool, Error) {
	if found, known := fk_parent_by_key(tx, fk, child_values); known do return found, ERROR_NONE
	rows := make([dynamic]Row)
	defer delete(rows)
	if collect_err := tx_collect(tx, fk.ref_table, &rows); collect_err.kind != .None {
		return false, collect_err
	}
	for row in rows {
		matches := true
		for ref_column, i in fk.ref_columns {
			if !value_equal(row.values[ref_column], child_values[fk.columns[i]]) {
				matches = false
				break
			}
		}
		if matches do return true, ERROR_NONE
	}
	return false, ERROR_NONE
}

// fk_parent_by_key answers fk_parent_exists from a unique index over exactly
// the referenced columns (a primary key has one), instead of reading every
// parent row: an insert under a key was a scan of the parent, so loading a
// table that references itself was quadratic (DE-32). It answers only where
// the key compares as the scan does (no collation, no expression or partial
// index, no index this transaction made); `known` is false otherwise.
@(private)
fk_parent_by_key :: proc(tx: ^Tx, fk: Foreign_Key, child_values: []Value) -> (found: bool, known: bool) {
	parent := tx_table_probe(tx, fk.ref_table)
	if parent == nil || len(tx.state.index_ops) > 0 do return false, false
	for ref in fk.ref_columns {
		if ref < 0 || ref >= len(parent.schema.columns) do return false, false
		collation := parent.schema.columns[ref].collation
		if len(collation) > 0 && !strings.equal_fold(collation, "binary") do return false, false
	}
	name := parent.schema.name
	index_loop: for index, i in parent.indexes {
		if !index.unique || !index_is_plain(index.schema) || len(index.schema.columns) != len(fk.ref_columns) do continue
		for column in index.schema.columns {
			named := false
			for ref in fk.ref_columns do named ||= ref == column
			if !named do continue index_loop
		}
		if index_host_collated(tx.store, parent, i) do return false, false
		values := make([]Value, len(parent.schema.columns), context.temp_allocator)
		for ref, k in fk.ref_columns do values[ref] = child_values[fk.columns[k]]
		writes := tx.state.writes[name] or_else nil
		if writes != nil {
			if _, taken := staged_holder(writes, staged_key(tx, parent, i, values)); taken do return true, true
		}
		committed := tx_unique_committed(tx, name)
		if committed == nil || (writes != nil && writes.truncated) do return false, true
		return tx_committed_key_taken(tx, committed, i, values, Row_Id(max(u64)), writes), true
	}
	return false, false
}

// fk_check_child verifies that every foreign key of a row being written has a
// parent. A key with a NULL component is not enforced, which is the SQL rule.
fk_check_child :: proc(tx: ^Tx, table: ^Table, values: []Value) -> Error {
	if tx_session(tx).foreign_keys_off do return ERROR_NONE
	for fk in table.schema.foreign_keys {
		if mismatch_err := fk_mismatch(tx, table.schema.name, fk); mismatch_err.kind != .None do return mismatch_err
		if fk.deferred || tx_session(tx).defer_foreign_keys {
			// Checked when the transaction commits (fk_check_deferred).
			fk_defer(tx, table.schema.name)
			continue
		}
		has_null := false
		for column in fk.columns {
			if values[column].kind == .Null do has_null = true
		}
		if has_null do continue
		found, check_err := fk_parent_exists(tx, fk, values)
		if check_err.kind != .None do return check_err
		if !found do return errf(.Foreign_Key_Violation, "FOREIGN KEY constraint failed")
	}
	return ERROR_NONE
}

// fk_defer notes a child table whose deferred keys the commit has to verify.
@(private)
fk_defer :: proc(tx: ^Tx, child: string) {
	if tx.deferred_fks == nil do tx.deferred_fks = make(map[string]bool, 4, tx.alloc)
	if child in tx.deferred_fks do return
	tx.deferred_fks[strings.clone(child, tx.alloc)] = true
}

// fk_check_deferred verifies, at COMMIT, every deferred foreign key of the tables
// the transaction touched: each row whose key has no NULL must have its parent
// now. It reads the whole child table, so a deferred key costs its table's rows
// once per committing transaction that touched it.
fk_check_deferred :: proc(tx: ^Tx) -> Error {
	for name in tx.deferred_fks {
		table := tx_table_probe(tx, name)
		if table == nil do continue
		rows := make([dynamic]Row)
		defer delete(rows)
		if collect_err := tx_collect(tx, name, &rows); collect_err.kind != .None do return collect_err
		every := tx_session(tx).defer_foreign_keys
		for fk in table.schema.foreign_keys {
			if !fk.deferred && !every do continue
			for row in rows {
				has_null := false
				for column in fk.columns do if row.values[column].kind == .Null do has_null = true
				if has_null do continue
				found, check_err := fk_parent_exists(tx, fk, row.values)
				if check_err.kind != .None do return check_err
				if !found do return errf(.Foreign_Key_Violation, "FOREIGN KEY constraint failed")
			}
		}
	}
	return ERROR_NONE
}

// fk_referencing lists the foreign keys of other tables that point at `parent`.
@(private)
fk_referencing :: proc(tx: ^Tx, parent: string, alloc: mem.Allocator) -> []Fk_Child {
	// Every update and delete of a parent asks, and the answer walked every
	// table of the store: the transaction remembers it for the catalog it read
	// it at, as it remembers the triggers (phase 2). A transaction that changed
	// the catalog asks again each time.
	generation, holds := tx_catalog_generation(tx)
	if holds {
		for memo in tx.fk_memo {
			if memo.generation == generation && memo.parent == parent do return memo.children
		}
	}
	children := fk_referencing_walk(tx, parent, holds ? tx.alloc : alloc)
	if holds && len(tx.fk_memo) < FK_MEMO_SIZE {
		if tx.fk_memo == nil do tx.fk_memo = make([dynamic]Fk_Memo, 0, 4, tx.alloc)
		append(&tx.fk_memo, Fk_Memo{parent = strings.clone(parent, tx.alloc), generation = generation, children = children})
	}
	return children
}

FK_MEMO_SIZE :: 16

// Fk_Memo is one answer of fk_referencing a transaction keeps.
Fk_Memo :: struct {
	parent:     string,
	generation: u64,
	children:   []Fk_Child,
}

@(private)
fk_referencing_walk :: proc(tx: ^Tx, parent: string, alloc: mem.Allocator) -> []Fk_Child {
	out := make([dynamic]Fk_Child, 0, 4, alloc)
	for name, table in tx.store.tables {
		if tx.state.dropped[name] do continue
		for fk in table.schema.foreign_keys {
			if !strings.equal_fold(fk.ref_table, parent) do continue
			append(&out, Fk_Child{table = table, fk = fk})
		}
	}
	for _, table in tx.state.created {
		for fk in table.schema.foreign_keys {
			if !strings.equal_fold(fk.ref_table, parent) do continue
			append(&out, Fk_Child{table = table, fk = fk})
		}
	}
	return out[:]
}

// fk_children_matching returns the rows of `child` whose key equals `values`.
@(private)
fk_children_matching :: proc(
	tx: ^Tx,
	child: Fk_Child,
	values: []Value,
	out: ^[dynamic]Row,
) -> Error {
	rows := make([dynamic]Row)
	defer delete(rows)
	if collect_err := tx_collect(tx, child.table.schema.name, &rows); collect_err.kind != .None {
		return collect_err
	}
	for row in rows {
		matches := true
		for ref_column, i in child.fk.ref_columns {
			if !value_equal(row.values[child.fk.columns[i]], values[ref_column]) {
				matches = false
				break
			}
		}
		if matches do append(out, row)
	}
	return ERROR_NONE
}

// fk_parent_delete applies ON DELETE of every foreign key that references the
// row being removed. It runs before the delete is staged, so a cascade sees the
// children and a restrict fails the statement.
fk_parent_delete :: proc(
	tx: ^Tx,
	table_name: string,
	values: []Value,
	depth: int = 0,
) -> Error {
	if depth > FK_MAX_DEPTH {
		return errf(.Invalid_Argument, "foreign key cascade is deeper than %d", FK_MAX_DEPTH)
	}
	if tx_session(tx).foreign_keys_off do return ERROR_NONE
	referencing := fk_referencing(tx, table_name, tx.alloc)
	for child in referencing {
		if mismatch_err := fk_mismatch(tx, child.table.schema.name, child.fk); mismatch_err.kind != .None do return mismatch_err
		rows := make([dynamic]Row)
		if match_err := fk_children_matching(tx, child, values, &rows); match_err.kind != .None {
			delete(rows)
			return match_err
		}
		if len(rows) == 0 {
			delete(rows)
			continue
		}
		if fk_action_blocks(child.fk.on_delete) && (child.fk.deferred || tx_session(tx).defer_foreign_keys) {
			// The children may get a new parent before COMMIT; the commit decides.
			fk_defer(tx, child.table.schema.name)
			delete(rows)
			continue
		}
		if fk_action_blocks(child.fk.on_delete) {
			delete(rows)
			return errf(.Foreign_Key_Violation, "FOREIGN KEY constraint failed")
		}
		if child.fk.on_delete == .Set_Null || child.fk.on_delete == .Set_Default {
			set_err := fk_set_children(tx, child, rows[:], child.fk.on_delete, values)
			delete(rows)
			if set_err.kind != .None do return set_err
			continue
		}
		for row in rows {
			if cascade_err := fk_parent_delete(tx, child.table.schema.name, row.values, depth + 1); cascade_err.kind != .None {
				delete(rows)
				return cascade_err
			}
			if delete_err := tx_delete(tx, child.table.schema.name, row.id); delete_err.kind != .None {
				delete(rows)
				return delete_err
			}
		}
		delete(rows)
	}
	return ERROR_NONE
}

// fk_parent_update applies ON UPDATE when a key a child points at changes.
fk_parent_update :: proc(
	tx: ^Tx,
	table_name: string,
	old_values: []Value,
	new_values: []Value,
	depth: int = 0,
) -> Error {
	if depth > FK_MAX_DEPTH do return errf(.Invalid_Argument, "foreign key cascade is too deep")
	if tx_session(tx).foreign_keys_off do return ERROR_NONE
	referencing := fk_referencing(tx, table_name, tx.alloc)
	for child in referencing {
		if mismatch_err := fk_mismatch(tx, child.table.schema.name, child.fk); mismatch_err.kind != .None do return mismatch_err
		changed := false
		for ref_column in child.fk.ref_columns {
			if !value_equal(old_values[ref_column], new_values[ref_column]) {
				changed = true
				break
			}
		}
		if !changed do continue
		rows := make([dynamic]Row)
		if match_err := fk_children_matching(tx, child, old_values, &rows); match_err.kind != .None {
			delete(rows)
			return match_err
		}
		if len(rows) == 0 {
			delete(rows)
			continue
		}
		if fk_action_blocks(child.fk.on_update) && (child.fk.deferred || tx_session(tx).defer_foreign_keys) {
			fk_defer(tx, child.table.schema.name)
			delete(rows)
			continue
		}
		if fk_action_blocks(child.fk.on_update) {
			delete(rows)
			return errf(.Foreign_Key_Violation, "FOREIGN KEY constraint failed")
		}
		if child.fk.on_update == .Set_Null || child.fk.on_update == .Set_Default {
			set_err := fk_set_children(tx, child, rows[:], child.fk.on_update, old_values)
			delete(rows)
			if set_err.kind != .None do return set_err
			continue
		}
		for row in rows {
			child_values := make([]Value, len(row.values), tx.alloc)
			copy(child_values, row.values)
			for ref_column, i in child.fk.ref_columns {
				child_values[child.fk.columns[i]] = new_values[ref_column]
			}
			// The cascade writes the child's key columns, as SQLite's own UPDATE
			// of the child does.
			saved_set := tx.update_set
			fk_columns := make([]string, len(child.fk.columns), tx.alloc)
			for position, i in child.fk.columns do fk_columns[i] = child.table.schema.columns[position].name
			tx.update_set = fk_columns
			update_err := tx_update(tx, child.table.schema.name, row.id, child_values)
			tx.update_set = saved_set
			if update_err.kind != .None {
				delete(rows)
				return update_err
			}
		}
		delete(rows)
	}
	return ERROR_NONE
}

// fk_mismatch is the error a key that names no unique key of its parent gets
// when it is enforced, in SQLite's words; SQLite declares such a key and
// refuses every write it would have to check.
@(private)
fk_mismatch :: proc(tx: ^Tx, child: string, fk: Foreign_Key) -> Error {
	parent := tx_table_probe(tx, fk.ref_table)
	if parent == nil do return errf(.Invalid_Argument, "no such table: main.%s", fk.ref_table)
	if schema_columns_unique(&parent.schema, fk.ref_columns) do return ERROR_NONE
	return errf(.Invalid_Argument, "foreign key mismatch - \"%s\" referencing \"%s\"", child, fk.ref_table)
}

// fk_set_children is ON DELETE / ON UPDATE SET NULL and SET DEFAULT: each
// child row's key columns become NULL, or their defaults, and the row is
// written back as an UPDATE of those columns would write it (a SET DEFAULT
// that names no parent fails the key, as in SQLite).
@(private)
fk_set_children :: proc(tx: ^Tx, child: Fk_Child, rows: []Row, action: Foreign_Key_Action, gone: []Value) -> Error {
	schema := &child.table.schema
	fk_columns := make([]string, len(child.fk.columns), tx.alloc)
	for position, i in child.fk.columns do fk_columns[i] = schema.columns[position].name
	for row in rows {
		values := make([]Value, len(row.values), tx.alloc)
		copy(values, row.values)
		// A default that is the key going away names no parent: the parent
		// row is still there while its children are written.
		names_gone := action == .Set_Default
		for position, i in child.fk.columns {
			column := schema.columns[position]
			values[position] = value_null()
			if action == .Set_Default && column.has_default do values[position] = column.default_value
			if values[position].kind == .Null || !value_equal(values[position], gone[child.fk.ref_columns[i]]) do names_gone = false
		}
		if names_gone && !tx_session(tx).foreign_keys_off {
			return errf(.Foreign_Key_Violation, "FOREIGN KEY constraint failed")
		}
		saved_set := tx.update_set
		tx.update_set = fk_columns
		update_err := tx_update(tx, schema.name, row.id, values)
		tx.update_set = saved_set
		if update_err.kind != .None do return update_err
	}
	return ERROR_NONE
}
