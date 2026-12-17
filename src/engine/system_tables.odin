package engine

import "core:mem"
import "core:strings"

// System tables expose the catalog as ordinary queryable data. They are built
// per statement from the live schema and are not stored or logged.
SYSTEM_TABLES :: []string {
	"_tables",
	"_columns",
	"_indexes",
}

// ENGINE_TABLES are the catalogs the engine keeps for itself as tables.
ENGINE_TABLES :: [?]string {
	ATTACH_TABLE, CLIENT_TABLE, EXTENSION_TABLE, GRANT_TABLE, HEADER_TABLE, META_TABLE, OWNER_TABLE,
	PG_COMMENT_TABLE, PG_ENUM_TABLE, PG_OBJECT_TABLE, PG_SEQUENCE_TABLE, POLICY_TABLE, REDUCER_TABLE, REQUEST_TABLE,
	ROLE_TABLE, SCHEDULE_TABLE, SEQUENCE_TABLE, SQL_TEXT_TABLE, TOKEN_TABLE, TRIGGER_TABLE, TYPE_TABLE,
	VAR_TABLE, VIEW_TABLE, VIRTUAL_TABLE,
}

// engine_table reports a table the engine keeps for itself: one of its
// catalogs (ENGINE_TABLES, SYSTEM_TABLES), a full-text index's own tables
// (`_fts_`) or a statement's scratch table (`_union_`). Every other name is
// the user's, whatever it starts with. The test was "starts with `_`": a
// user's table named so (Entity Framework's `__EFMigrationsHistory`) was left
// out of sqlite_master, out of the .sqlite file the facade writes, and out of
// changes(), and Entity Framework's migration lock waited forever (DE-115).
engine_table :: proc(name: string) -> bool {
	if len(name) == 0 || name[0] != '_' do return false
	for prefix in ([]string{"_fts_", "_union_"}) {
		if len(name) > len(prefix) && strings.equal_fold(name[:len(prefix)], prefix) do return true
	}
	for internal in ENGINE_TABLES {
		if strings.equal_fold(name, internal) do return true
	}
	for system in SYSTEM_TABLES {
		if strings.equal_fold(name, system) do return true
	}
	return false
}

// pg_catalog_table maps a PostgreSQL schema-qualified name onto this engine:
// `public.t` is `t`, and `pg_catalog.pg_class` or `information_schema.tables`
// is one of the catalog relations pg_catalog.odin projects from the live
// schema. A schema it does not know is left alone, so `ATTACH … AS s` keeps
// working.
pg_catalog_table :: proc(schema, name: string) -> (string, bool) {
	if strings.equal_fold(schema, "public") || strings.equal_fold(schema, "main") {
		// `main` is SQLite's name for the database itself.
		return name, true
	}
	return pg_relation_name(schema, name)
}

is_system_table :: proc(name: string) -> bool {
	for candidate in SYSTEM_TABLES {
		if strings.equal_fold(name, candidate) do return true
	}
	return false
}

// system_table_schema is the schema the executor resolves columns against.
system_table_schema :: proc(name: string, alloc: mem.Allocator) -> Table_Schema {
	text := Column_Type{kind = .String, width = 8}
	boolean := Column_Type{kind = .Bool, width = 1}
	schema := Table_Schema{name = name}
	switch {
	case strings.equal_fold(name, "_tables"):
		schema.columns = make([]Column, 1, alloc)
		schema.columns[0] = Column{name = "name", type = text}
	case strings.equal_fold(name, "_columns"):
		schema.columns = make([]Column, 7, alloc)
		schema.columns[0] = Column{name = "table", type = text}
		schema.columns[1] = Column{name = "name", type = text}
		schema.columns[2] = Column{name = "type", type = text}
		schema.columns[3] = Column{name = "not_null", type = boolean}
		schema.columns[4] = Column{name = "unique", type = boolean}
		schema.columns[5] = Column{name = "default", type = text}
		schema.columns[6] = Column{name = "named", type = text}
	case:
		schema.columns = make([]Column, 4, alloc)
		schema.columns[0] = Column{name = "table", type = text}
		schema.columns[1] = Column{name = "name", type = text}
		schema.columns[2] = Column{name = "columns", type = text}
		schema.columns[3] = Column{name = "unique", type = boolean}
	}
	return schema
}

// system_table_rows materializes the catalog for one system table, in
// table-name order and then column/index order.
system_table_rows :: proc(tx: ^Tx, name: string, alloc: mem.Allocator) -> [dynamic]Row {
	out := make([dynamic]Row, 0, 8, alloc)
	names := store_table_names(tx.store, context.allocator)
	defer delete(names)
	next_id := u64(1)
	for table_name in names {
		if engine_table(table_name) do continue
		table, exists := tx.store.tables[table_name]
		if !exists do continue
		switch {
		case strings.equal_fold(name, "_tables"):
			values := make([]Value, 1, alloc)
			values[0] = value_string(strings.clone(table_name, alloc))
			append(&out, Row{id = Row_Id(next_id), values = values})
			next_id += 1
		case strings.equal_fold(name, "_columns"):
			for column in table.schema.columns {
				values := make([]Value, 7, alloc)
				values[0] = value_string(strings.clone(table_name, alloc))
				values[1] = value_string(strings.clone(column.name, alloc))
				values[2] = value_string(strings.clone(column_type_name(column.type), alloc))
				values[3] = value_bool(column.not_null)
				values[4] = value_bool(column.unique)
				if column.has_default {
					values[5] = value_string(value_format(column.default_value, alloc))
				} else {
					values[5] = value_string("")
				}
				values[6] = value_string(strings.clone(column.named_type, alloc))
				append(&out, Row{id = Row_Id(next_id), values = values})
				next_id += 1
			}
		case:
			for index in table.schema.indexes {
				values := make([]Value, 4, alloc)
				values[0] = value_string(strings.clone(table_name, alloc))
				values[1] = value_string(strings.clone(index.name, alloc))
				values[2] = value_string(index_parts_text(table, index, alloc))
				values[3] = value_bool(index.unique)
				append(&out, Row{id = Row_Id(next_id), values = values})
				next_id += 1
			}
		}
	}
	return out
}
