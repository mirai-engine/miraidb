package engine

import "core:fmt"
import "core:mem"
import "core:strings"

// export_sql renders every user table as INSERT statements, in table-name
// order and row order. Text is quoted and escaped; other kinds use the same
// textual form the engine prints, which parses back as SQL.
export_sql :: proc(host: ^Host, alloc: mem.Allocator) -> string {
	// Only the order is needed: the names stay the catalog's.
	names := make([dynamic]string, 0, len(host.store.tables), context.temp_allocator)
	for name in host.store.tables {
		if len(name) > 0 && name[0] == '_' do continue
		append(&names, name)
	}
	slice_sort_strings(names[:])
	builder := strings.builder_make(alloc)
	for name in names {
		// The name is quoted where it needs it, as SQLite's .dump writes it:
		// "my t" was left out of the dump in silence and a table named order
		// came out as INSERT INTO order (AUDIT-16 SQL-7).
		spelled := strings.builder_make(context.temp_allocator)
		sqlite_ident_put(&spelled, name)
		quoted := strings.to_string(spelled)
		result, select_err := sql_execute(host.store, fmt.tprintf("SELECT * FROM %s", quoted))
		if select_err.kind != .None do continue
		for row in result.rows {
			fmt.sbprintf(&builder, "INSERT INTO %s VALUES (", quoted)
			for v, i in row {
				if i > 0 do fmt.sbprint(&builder, ", ")
				fmt.sbprint(&builder, value_sql_literal(v))
			}
			fmt.sbprint(&builder, ");\n")
		}
		sql_result_destroy(&result)
	}
	return strings.to_string(builder)
}

@(private)
value_sql_literal :: proc(v: Value) -> string {
	#partial switch v.kind {
	case .Null, .Default:
		return "NULL"
	case .String:
		// Written into the export at once: temporary, like the other kinds.
		escaped, _ := strings.replace_all(v.s, "'", "''", context.temp_allocator)
		return fmt.tprintf("'%s'", escaped)
	case:
		return value_format(v, context.temp_allocator)
	}
}
