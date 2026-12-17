package engine

import "core:fmt"
import "core:hash"
import "core:mem"
import "core:slice"
import "core:strings"

// PostgreSQL's catalog is a projection of the engine's: one walk of the
// schemas a transaction sees (pg_snapshot) gives every relation, column,
// index and constraint an oid, and each catalog relation a driver reads
// (pg_catalog.pg_class, information_schema.columns, ...) is a list of rows
// built from that walk, materialized for the statement like a view, so it
// joins, filters and sorts like any table. sqlite_master is the third
// projection of the same schemas (sqlite_schema.odin).
//
// Oids. A table's is derived from its Table_Id, the dense number the store
// gives each table when it is created (store_apply), so it does not change
// with a rename or an ALTER, and a relation's oid is the same in every
// statement of a process. A table created by the transaction that reads the
// catalog has no id yet: it gets the next ones, in name order. An index's oid
// follows its table's; a view's is a hash of its name.

PG_NAMESPACE_CATALOG :: 11
PG_NAMESPACE_PUBLIC :: 2200
PG_NAMESPACE_INFORMATION :: 13000
PG_ROLE_OID :: 10
PG_DATABASE_OID :: 16384
PG_DATABASE_NAME :: "miraidb"
PG_ROLE_NAME :: "miraidb"
// PG_SERVER_VERSION is the PostgreSQL release this front speaks as: the
// ParameterStatus a client reads on connect, version() and server_version_num
// say the same.
PG_SERVER_VERSION :: "14.0"
PG_SERVER_VERSION_NUM :: "140000"
PG_VERSION_TEXT :: "PostgreSQL " + PG_SERVER_VERSION + " (" + ENGINE_VERSION_TEXT + ")"

// A table's oid leaves room after it for its indexes (the next 254) and its
// sequence (the last); constraints and defaults have their own ranges.
PG_TABLE_OID_BASE :: u32(0x0001_0000)
PG_CONSTRAINT_OID_BASE :: u32(0x2000_0000)
PG_ATTRDEF_OID_BASE :: u32(0x3000_0000)
PG_VIEW_OID_BASE :: u32(0x4000_0000)
PG_SEQUENCE_OID_BASE :: u32(0x5000_0000)

pg_table_oid :: proc(id: u32) -> u32 {
	return PG_TABLE_OID_BASE + id << 8
}

// Pg_Type_Info is one row of pg_type: a type PostgreSQL has, which the
// catalog, format_type and the wire's type oids agree on.
Pg_Type_Info :: struct {
	oid:      u32,
	name:     string,
	length:   i16,
	category: u8,
	array:    u32,
}

PG_TYPES := []Pg_Type_Info {
	{16, "bool", 1, 'B', 1000},
	{17, "bytea", -1, 'U', 1001},
	{18, "char", 1, 'Z', 1002},
	{19, "name", 64, 'S', 1003},
	{20, "int8", 8, 'N', 1016},
	{21, "int2", 2, 'N', 1005},
	{22, "int2vector", -1, 'A', 1006},
	{23, "int4", 4, 'N', 1007},
	{24, "regproc", 4, 'N', 1008},
	{25, "text", -1, 'S', 1009},
	{26, "oid", 4, 'N', 1028},
	{30, "oidvector", -1, 'A', 1013},
	{114, "json", -1, 'U', 199},
	{142, "xml", -1, 'U', 143},
	{650, "cidr", -1, 'I', 651},
	{700, "float4", 4, 'N', 1021},
	{701, "float8", 8, 'N', 1022},
	{705, "unknown", -2, 'X', 0},
	{790, "money", 8, 'N', 791},
	{829, "macaddr", 6, 'U', 1040},
	{869, "inet", -1, 'I', 1041},
	{1042, "bpchar", -1, 'S', 1014},
	{1043, "varchar", -1, 'S', 1015},
	{1082, "date", 4, 'D', 1182},
	{1083, "time", 8, 'D', 1183},
	{1114, "timestamp", 8, 'D', 1115},
	{1184, "timestamptz", 8, 'D', 1185},
	{1186, "interval", 16, 'T', 1187},
	{1266, "timetz", 12, 'D', 1270},
	{1700, "numeric", -1, 'N', 1231},
	{2205, "regclass", 4, 'N', 2210},
	{2206, "regtype", 4, 'N', 2211},
	{2249, "record", -1, 'P', 2287},
	{2275, "cstring", -2, 'P', 1263},
	{2278, "void", 4, 'P', 0},
	{2950, "uuid", 16, 'U', 2951},
	{3802, "jsonb", -1, 'U', 3807},
}

// pg_type_by_oid finds a base type, or the base type of an array type.
pg_type_by_oid :: proc(oid: u32) -> (info: Pg_Type_Info, array: bool, found: bool) {
	for t in PG_TYPES {
		if t.oid == oid do return t, false, true
		if t.array != 0 && t.array == oid do return t, true, true
	}
	return {}, false, false
}

// pg_type_by_name is the oid of a type name as SQL spells it: `integer`,
// `int4`, `character varying`, `text[]`.
pg_type_by_name :: proc(name: string) -> (u32, bool) {
	text := strings.to_lower(strings.trim_space(name), context.temp_allocator)
	text = strings.trim_prefix(text, "pg_catalog.")
	if strings.has_suffix(text, "[]") {
		base, ok := pg_type_by_name(text[:len(text) - 2])
		if !ok do return 0, false
		info, _, _ := pg_type_by_oid(base)
		return info.array, info.array != 0
	}
	if open := strings.index_byte(text, '('); open >= 0 do text = strings.trim_space(text[:open])
	oid, _ := pg_declared_oid(text)
	if oid != 0 do return oid, true
	for t in PG_TYPES do if t.name == text do return t.oid, true
	return 0, false
}

// pg_declared_oid maps a declared column type (`VARCHAR(20)`, `serial`,
// `TIMESTAMP WITH TIME ZONE`) to PostgreSQL's type oid and its typmod: the
// length plus four for a character type, (precision << 16 | scale) plus four
// for numeric, -1 when the declaration has none. 0 when the name is not one
// of PostgreSQL's.
pg_declared_oid :: proc(declared: string) -> (oid: u32, typmod: i32) {
	text := strings.to_upper(strings.trim_space(declared), context.temp_allocator)
	typmod = -1
	array := false
	if strings.has_suffix(text, "[]") {
		array = true
		text = strings.trim_space(text[:len(text) - 2])
	}
	args := ""
	if open := strings.index_byte(text, '('); open >= 0 {
		close := strings.last_index_byte(text, ')')
		if close > open do args = text[open + 1:close]
		text = strings.trim_space(text[:open])
	}
	// The words of a multi-word name, one space apart.
	words := strings.fields(text, context.temp_allocator)
	text = strings.join(words, " ", context.temp_allocator)
	numbers: [2]i32
	count := 0
	for part in strings.split(args, ",", context.temp_allocator) {
		trimmed := strings.trim_space(part)
		if len(trimmed) == 0 || count >= 2 do continue
		value := i32(0)
		for c in transmute([]u8)trimmed {
			if c < '0' || c > '9' do break
			value = value * 10 + i32(c - '0')
		}
		numbers[count] = value
		count += 1
	}
	switch text {
	case "INT", "INTEGER", "INT4", "SERIAL", "SERIAL4", "MEDIUMINT":
		oid = 23
	case "BIGINT", "INT8", "BIGSERIAL", "SERIAL8":
		oid = 20
	case "SMALLINT", "INT2", "SMALLSERIAL", "SERIAL2", "TINYINT":
		oid = 21
	case "TEXT", "CLOB":
		oid = 25
	case "VARCHAR", "CHARACTER VARYING", "CHAR VARYING", "NVARCHAR", "VARYING CHARACTER":
		oid = 1043
		if count > 0 do typmod = numbers[0] + 4
	case "CHAR", "CHARACTER", "BPCHAR", "NCHAR":
		oid = 1042
		typmod = (count > 0 ? numbers[0] : 1) + 4
		if text == "BPCHAR" && count == 0 do typmod = -1
	case "NUMERIC", "DECIMAL":
		oid = 1700
		if count > 0 do typmod = (numbers[0] << 16 | numbers[1]) + 4
	case "REAL", "FLOAT4":
		oid = 700
	case "DOUBLE PRECISION", "DOUBLE", "FLOAT8", "FLOAT":
		oid = 701
	case "BOOLEAN", "BOOL":
		oid = 16
	case "BYTEA", "BLOB":
		oid = 17
	case "UUID":
		oid = 2950
	case "JSON":
		oid = 114
	case "JSONB":
		oid = 3802
	case "DATE":
		oid = 1082
	case "TIME", "TIME WITHOUT TIME ZONE":
		oid = 1083
	case "TIMETZ", "TIME WITH TIME ZONE":
		oid = 1266
	case "TIMESTAMP", "TIMESTAMP WITHOUT TIME ZONE", "DATETIME":
		oid = 1114
	case "TIMESTAMPTZ", "TIMESTAMP WITH TIME ZONE":
		oid = 1184
	case "INTERVAL":
		oid = 1186
	case "MONEY":
		oid = 790
	case "INET":
		oid = 869
	case "CIDR":
		oid = 650
	case "MACADDR":
		oid = 829
	case "XML":
		oid = 142
	case "OID":
		oid = 26
	case "NAME":
		oid = 19
	}
	if array && oid != 0 {
		info, _, _ := pg_type_by_oid(oid)
		oid = info.array
	}
	return
}

// pg_kind_oid is the type of a column with no declaration PostgreSQL knows,
// from the engine's own type.
pg_kind_oid :: proc(t: Column_Type) -> u32 {
	#partial switch t.kind {
	case .Bool:
		return 16
	case .Int:
		switch t.width {
		case 1, 2:
			return 21
		case 4:
			return 23
		}
		return 20
	case .Uint:
		return t.width == 8 || t.width == 0 ? 1700 : 20
	case .Float:
		return t.width == 4 ? 700 : 701
	case .Bytes:
		return 17
	case .Timestamp:
		return t.width == TIMESTAMP_ZONED ? 1184 : 1114
	case .Duration:
		return 1186
	case .Uuid:
		return 2950
	case .Decimal:
		return 1700
	case .Array:
		inner := pg_kind_oid(Column_Type{kind = t.inner_kind, width = t.inner_width})
		info, _, _ := pg_type_by_oid(inner)
		return info.array != 0 ? info.array : 1009
	}
	return 25
}

// pg_format_type is format_type(oid, typmod): the name PostgreSQL prints for a
// type, with its length or precision.
pg_format_type :: proc(oid: u32, typmod: i32, alloc: mem.Allocator) -> string {
	info, array, found := pg_type_by_oid(oid)
	if !found do return strings.clone("???", alloc)
	base := ""
	switch info.oid {
	case 16:
		base = "boolean"
	case 18:
		base = "\"char\""
	case 20:
		base = "bigint"
	case 21:
		base = "smallint"
	case 23:
		base = "integer"
	case 700:
		base = "real"
	case 701:
		base = "double precision"
	case 1043:
		base = "character varying"
	case 1042:
		base = typmod < 0 ? "bpchar" : "character"
	case 1083:
		base = "time without time zone"
	case 1266:
		base = "time with time zone"
	case 1114:
		base = "timestamp without time zone"
	case 1184:
		base = "timestamp with time zone"
	case:
		base = info.name
	}
	modifier := ""
	if typmod >= 4 {
		switch info.oid {
		case 1043, 1042:
			modifier = fmt.tprintf("(%d)", typmod - 4)
		case 1700:
			t := typmod - 4
			modifier = fmt.tprintf("(%d,%d)", t >> 16, t & 0xffff)
		}
	}
	return strings.concatenate({base, modifier, array ? "[]" : ""}, alloc)
}

// pg_info_data_type is information_schema's data_type: the SQL name without
// its length, ARRAY for any array.
pg_info_data_type :: proc(oid: u32) -> string {
	_, array, found := pg_type_by_oid(oid)
	if !found do return "USER-DEFINED"
	if array do return "ARRAY"
	switch oid {
	case 1043:
		return "character varying"
	case 1042:
		return "character"
	}
	return pg_format_type(oid, -1, context.temp_allocator)
}

// Pg_Table is one table of the catalog walk, with its oid and the types its
// CREATE text declared.
Pg_Table :: struct {
	table:    ^Table,
	oid:      u32,
	declared: map[string]string,
	// enums are the enum types the walk found, for a column of one.
	enums:    []Pg_Enum,
}

// Pg_Snapshot is the catalog walk of one statement.
Pg_Snapshot :: struct {
	tables:    [dynamic]Pg_Table,
	views:     [][2]string,
	sequences: []Pg_Sequence,
	enums:     []Pg_Enum,
}

// pg_snapshot walks what the transaction sees: the program's tables in name
// order (not the engine's `_` ones, not a CTE, not a temporary table), then
// the views.
pg_snapshot :: proc(tx: ^Tx, alloc: mem.Allocator) -> Pg_Snapshot {
	snap := Pg_Snapshot{tables = make([dynamic]Pg_Table, 0, 8, alloc)}
	snap.enums = pg_enums(tx)
	names := tx_table_names(tx, context.temp_allocator)
	provisional := tx.store.next_table_id
	for name in names {
		if engine_table(name) do continue
		if _, is_cte := tx.cte_tables[name]; is_cte do continue
		table := tx_table_probe(tx, name)
		if table == nil || table.schema.ephemeral do continue
		id := table.schema.table_id
		if id == 0 {
			provisional += 1
			id = provisional
		}
		declared, _ := tx_table_declared_types(tx, name, false, alloc)
		append(&snap.tables, Pg_Table{table = table, oid = pg_table_oid(id), declared = declared, enums = snap.enums})
	}
	snap.views = tx_views(tx, alloc)
	snap.sequences = pg_sequences(tx, alloc)
	return snap
}

// pg_sequence_oid is a sequence's oid: a hash of its name, like a view's.
pg_sequence_oid :: proc(name: string) -> u32 {
	lowered := strings.to_lower(name, context.temp_allocator)
	return PG_SEQUENCE_OID_BASE | (hash.fnv32a(transmute([]u8)lowered) & 0x0FFF_FFFF)
}

pg_view_oid :: proc(name: string) -> u32 {
	lowered := strings.to_lower(name, context.temp_allocator)
	return PG_VIEW_OID_BASE | (hash.fnv32a(transmute([]u8)lowered) & 0x0FFF_FFFF)
}

// pg_column_type is a column's type oid and typmod: what its CREATE text
// declared when PostgreSQL knows the name, else the engine's type.
pg_column_type :: proc(t: Pg_Table, position: int) -> (u32, i32) {
	column := t.table.schema.columns[position]
	if len(column.named_type) > 0 {
		for e in t.enums do if strings.equal_fold(e.name, column.named_type) do return pg_enum_oid(e.name), -1
	}
	if declared, has := t.declared[strings.to_lower(column.name, context.temp_allocator)]; has {
		if oid, typmod := pg_declared_oid(declared); oid != 0 do return oid, typmod
	}
	return pg_kind_oid(column.type), -1
}

// pg_column_serial is whether a column was declared SERIAL: its default is
// the sequence's nextval. One that counts from a sequence of its own reads
// it in its default already.
pg_column_serial :: proc(t: Pg_Table, position: int) -> bool {
	column := t.table.schema.columns[position]
	if !column.auto_increment do return false
	declared := t.declared[strings.to_lower(column.name, context.temp_allocator)] or_else ""
	return strings.contains(strings.to_upper(declared, context.temp_allocator), "SERIAL")
}

// pg_column_sequence is the sequence a column's values come from: its own
// (a nextval default) or the one PostgreSQL would have made for a SERIAL key.
pg_column_sequence :: proc(t: Pg_Table, position: int, alloc := context.temp_allocator) -> (string, bool) {
	column := t.table.schema.columns[position]
	if name, is_sequence := pg_default_sequence(column.default_sql); is_sequence do return strings.clone(name, alloc), true
	if column.auto_increment do return pg_serial_sequence_name(t.table.schema.name, column.name, alloc), true
	return "", false
}

// pg_column_default is the text pg_attrdef holds for a column's default, or
// "" when it has none.
pg_column_default :: proc(t: Pg_Table, position: int, alloc: mem.Allocator) -> string {
	column := t.table.schema.columns[position]
	if pg_column_serial(t, position) {
		return fmt.aprintf("nextval('%s_%s_seq'::regclass)", t.table.schema.name, column.name, allocator = alloc)
	}
	if sequence, is_sequence := pg_default_sequence(column.default_sql); is_sequence {
		return fmt.aprintf("nextval('%s'::regclass)", sequence, allocator = alloc)
	}
	if len(column.default_sql) > 0 do return strings.clone(column.default_sql, alloc)
	if !column.has_default do return ""
	value := column.default_value
	#partial switch value.kind {
	case .Null:
		return strings.clone("NULL", alloc)
	case .String:
		return strings.concatenate({sq_literal(value), "::text"}, alloc)
	case .Bool:
		return strings.clone(value.b ? "true" : "false", alloc)
	case .Decimal:
		// The default as written, not at the column's scale: `DEFAULT 1.5` on a
		// NUMERIC(8,2) reads 1.5 in PostgreSQL. The written text is gone, so the
		// trailing zeros of the scale are left out.
		c, s := decimal_normal(value)
		return value_format(value_decimal(c, s), alloc)
	}
	return value_format(value, alloc)
}

// Pg_Index is one index as PostgreSQL names it: a key a constraint made is
// called after its table, as PostgreSQL calls it.
pg_index_name :: proc(table: ^Table, index: ^Index_Schema, alloc: mem.Allocator) -> string {
	if pg_index_is_table_unique(table, index) do return pg_constraint_name(table, index.columns, "key", alloc)
	if !index.implicit do return strings.clone(index.name, alloc)
	if len(table.schema.primary_key) > 0 && schema_index_matches(index, table.schema.primary_key) {
		return strings.concatenate({table.schema.name, "_pkey"}, alloc)
	}
	return pg_constraint_name(table, index.columns, "key", alloc)
}

// pg_index_is_table_unique is the index of a table's own `UNIQUE (a, b)` that
// nobody named: the engine calls it `<table>_key_<columns>`, PostgreSQL
// `<table>_<columns>_key`, and it is a constraint as a column's UNIQUE is.
// SQLAlchemy writes a unique column this way.
pg_index_is_table_unique :: proc(table: ^Table, index: ^Index_Schema) -> bool {
	if index.implicit || !index.unique do return false
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, table.schema.name)
	strings.write_string(&b, "_key")
	for position in index.columns {
		if position < 0 || position >= len(table.schema.columns) do return false
		strings.write_byte(&b, '_')
		strings.write_string(&b, table.schema.columns[position].name)
	}
	return strings.equal_fold(strings.to_string(b), index.name)
}

pg_index_is_primary :: proc(table: ^Table, index: ^Index_Schema) -> bool {
	return index.implicit && len(table.schema.primary_key) > 0 && schema_index_matches(index, table.schema.primary_key)
}

// pg_constraint_name is PostgreSQL's name for a constraint nobody named:
// table, columns and a suffix, joined by underscores.
pg_constraint_name :: proc(table: ^Table, columns: []int, suffix: string, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	strings.write_string(&b, table.schema.name)
	for position in columns {
		if position < 0 || position >= len(table.schema.columns) do continue
		strings.write_byte(&b, '_')
		strings.write_string(&b, table.schema.columns[position].name)
	}
	strings.write_byte(&b, '_')
	strings.write_string(&b, suffix)
	return strings.to_string(b)
}

// Pg_Constraint is one row of pg_constraint.
Pg_Constraint :: struct {
	oid:        u32,
	name:       string,
	kind:       u8, // p, u, f, c
	table:      ^Pg_Table,
	columns:    []int,
	index_oid:  u32,
	ref_oid:    u32,
	ref_table:  string,
	ref_columns: []int,
	on_delete:  Foreign_Key_Action,
	on_update:  Foreign_Key_Action,
	deferred:   bool,
	check_sql:  string,
}

@(private = "file")
next_oid :: proc(t: ^Pg_Table, k: ^u32) -> u32 {
	k^ += 1
	return PG_CONSTRAINT_OID_BASE | ((t.oid - PG_TABLE_OID_BASE) + k^)
}

// pg_constraints lists the constraints of every table of the walk: the
// primary key, the unique keys, the foreign keys and the CHECKs, in that
// order per table.
pg_constraints :: proc(snap: ^Pg_Snapshot, alloc: mem.Allocator) -> [dynamic]Pg_Constraint {
	out := make([dynamic]Pg_Constraint, 0, 8, alloc)
	for &t in snap.tables {
		schema := &t.table.schema
		k := u32(0)
		if len(schema.primary_key) > 0 {
			c := Pg_Constraint{kind = 'p', table = &t, columns = schema.primary_key}
			c.oid = next_oid(&t, &k)
			c.name = strings.concatenate({schema.name, "_pkey"}, alloc)
			for &index, i in schema.indexes {
				if pg_index_is_primary(t.table, &index) do c.index_oid = t.oid + 1 + u32(i)
			}
			append(&out, c)
		}
		for &index, i in schema.indexes {
			if !(index.implicit || pg_index_is_table_unique(t.table, &index)) || !index.unique || pg_index_is_primary(t.table, &index) do continue
			c := Pg_Constraint{kind = 'u', table = &t, columns = index.columns, index_oid = t.oid + 1 + u32(i)}
			c.oid = next_oid(&t, &k)
			c.name = pg_constraint_name(t.table, index.columns, "key", alloc)
			append(&out, c)
		}
		for fk in schema.foreign_keys {
			c := Pg_Constraint{kind = 'f', table = &t, columns = fk.columns, ref_table = fk.ref_table, on_delete = fk.on_delete, on_update = fk.on_update, deferred = fk.deferred}
			c.oid = next_oid(&t, &k)
			// A key nobody named is `<table>_fkey` in the engine (sql_ddl.odin)
			// and `<table>_<columns>_fkey` in PostgreSQL.
			unnamed := len(fk.name) == 0 || fk.name == strings.concatenate({schema.name, "_fkey"}, context.temp_allocator)
			c.name = unnamed ? pg_constraint_name(t.table, fk.columns, "fkey", alloc) : strings.clone(fk.name, alloc)
			c.ref_columns = fk.ref_columns
			for other in snap.tables {
				if !strings.equal_fold(other.table.schema.name, fk.ref_table) do continue
				c.ref_oid = other.oid
				// A key that names no columns references the parent's primary key.
				if len(c.ref_columns) == 0 do c.ref_columns = other.table.schema.primary_key
			}
			append(&out, c)
		}
		for check in schema.checks {
			c := Pg_Constraint{kind = 'c', table = &t, check_sql = check.sql}
			c.oid = next_oid(&t, &k)
			if len(check.name) > 0 {
				c.name = strings.clone(check.name, alloc)
			} else if len(check.column) > 0 {
				c.name = strings.concatenate({schema.name, "_", check.column, "_check"}, alloc)
				for column, position in schema.columns {
					if strings.equal_fold(column.name, check.column) {
						cols := make([]int, 1, alloc)
						cols[0] = position
						c.columns = cols
					}
				}
			} else {
				c.name = strings.concatenate({schema.name, "_check"}, alloc)
			}
			append(&out, c)
		}
	}
	return out
}

pg_column_list :: proc(b: ^strings.Builder, table: ^Table, columns: []int) {
	for position, i in columns {
		if i > 0 do strings.write_string(b, ", ")
		if position >= 0 && position < len(table.schema.columns) do strings.write_string(b, table.schema.columns[position].name)
	}
}

pg_fk_action :: proc(action: Foreign_Key_Action) -> u8 {
	switch action {
	case .Cascade:
		return 'c'
	case .Set_Null:
		return 'n'
	case .Set_Default:
		return 'd'
	case .Restrict:
		return 'r'
	case .No_Action:
	}
	return 'a'
}

// pg_constraint_def is pg_get_constraintdef: the constraint as PostgreSQL
// writes it back.
pg_constraint_def :: proc(snap: ^Pg_Snapshot, c: Pg_Constraint, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	table := c.table.table
	switch c.kind {
	case 'p':
		strings.write_string(&b, "PRIMARY KEY (")
		pg_column_list(&b, table, c.columns)
		strings.write_string(&b, ")")
	case 'u':
		strings.write_string(&b, "UNIQUE (")
		pg_column_list(&b, table, c.columns)
		strings.write_string(&b, ")")
	case 'f':
		strings.write_string(&b, "FOREIGN KEY (")
		pg_column_list(&b, table, c.columns)
		strings.write_string(&b, ") REFERENCES ")
		strings.write_string(&b, c.ref_table)
		strings.write_byte(&b, '(')
		for other in snap.tables {
			if strings.equal_fold(other.table.schema.name, c.ref_table) do pg_column_list(&b, other.table, c.ref_columns)
		}
		strings.write_byte(&b, ')')
		if c.on_update != .No_Action do strings.write_string(&b, strings.concatenate({" ON UPDATE ", pragma_action_name(c.on_update)}, context.temp_allocator))
		if c.on_delete != .No_Action do strings.write_string(&b, strings.concatenate({" ON DELETE ", pragma_action_name(c.on_delete)}, context.temp_allocator))
		if c.deferred do strings.write_string(&b, " DEFERRABLE INITIALLY DEFERRED")
	case 'c':
		strings.write_string(&b, "CHECK ((")
		strings.write_string(&b, c.check_sql)
		strings.write_string(&b, "))")
	}
	return strings.to_string(b)
}

// pg_index_def is pg_get_indexdef: the CREATE INDEX that would make it.
pg_index_def :: proc(table: ^Table, index: ^Index_Schema, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	strings.write_string(&b, index.unique ? "CREATE UNIQUE INDEX " : "CREATE INDEX ")
	strings.write_string(&b, pg_index_name(table, index, context.temp_allocator))
	strings.write_string(&b, " ON public.")
	strings.write_string(&b, table.schema.name)
	strings.write_string(&b, " USING btree (")
	for position, i in index.columns {
		if i > 0 do strings.write_string(&b, ", ")
		if i < len(index.exprs) && len(index.exprs[i]) > 0 {
			strings.write_string(&b, index.exprs[i])
		} else if position >= 0 && position < len(table.schema.columns) {
			strings.write_string(&b, table.schema.columns[position].name)
		}
	}
	strings.write_byte(&b, ')')
	if len(index.where_sql) > 0 {
		strings.write_string(&b, " WHERE (")
		strings.write_string(&b, index.where_sql)
		strings.write_byte(&b, ')')
	}
	return strings.to_string(b)
}

// pg_view_select is the SELECT a view stores, without its CREATE.
pg_view_select :: proc(sql: string) -> string {
	upper := strings.to_upper(sql, context.temp_allocator)
	if strings.has_prefix(upper, "CREATE") {
		if at := strings.index(upper, " AS "); at >= 0 do return strings.trim_space(sql[at + 4:])
	}
	return strings.trim_space(sql)
}

// --- the catalog relations --------------------------------------------------

// Each relation is a list of columns, `name:type` with i an integer, s text,
// b a boolean, a an array of integers. The order is PostgreSQL's.
@(private = "file")
PG_RELATIONS := [][2]string {
	{"pg_catalog.pg_namespace", "oid:i nspname:s nspowner:i nspacl:s"},
	{"pg_catalog.pg_class", "oid:i relname:s relnamespace:i reltype:i reloftype:i relowner:i relam:i relfilenode:i reltablespace:i relpages:i reltuples:i relallvisible:i reltoastrelid:i relhasindex:b relisshared:b relpersistence:s relkind:s relnatts:i relchecks:i relhasrules:b relhastriggers:b relhassubclass:b relrowsecurity:b relforcerowsecurity:b relispopulated:b relreplident:s relispartition:b relrewrite:i relacl:s reloptions:s relpartbound:s"},
	{"pg_catalog.pg_attribute", "attrelid:i attname:s atttypid:i attlen:i attnum:i attcacheoff:i atttypmod:i attndims:i attbyval:b attalign:s attstorage:s attcompression:s attnotnull:b atthasdef:b atthasmissing:b attidentity:s attgenerated:s attisdropped:b attislocal:b attinhcount:i attcollation:i attstattarget:i attacl:s attoptions:s attfdwoptions:s attmissingval:s"},
	{"pg_catalog.pg_type", "oid:i typname:s typnamespace:i typowner:i typlen:i typbyval:b typtype:s typcategory:s typispreferred:b typisdefined:b typdelim:s typrelid:i typsubscript:i typelem:i typarray:i typinput:s typoutput:s typreceive:s typsend:s typalign:s typstorage:s typnotnull:b typbasetype:i typtypmod:i typndims:i typcollation:i typdefault:s typacl:s"},
	{"pg_catalog.pg_index", "indexrelid:i indrelid:i indnatts:i indnkeyatts:i indisunique:b indnullsnotdistinct:b indisprimary:b indisexclusion:b indimmediate:b indisclustered:b indisvalid:b indcheckxmin:b indisready:b indislive:b indisreplident:b indkey:a indcollation:a indclass:a indoption:a indexprs:s indpred:s"},
	{"pg_catalog.pg_constraint", "oid:i conname:s connamespace:i contype:s condeferrable:b condeferred:b convalidated:b conrelid:i contypid:i conindid:i conparentid:i confrelid:i confupdtype:s confdeltype:s confmatchtype:s conislocal:b coninhcount:i connoinherit:b conkey:a confkey:a conpfeqop:a conppeqop:a conffeqop:a conexclop:a conbin:s"},
	{"pg_catalog.pg_attrdef", "oid:i adrelid:i adnum:i adbin:s"},
	{"pg_catalog.pg_tables", "schemaname:s tablename:s tableowner:s tablespace:s hasindexes:b hasrules:b hastriggers:b rowsecurity:b"},
	{"pg_catalog.pg_views", "schemaname:s viewname:s viewowner:s definition:s"},
	{"pg_catalog.pg_indexes", "schemaname:s tablename:s indexname:s tablespace:s indexdef:s"},
	{"pg_catalog.pg_matviews", "schemaname:s matviewname:s matviewowner:s tablespace:s hasindexes:b ispopulated:b definition:s"},
	{"pg_catalog.pg_sequences", "schemaname:s sequencename:s sequenceowner:s data_type:s start_value:i min_value:i max_value:i increment_by:i cycle:b cache_size:i last_value:i"},
	{"pg_catalog.pg_sequence", "seqrelid:i seqtypid:i seqstart:i seqincrement:i seqmax:i seqmin:i seqcache:i seqcycle:b"},
	{"pg_catalog.pg_roles", "rolname:s rolsuper:b rolinherit:b rolcreaterole:b rolcreatedb:b rolcanlogin:b rolreplication:b rolconnlimit:i rolpassword:s rolvaliduntil:s rolbypassrls:b rolconfig:s oid:i"},
	{"pg_catalog.pg_user", "usename:s usesysid:i usecreatedb:b usesuper:b userepl:b usebypassrls:b passwd:s valuntil:s useconfig:s"},
	{"pg_catalog.pg_database", "oid:i datname:s datdba:i encoding:i datlocprovider:s datistemplate:b datallowconn:b datconnlimit:i datcollate:s datctype:s datacl:s"},
	{"pg_catalog.pg_settings", "name:s setting:s unit:s category:s short_desc:s extra_desc:s context:s vartype:s source:s min_val:s max_val:s enumvals:s boot_val:s reset_val:s sourcefile:s sourceline:i pending_restart:b"},
	{"pg_catalog.pg_enum", "oid:i enumtypid:i enumsortorder:i enumlabel:s"},
	{"pg_catalog.pg_description", "objoid:i classoid:i objsubid:i description:s"},
	{"pg_catalog.pg_am", "oid:i amname:s amhandler:s amtype:s"},
	{"pg_catalog.pg_opclass", "oid:i opcmethod:i opcname:s opcnamespace:i opcowner:i opcfamily:i opcintype:i opcdefault:b opckeytype:i"},
	{"pg_catalog.pg_inherits", "inhrelid:i inhparent:i inhseqno:i inhdetachpending:b"},
	{"pg_catalog.pg_trigger", "oid:i tgrelid:i tgparentid:i tgname:s tgfoid:i tgtype:i tgenabled:s tgisinternal:b"},
	{"pg_catalog.pg_proc", "oid:i proname:s pronamespace:i proowner:i prolang:i prokind:s prorettype:i"},
	{"pg_catalog.pg_collation", "oid:i collname:s collnamespace:i collowner:i collprovider:s collisdeterministic:b collencoding:i"},
	{"pg_catalog.pg_tablespace", "oid:i spcname:s spcowner:i spcacl:s spcoptions:s"},
	{"pg_catalog.pg_extension", "oid:i extname:s extowner:i extnamespace:i extrelocatable:b extversion:s"},
	{"pg_catalog.pg_depend", "classid:i objid:i objsubid:i refclassid:i refobjid:i refobjsubid:i deptype:s"},
	{"information_schema.schemata", "catalog_name:s schema_name:s schema_owner:s default_character_set_catalog:s default_character_set_schema:s default_character_set_name:s sql_path:s"},
	{"information_schema.tables", "table_catalog:s table_schema:s table_name:s table_type:s self_referencing_column_name:s reference_generation:s user_defined_type_catalog:s user_defined_type_schema:s user_defined_type_name:s is_insertable_into:s is_typed:s commit_action:s"},
	{"information_schema.columns", "table_catalog:s table_schema:s table_name:s column_name:s ordinal_position:i column_default:s is_nullable:s data_type:s character_maximum_length:i character_octet_length:i numeric_precision:i numeric_precision_radix:i numeric_scale:i datetime_precision:i interval_type:s interval_precision:i udt_catalog:s udt_schema:s udt_name:s is_identity:s identity_generation:s is_generated:s generation_expression:s is_updatable:s collation_name:s domain_name:s"},
	{"information_schema.views", "table_catalog:s table_schema:s table_name:s view_definition:s check_option:s is_updatable:s is_insertable_into:s is_trigger_updatable:s is_trigger_deletable:s is_trigger_insertable_into:s"},
	{"information_schema.table_constraints", "constraint_catalog:s constraint_schema:s constraint_name:s table_catalog:s table_schema:s table_name:s constraint_type:s is_deferrable:s initially_deferred:s enforced:s nulls_distinct:s"},
	{"information_schema.key_column_usage", "constraint_catalog:s constraint_schema:s constraint_name:s table_catalog:s table_schema:s table_name:s column_name:s ordinal_position:i position_in_unique_constraint:i"},
	{"information_schema.constraint_column_usage", "table_catalog:s table_schema:s table_name:s column_name:s constraint_catalog:s constraint_schema:s constraint_name:s"},
	{"information_schema.referential_constraints", "constraint_catalog:s constraint_schema:s constraint_name:s unique_constraint_catalog:s unique_constraint_schema:s unique_constraint_name:s match_option:s update_rule:s delete_rule:s"},
	{"information_schema.check_constraints", "constraint_catalog:s constraint_schema:s constraint_name:s check_clause:s"},
	{"information_schema.role_table_grants", "grantor:s grantee:s table_catalog:s table_schema:s table_name:s privilege_type:s is_grantable:s with_hierarchy:s"},
	{"pg_catalog.pg_policies", "schemaname:s tablename:s policyname:s permissive:s roles:s cmd:s qual:s with_check:s"},
}

// pg_relation_name maps a qualified name onto a catalog relation: the
// internal name the statement reads it by, or false when the name is not one.
// `pg_catalog.pg_class` and `information_schema.tables` are themselves the
// internal names; the qualifier is what keeps a program's own table of the
// same name apart.
pg_relation_name :: proc(schema, name: string) -> (string, bool) {
	qualified := strings.to_lower(strings.concatenate({schema, ".", name}, context.temp_allocator), context.temp_allocator)
	for relation in PG_RELATIONS {
		if relation[0] == qualified do return relation[0], true
	}
	return "", false
}

// pg_relation_known says a FROM name is a catalog relation.
pg_relation_known :: proc(name: string) -> bool {
	// Every internal name is qualified: a table's name usually is not, and it
	// costs one scan for the dot.
	if strings.index_byte(name, '.') < 0 do return false
	for relation in PG_RELATIONS {
		if strings.equal_fold(relation[0], name) do return true
	}
	return false
}

// pg_relation_columns are a catalog relation's columns, for the resolver and
// the materialized table.
pg_relation_columns :: proc(name: string, alloc: mem.Allocator) -> []Column {
	spec := ""
	for relation in PG_RELATIONS {
		if strings.equal_fold(relation[0], name) do spec = relation[1]
	}
	fields := strings.fields(spec, context.temp_allocator)
	columns := make([]Column, len(fields), alloc)
	for field, i in fields {
		colon := strings.index_byte(field, ':')
		columns[i].name = field[:colon]
		switch field[colon + 1] {
		case 'i':
			columns[i].type = Column_Type{kind = .Int, width = 8}
		case 'b':
			columns[i].type = Column_Type{kind = .Bool, width = 1}
		case 'a':
			columns[i].type = Column_Type{kind = .Array, inner_kind = .Int, inner_width = 8}
		case:
			columns[i].type = Column_Type{kind = .String, width = 8}
		}
	}
	return columns
}

// pg_relation_column_names lists the names alone, for the resolver.
pg_relation_column_names :: proc(name: string, alloc: mem.Allocator) -> []string {
	columns := pg_relation_columns(name, context.temp_allocator)
	out := make([]string, len(columns), alloc)
	for column, i in columns do out[i] = column.name
	return out
}

// Pg_Rows collects the rows of one relation, each value by column name, so a
// builder names what it fills and leaves the rest NULL.
@(private = "file")
Pg_Rows :: struct {
	columns: []Column,
	rows:    [dynamic][]Value,
	alloc:   mem.Allocator,
	current: []Value,
}

@(private = "file")
pg_row :: proc(r: ^Pg_Rows) {
	r.current = make([]Value, len(r.columns), r.alloc)
	for &v in r.current do v = value_null()
	append(&r.rows, r.current)
}

@(private = "file")
pg_set :: proc(r: ^Pg_Rows, name: string, value: Value) {
	for column, i in r.columns {
		if column.name == name {
			r.current[i] = value
			return
		}
	}
}

@(private = "file")
pg_s :: proc(r: ^Pg_Rows, name: string, text: string) {
	pg_set(r, name, value_string(strings.clone(text, r.alloc)))
}

@(private = "file")
pg_i :: proc(r: ^Pg_Rows, name: string, n: $T) {
	pg_set(r, name, value_int(i64(n)))
}

@(private = "file")
pg_b :: proc(r: ^Pg_Rows, name: string, b: bool) {
	pg_set(r, name, value_bool(b))
}

@(private = "file")
pg_a :: proc(r: ^Pg_Rows, name: string, items: []i64) {
	values := make([]Value, len(items), r.alloc)
	for item, i in items do values[i] = value_int(item)
	pg_set(r, name, value_array(values))
}

@(private = "file")
pg_attnums :: proc(columns: []int, alloc: mem.Allocator) -> []i64 {
	out := make([]i64, len(columns), alloc)
	for position, i in columns do out[i] = position >= 0 ? i64(position + 1) : 0
	return out
}

@(private = "file")
pg_fk_rule :: proc(action: Foreign_Key_Action) -> string {
	return pragma_action_name(action)
}

@(private = "file")
pg_constraint_type :: proc(kind: u8) -> string {
	switch kind {
	case 'p':
		return "PRIMARY KEY"
	case 'u':
		return "UNIQUE"
	case 'f':
		return "FOREIGN KEY"
	}
	return "CHECK"
}

// pg_relation_rows builds the rows of one catalog relation.
pg_relation_rows :: proc(tx: ^Tx, name: string, alloc: mem.Allocator) -> (columns: []Column, rows: [dynamic][]Value) {
	r := Pg_Rows{columns = pg_relation_columns(name, alloc), rows = make([dynamic][]Value, 0, 8, alloc), alloc = alloc}
	snap := pg_snapshot(tx, context.temp_allocator)
	relation := strings.to_lower(name, context.temp_allocator)
	switch relation {
	case "pg_catalog.pg_namespace":
		for ns in ([][2]string{{"11", "pg_catalog"}, {"2200", "public"}, {"13000", "information_schema"}}) {
			pg_row(&r)
			pg_s(&r, "nspname", ns[1])
			pg_i(&r, "nspowner", PG_ROLE_OID)
			oid := 0
			for c in transmute([]u8)ns[0] do oid = oid * 10 + int(c - '0')
			pg_i(&r, "oid", oid)
		}
	case "pg_catalog.pg_class":
		for t in snap.tables {
			schema := &t.table.schema
			pg_row(&r)
			pg_i(&r, "oid", t.oid)
			pg_s(&r, "relname", schema.name)
			pg_i(&r, "relnamespace", PG_NAMESPACE_PUBLIC)
			pg_i(&r, "reltype", 0)
			pg_i(&r, "reloftype", 0)
			pg_i(&r, "relowner", PG_ROLE_OID)
			pg_i(&r, "relam", 2)
			pg_i(&r, "relfilenode", t.oid)
			pg_i(&r, "reltablespace", 0)
			pg_i(&r, "relpages", 0)
			pg_i(&r, "reltuples", -1)
			pg_i(&r, "relallvisible", 0)
			pg_i(&r, "reltoastrelid", 0)
			pg_b(&r, "relhasindex", len(schema.indexes) > 0)
			pg_b(&r, "relisshared", false)
			pg_s(&r, "relpersistence", "p")
			pg_s(&r, "relkind", "r")
			pg_i(&r, "relnatts", len(schema.columns))
			pg_i(&r, "relchecks", len(schema.checks))
			pg_b(&r, "relhasrules", false)
			pg_b(&r, "relhastriggers", false)
			pg_b(&r, "relhassubclass", false)
			pg_b(&r, "relrowsecurity", false)
			pg_b(&r, "relforcerowsecurity", false)
			pg_b(&r, "relispopulated", true)
			pg_s(&r, "relreplident", "d")
			pg_b(&r, "relispartition", false)
			pg_i(&r, "relrewrite", 0)
			for &index, i in schema.indexes {
				pg_row(&r)
				oid := t.oid + 1 + u32(i)
				pg_i(&r, "oid", oid)
				pg_s(&r, "relname", pg_index_name(t.table, &index, context.temp_allocator))
				pg_i(&r, "relnamespace", PG_NAMESPACE_PUBLIC)
				pg_i(&r, "reltype", 0)
				pg_i(&r, "relowner", PG_ROLE_OID)
				pg_i(&r, "relam", 403)
				pg_i(&r, "relfilenode", oid)
				pg_b(&r, "relhasindex", false)
				pg_b(&r, "relisshared", false)
				pg_s(&r, "relpersistence", "p")
				pg_s(&r, "relkind", "i")
				pg_i(&r, "relnatts", len(index.columns))
				pg_i(&r, "relchecks", 0)
				pg_b(&r, "relhasrules", false)
				pg_b(&r, "relhastriggers", false)
				pg_b(&r, "relhassubclass", false)
				pg_b(&r, "relrowsecurity", false)
				pg_b(&r, "relforcerowsecurity", false)
				pg_b(&r, "relispopulated", true)
				pg_s(&r, "relreplident", "n")
				pg_b(&r, "relispartition", false)
			}
		}
		for view in snap.views {
			pg_row(&r)
			oid := pg_view_oid(view[0])
			pg_i(&r, "oid", oid)
			pg_s(&r, "relname", view[0])
			pg_i(&r, "relnamespace", PG_NAMESPACE_PUBLIC)
			pg_i(&r, "reltype", 0)
			pg_i(&r, "relowner", PG_ROLE_OID)
			pg_i(&r, "relam", 0)
			pg_i(&r, "relfilenode", 0)
			pg_b(&r, "relhasindex", false)
			pg_b(&r, "relisshared", false)
			pg_s(&r, "relpersistence", "p")
			pg_s(&r, "relkind", "v")
			pg_i(&r, "relnatts", 0)
			pg_i(&r, "relchecks", 0)
			pg_b(&r, "relhasrules", true)
			pg_b(&r, "relhastriggers", false)
			pg_b(&r, "relhassubclass", false)
			pg_b(&r, "relrowsecurity", false)
			pg_b(&r, "relforcerowsecurity", false)
			pg_b(&r, "relispopulated", true)
			pg_s(&r, "relreplident", "n")
			pg_b(&r, "relispartition", false)
		}
		for s in snap.sequences {
			pg_row(&r)
			oid := pg_sequence_oid(s.name)
			pg_i(&r, "oid", oid)
			pg_s(&r, "relname", s.name)
			pg_i(&r, "relnamespace", PG_NAMESPACE_PUBLIC)
			pg_i(&r, "reltype", 0)
			pg_i(&r, "relowner", PG_ROLE_OID)
			pg_i(&r, "relam", 0)
			pg_i(&r, "relfilenode", oid)
			pg_b(&r, "relhasindex", false)
			pg_b(&r, "relisshared", false)
			pg_s(&r, "relpersistence", "p")
			pg_s(&r, "relkind", "S")
			pg_i(&r, "relnatts", 3)
			pg_i(&r, "relchecks", 0)
			pg_b(&r, "relhasrules", false)
			pg_b(&r, "relhastriggers", false)
			pg_b(&r, "relhassubclass", false)
			pg_b(&r, "relrowsecurity", false)
			pg_b(&r, "relforcerowsecurity", false)
			pg_b(&r, "relispopulated", true)
			pg_s(&r, "relreplident", "n")
			pg_b(&r, "relispartition", false)
		}
	case "pg_catalog.pg_attribute":
		for t in snap.tables {
			for column, position in t.table.schema.columns {
				oid, typmod := pg_column_type(t, position)
				info, _, _ := pg_type_by_oid(oid)
				pg_row(&r)
				pg_i(&r, "attrelid", t.oid)
				pg_s(&r, "attname", column.name)
				pg_i(&r, "atttypid", oid)
				pg_i(&r, "attlen", info.length)
				pg_i(&r, "attnum", position + 1)
				pg_i(&r, "attcacheoff", -1)
				pg_i(&r, "atttypmod", typmod)
				pg_i(&r, "attndims", column.type.kind == .Array ? 1 : 0)
				pg_b(&r, "attbyval", info.length > 0 && info.length <= 8)
				pg_s(&r, "attalign", info.length == 8 ? "d" : "i")
				pg_s(&r, "attstorage", info.length > 0 ? "p" : "x")
				pg_s(&r, "attcompression", "")
				pg_b(&r, "attnotnull", column.not_null)
				pg_b(&r, "atthasdef", len(pg_column_default(t, position, context.temp_allocator)) > 0)
				pg_b(&r, "atthasmissing", false)
				identity := column.auto_increment && !pg_column_serial(t, position) ? "d" : ""
				pg_s(&r, "attidentity", identity)
				pg_s(&r, "attgenerated", column.generated ? "s" : "")
				pg_b(&r, "attisdropped", false)
				pg_b(&r, "attislocal", true)
				pg_i(&r, "attinhcount", 0)
				pg_i(&r, "attcollation", info.category == 'S' ? 100 : 0)
				pg_i(&r, "attstattarget", -1)
			}
		}
	case "pg_catalog.pg_type":
		emit :: proc(r: ^Pg_Rows, t: Pg_Type_Info, oid: u32, name: string, elem: u32, array: u32, category: u8, length: i16) {
			pg_row(r)
			pg_i(r, "oid", oid)
			pg_s(r, "typname", name)
			pg_i(r, "typnamespace", PG_NAMESPACE_CATALOG)
			pg_i(r, "typowner", PG_ROLE_OID)
			pg_i(r, "typlen", length)
			pg_b(r, "typbyval", length > 0 && length <= 8)
			pg_s(r, "typtype", t.category == 'P' && elem == 0 ? "p" : "b")
			cat := [1]u8{category}
			pg_s(r, "typcategory", string(cat[:]))
			pg_b(r, "typispreferred", false)
			pg_b(r, "typisdefined", true)
			pg_s(r, "typdelim", ",")
			pg_i(r, "typrelid", 0)
			pg_i(r, "typsubscript", 0)
			pg_i(r, "typelem", elem)
			pg_i(r, "typarray", array)
			pg_s(r, "typalign", length == 8 ? "d" : "i")
			pg_s(r, "typstorage", length > 0 ? "p" : "x")
			pg_b(r, "typnotnull", false)
			pg_i(r, "typbasetype", 0)
			pg_i(r, "typtypmod", -1)
			pg_i(r, "typndims", 0)
			pg_i(r, "typcollation", category == 'S' ? 100 : 0)
		}
		for t in PG_TYPES {
			emit(&r, t, t.oid, t.name, 0, t.array, t.category, t.length)
		}
		for t in PG_TYPES {
			if t.array == 0 do continue
			emit(&r, t, t.array, strings.concatenate({"_", t.name}, context.temp_allocator), t.oid, 0, 'A', -1)
		}
		for e in snap.enums {
			pg_row(&r)
			pg_i(&r, "oid", pg_enum_oid(e.name))
			pg_s(&r, "typname", e.name)
			pg_i(&r, "typnamespace", PG_NAMESPACE_PUBLIC)
			pg_i(&r, "typowner", PG_ROLE_OID)
			pg_i(&r, "typlen", 4)
			pg_b(&r, "typbyval", true)
			pg_s(&r, "typtype", "e")
			pg_s(&r, "typcategory", "E")
			pg_b(&r, "typispreferred", false)
			pg_b(&r, "typisdefined", true)
			pg_s(&r, "typdelim", ",")
			pg_i(&r, "typrelid", 0)
			pg_i(&r, "typelem", 0)
			pg_i(&r, "typarray", 0)
			pg_b(&r, "typnotnull", false)
			pg_i(&r, "typbasetype", 0)
			pg_i(&r, "typtypmod", -1)
			pg_i(&r, "typndims", 0)
			pg_i(&r, "typcollation", 0)
		}
	case "pg_catalog.pg_index":
		for t in snap.tables {
			for &index, i in t.table.schema.indexes {
				pg_row(&r)
				pg_i(&r, "indexrelid", t.oid + 1 + u32(i))
				pg_i(&r, "indrelid", t.oid)
				pg_i(&r, "indnatts", len(index.columns))
				pg_i(&r, "indnkeyatts", len(index.columns))
				pg_b(&r, "indisunique", index.unique)
				pg_b(&r, "indnullsnotdistinct", false)
				pg_b(&r, "indisprimary", pg_index_is_primary(t.table, &index))
				pg_b(&r, "indisexclusion", false)
				pg_b(&r, "indimmediate", true)
				pg_b(&r, "indisclustered", false)
				pg_b(&r, "indisvalid", true)
				pg_b(&r, "indcheckxmin", false)
				pg_b(&r, "indisready", true)
				pg_b(&r, "indislive", true)
				pg_b(&r, "indisreplident", false)
				pg_a(&r, "indkey", pg_attnums(index.columns, context.temp_allocator))
				pg_a(&r, "indcollation", make([]i64, len(index.columns), context.temp_allocator))
				pg_a(&r, "indclass", make([]i64, len(index.columns), context.temp_allocator))
				pg_a(&r, "indoption", make([]i64, len(index.columns), context.temp_allocator))
				if len(index.exprs) > 0 {
					parts := make([dynamic]string, 0, len(index.exprs), context.temp_allocator)
					for expr in index.exprs do if len(expr) > 0 do append(&parts, expr)
					pg_s(&r, "indexprs", strings.join(parts[:], ", ", context.temp_allocator))
				}
				if len(index.where_sql) > 0 do pg_s(&r, "indpred", index.where_sql)
			}
		}
	case "pg_catalog.pg_constraint":
		for c in pg_constraints(&snap, context.temp_allocator) {
			pg_row(&r)
			pg_i(&r, "oid", c.oid)
			pg_s(&r, "conname", c.name)
			pg_i(&r, "connamespace", PG_NAMESPACE_PUBLIC)
			kind := [1]u8{c.kind}
			pg_s(&r, "contype", string(kind[:]))
			pg_b(&r, "condeferrable", c.deferred)
			pg_b(&r, "condeferred", c.deferred)
			pg_b(&r, "convalidated", true)
			pg_i(&r, "conrelid", c.table.oid)
			pg_i(&r, "contypid", 0)
			pg_i(&r, "conindid", c.index_oid)
			pg_i(&r, "conparentid", 0)
			pg_i(&r, "confrelid", c.ref_oid)
			if c.kind == 'f' {
				update := [1]u8{pg_fk_action(c.on_update)}
				delete_action := [1]u8{pg_fk_action(c.on_delete)}
				pg_s(&r, "confupdtype", string(update[:]))
				pg_s(&r, "confdeltype", string(delete_action[:]))
				pg_s(&r, "confmatchtype", "s")
				pg_a(&r, "confkey", pg_attnums(c.ref_columns, context.temp_allocator))
			} else {
				pg_s(&r, "confupdtype", " ")
				pg_s(&r, "confdeltype", " ")
				pg_s(&r, "confmatchtype", " ")
			}
			pg_b(&r, "conislocal", true)
			pg_i(&r, "coninhcount", 0)
			pg_b(&r, "connoinherit", false)
			if len(c.columns) > 0 do pg_a(&r, "conkey", pg_attnums(c.columns, context.temp_allocator))
			if c.kind == 'c' do pg_s(&r, "conbin", c.check_sql)
		}
	case "pg_catalog.pg_attrdef":
		for t in snap.tables {
			for _, position in t.table.schema.columns {
				text := pg_column_default(t, position, context.temp_allocator)
				if len(text) == 0 do continue
				pg_row(&r)
				pg_i(&r, "oid", PG_ATTRDEF_OID_BASE | ((t.oid - PG_TABLE_OID_BASE) + u32(position) + 1))
				pg_i(&r, "adrelid", t.oid)
				pg_i(&r, "adnum", position + 1)
				pg_s(&r, "adbin", text)
			}
		}
	case "pg_catalog.pg_tables":
		for t in snap.tables {
			pg_row(&r)
			pg_s(&r, "schemaname", "public")
			pg_s(&r, "tablename", t.table.schema.name)
			pg_s(&r, "tableowner", PG_ROLE_NAME)
			pg_b(&r, "hasindexes", len(t.table.schema.indexes) > 0)
			pg_b(&r, "hasrules", false)
			pg_b(&r, "hastriggers", false)
			pg_b(&r, "rowsecurity", false)
		}
	case "pg_catalog.pg_views":
		for view in snap.views {
			pg_row(&r)
			pg_s(&r, "schemaname", "public")
			pg_s(&r, "viewname", view[0])
			pg_s(&r, "viewowner", PG_ROLE_NAME)
			pg_s(&r, "definition", pg_view_select(view[1]))
		}
	case "pg_catalog.pg_indexes":
		for t in snap.tables {
			for &index in t.table.schema.indexes {
				pg_row(&r)
				pg_s(&r, "schemaname", "public")
				pg_s(&r, "tablename", t.table.schema.name)
				pg_s(&r, "indexname", pg_index_name(t.table, &index, context.temp_allocator))
				pg_s(&r, "indexdef", pg_index_def(t.table, &index, context.temp_allocator))
			}
		}
	case "pg_catalog.pg_enum":
		for e in snap.enums {
			for label, i in e.labels {
				pg_row(&r)
				pg_i(&r, "oid", pg_enum_oid(e.name) + 1 + u32(i))
				pg_i(&r, "enumtypid", pg_enum_oid(e.name))
				pg_i(&r, "enumsortorder", i + 1)
				pg_s(&r, "enumlabel", label)
			}
		}
	case "pg_catalog.pg_sequences":
		for s in snap.sequences {
			pg_row(&r)
			pg_s(&r, "schemaname", "public")
			pg_s(&r, "sequencename", s.name)
			pg_s(&r, "sequenceowner", PG_ROLE_NAME)
			pg_s(&r, "data_type", "bigint")
			pg_i(&r, "start_value", s.start)
			pg_i(&r, "min_value", s.min_value)
			pg_i(&r, "max_value", s.max_value)
			pg_i(&r, "increment_by", s.step)
			pg_b(&r, "cycle", s.cycle)
			pg_i(&r, "cache_size", 1)
			if s.called do pg_i(&r, "last_value", s.last)
		}
	case "pg_catalog.pg_sequence":
		for s in snap.sequences {
			pg_row(&r)
			pg_i(&r, "seqrelid", pg_sequence_oid(s.name))
			pg_i(&r, "seqtypid", 20)
			pg_i(&r, "seqstart", s.start)
			pg_i(&r, "seqincrement", s.step)
			pg_i(&r, "seqmax", s.max_value)
			pg_i(&r, "seqmin", s.min_value)
			pg_i(&r, "seqcache", 1)
			pg_b(&r, "seqcycle", s.cycle)
		}
	case "information_schema.role_table_grants":
		// The grants a role holds on a table, a privilege a row, as PostgreSQL
		// lists them; `all` is each of the four.
		if tx_table_probe(tx, GRANT_TABLE) != nil {
			result, err := pg_quiet_execute(tx, "SELECT role, table_name, action FROM _grant ORDER BY table_name, role, action", nil)
			if err.kind == .None {
				for row in result.rows {
					action := strings.to_upper(value_to_text(row[2]), context.temp_allocator)
					privileges := action == "ALL" || action == "*" ? []string{"DELETE", "INSERT", "SELECT", "UPDATE"} : []string{action}
					for privilege in privileges {
						if strings.contains(privilege, "(") do continue
						pg_row(&r)
						pg_s(&r, "grantor", PG_ROLE_NAME)
						pg_s(&r, "grantee", strings.clone(value_to_text(row[0]), context.temp_allocator))
						pg_s(&r, "table_catalog", PG_DATABASE_NAME)
						pg_s(&r, "table_schema", "public")
						pg_s(&r, "table_name", strings.clone(value_to_text(row[1]), context.temp_allocator))
						pg_s(&r, "privilege_type", privilege)
						pg_s(&r, "is_grantable", "NO")
						pg_s(&r, "with_hierarchy", "NO")
					}
				}
				sql_result_destroy(&result)
			} else {
				error_free(&err)
			}
		}
	case "pg_catalog.pg_policies":
		if tx_table_probe(tx, POLICY_TABLE) != nil {
			result, err := pg_quiet_execute(tx, "SELECT name, table_name, using_sql, check_sql FROM _policy ORDER BY name", nil)
			if err.kind == .None {
				for row in result.rows {
					policy := strings.clone(value_to_text(row[0]), context.temp_allocator)
					cmd, roles, qual, check := "ALL", "{public}", value_to_text(row[2]), value_to_text(row[3])
					if kept, found := pg_object_row(tx, "policy", policy); found {
						cmd = strings.to_upper(kept[1], context.temp_allocator)
						if len(kept[0]) > 0 do roles = strings.concatenate({"{", kept[0], "}"}, context.temp_allocator)
						qual, check = kept[3], kept[2]
					}
					pg_row(&r)
					pg_s(&r, "schemaname", "public")
					pg_s(&r, "tablename", strings.clone(value_to_text(row[1]), context.temp_allocator))
					pg_s(&r, "policyname", policy)
					pg_s(&r, "permissive", "PERMISSIVE")
					pg_s(&r, "roles", roles)
					pg_s(&r, "cmd", cmd)
					if len(qual) > 0 do pg_s(&r, "qual", strings.clone(qual, context.temp_allocator))
					if len(check) > 0 do pg_s(&r, "with_check", strings.clone(check, context.temp_allocator))
				}
				sql_result_destroy(&result)
			} else {
				error_free(&err)
			}
		}
	case "pg_catalog.pg_description":
		for c in pg_comments(tx) {
			oid, found := pg_relation_oid(&snap, c.object)
			if !found do continue
			attnum := 0
			if len(c.column) > 0 {
				for t in snap.tables {
					if t.oid != oid do continue
					for column, position in t.table.schema.columns do if strings.equal_fold(column.name, c.column) do attnum = position + 1
				}
				if attnum == 0 do continue
			}
			pg_row(&r)
			pg_i(&r, "objoid", oid)
			pg_i(&r, "classoid", 1259)
			pg_i(&r, "objsubid", attnum)
			pg_s(&r, "description", c.comment)
		}
	case "pg_catalog.pg_roles", "pg_catalog.pg_user":
		pg_row(&r)
		pg_s(&r, "rolname", PG_ROLE_NAME)
		pg_s(&r, "usename", PG_ROLE_NAME)
		pg_i(&r, "oid", PG_ROLE_OID)
		pg_i(&r, "usesysid", PG_ROLE_OID)
		for flag in ([]string{"rolsuper", "rolinherit", "rolcreaterole", "rolcreatedb", "rolcanlogin", "rolbypassrls", "usecreatedb", "usesuper", "usebypassrls"}) do pg_b(&r, flag, true)
		pg_b(&r, "rolreplication", false)
		pg_b(&r, "userepl", false)
		pg_i(&r, "rolconnlimit", -1)
		pg_s(&r, "rolpassword", "********")
		pg_s(&r, "passwd", "********")
	case "pg_catalog.pg_database":
		pg_row(&r)
		pg_i(&r, "oid", PG_DATABASE_OID)
		pg_s(&r, "datname", PG_DATABASE_NAME)
		pg_i(&r, "datdba", PG_ROLE_OID)
		pg_i(&r, "encoding", 6)
		pg_s(&r, "datlocprovider", "c")
		pg_b(&r, "datistemplate", false)
		pg_b(&r, "datallowconn", true)
		pg_i(&r, "datconnlimit", -1)
		pg_s(&r, "datcollate", "C")
		pg_s(&r, "datctype", "C")
	case "pg_catalog.pg_settings":
		session := tx_session(tx)
		for setting in PG_SETTINGS {
			pg_row(&r)
			pg_s(&r, "name", setting.name)
			value := pg_setting_value(session, setting.name) or_else setting.value
			pg_s(&r, "setting", value)
			if len(setting.unit) > 0 do pg_s(&r, "unit", setting.unit)
			pg_s(&r, "category", "Client Connection Defaults")
			pg_s(&r, "short_desc", setting.name)
			pg_s(&r, "context", "user")
			pg_s(&r, "vartype", setting.vartype)
			pg_s(&r, "source", "default")
			pg_s(&r, "boot_val", setting.value)
			pg_s(&r, "reset_val", setting.value)
			pg_b(&r, "pending_restart", false)
		}
	case "pg_catalog.pg_am":
		for am in ([]struct {
				oid:  int,
				name: string,
				kind: string,
			}{{2, "heap", "t"}, {403, "btree", "i"}, {405, "hash", "i"}}) {
			pg_row(&r)
			pg_i(&r, "oid", am.oid)
			pg_s(&r, "amname", am.name)
			pg_s(&r, "amtype", am.kind)
		}
	case "pg_catalog.pg_collation":
		for coll in ([]struct {
				oid:  int,
				name: string,
			}{{100, "default"}, {950, "C"}, {951, "POSIX"}}) {
			pg_row(&r)
			pg_i(&r, "oid", coll.oid)
			pg_s(&r, "collname", coll.name)
			pg_i(&r, "collnamespace", PG_NAMESPACE_CATALOG)
			pg_i(&r, "collowner", PG_ROLE_OID)
			pg_s(&r, "collprovider", coll.oid == 100 ? "d" : "c")
			pg_b(&r, "collisdeterministic", true)
			pg_i(&r, "collencoding", -1)
		}
	case "pg_catalog.pg_tablespace":
		for space in ([]struct {
				oid:  int,
				name: string,
			}{{1663, "pg_default"}, {1664, "pg_global"}}) {
			pg_row(&r)
			pg_i(&r, "oid", space.oid)
			pg_s(&r, "spcname", space.name)
			pg_i(&r, "spcowner", PG_ROLE_OID)
		}
	case "information_schema.schemata":
		for schema_name in ([]string{"information_schema", "pg_catalog", "public"}) {
			pg_row(&r)
			pg_s(&r, "catalog_name", PG_DATABASE_NAME)
			pg_s(&r, "schema_name", schema_name)
			pg_s(&r, "schema_owner", PG_ROLE_NAME)
		}
	case "information_schema.tables":
		for t in snap.tables {
			pg_row(&r)
			pg_s(&r, "table_catalog", PG_DATABASE_NAME)
			pg_s(&r, "table_schema", "public")
			pg_s(&r, "table_name", t.table.schema.name)
			pg_s(&r, "table_type", "BASE TABLE")
			pg_s(&r, "is_insertable_into", "YES")
			pg_s(&r, "is_typed", "NO")
		}
		for view in snap.views {
			pg_row(&r)
			pg_s(&r, "table_catalog", PG_DATABASE_NAME)
			pg_s(&r, "table_schema", "public")
			pg_s(&r, "table_name", view[0])
			pg_s(&r, "table_type", "VIEW")
			pg_s(&r, "is_insertable_into", "NO")
			pg_s(&r, "is_typed", "NO")
		}
	case "information_schema.columns":
		for t in snap.tables {
			for column, position in t.table.schema.columns {
				oid, typmod := pg_column_type(t, position)
				pg_row(&r)
				pg_s(&r, "table_catalog", PG_DATABASE_NAME)
				pg_s(&r, "table_schema", "public")
				pg_s(&r, "table_name", t.table.schema.name)
				pg_s(&r, "column_name", column.name)
				pg_i(&r, "ordinal_position", position + 1)
				if text := pg_column_default(t, position, context.temp_allocator); len(text) > 0 do pg_s(&r, "column_default", text)
				pg_s(&r, "is_nullable", column.not_null ? "NO" : "YES")
				pg_s(&r, "data_type", pg_info_data_type(oid))
				switch oid {
				case 1043, 1042:
					if typmod >= 4 {
						pg_i(&r, "character_maximum_length", typmod - 4)
						pg_i(&r, "character_octet_length", (typmod - 4) * 4)
					}
				case 25:
					pg_i(&r, "character_octet_length", 1073741824)
				case 21, 23, 20:
					pg_i(&r, "numeric_precision", oid == 21 ? 16 : (oid == 23 ? 32 : 64))
					pg_i(&r, "numeric_precision_radix", 2)
					pg_i(&r, "numeric_scale", 0)
				case 700, 701:
					pg_i(&r, "numeric_precision", oid == 700 ? 24 : 53)
					pg_i(&r, "numeric_precision_radix", 2)
				case 1700:
					pg_i(&r, "numeric_precision_radix", 10)
					if typmod >= 4 {
						pg_i(&r, "numeric_precision", (typmod - 4) >> 16)
						pg_i(&r, "numeric_scale", (typmod - 4) & 0xffff)
					}
				case 1082, 1083, 1114, 1184, 1266, 1186:
					pg_i(&r, "datetime_precision", oid == 1082 ? 0 : 6)
				}
				info, array, known := pg_type_by_oid(oid)
				pg_s(&r, "udt_catalog", PG_DATABASE_NAME)
				pg_s(&r, "udt_schema", known ? "pg_catalog" : "public")
				udt := array ? strings.concatenate({"_", info.name}, context.temp_allocator) : info.name
				if !known do udt = column.named_type
				pg_s(&r, "udt_name", udt)
				identity := column.auto_increment && !pg_column_serial(t, position)
				pg_s(&r, "is_identity", identity ? "YES" : "NO")
				if identity do pg_s(&r, "identity_generation", "BY DEFAULT")
				pg_s(&r, "is_generated", column.generated ? "ALWAYS" : "NEVER")
				if column.generated do pg_s(&r, "generation_expression", column.generated_sql)
				pg_s(&r, "is_updatable", "YES")
			}
		}
	case "information_schema.views":
		for view in snap.views {
			pg_row(&r)
			pg_s(&r, "table_catalog", PG_DATABASE_NAME)
			pg_s(&r, "table_schema", "public")
			pg_s(&r, "table_name", view[0])
			pg_s(&r, "view_definition", pg_view_select(view[1]))
			pg_s(&r, "check_option", "NONE")
			for flag in ([]string{"is_updatable", "is_insertable_into", "is_trigger_updatable", "is_trigger_deletable", "is_trigger_insertable_into"}) do pg_s(&r, flag, "NO")
		}
	case "information_schema.table_constraints":
		for c in pg_constraints(&snap, context.temp_allocator) {
			pg_row(&r)
			pg_s(&r, "constraint_catalog", PG_DATABASE_NAME)
			pg_s(&r, "constraint_schema", "public")
			pg_s(&r, "constraint_name", c.name)
			pg_s(&r, "table_catalog", PG_DATABASE_NAME)
			pg_s(&r, "table_schema", "public")
			pg_s(&r, "table_name", c.table.table.schema.name)
			pg_s(&r, "constraint_type", pg_constraint_type(c.kind))
			pg_s(&r, "is_deferrable", c.deferred ? "YES" : "NO")
			pg_s(&r, "initially_deferred", c.deferred ? "YES" : "NO")
			pg_s(&r, "enforced", "YES")
			if c.kind == 'p' || c.kind == 'u' do pg_s(&r, "nulls_distinct", "YES")
		}
	case "information_schema.key_column_usage":
		for c in pg_constraints(&snap, context.temp_allocator) {
			if c.kind == 'c' do continue
			for position, i in c.columns {
				if position < 0 || position >= len(c.table.table.schema.columns) do continue
				pg_row(&r)
				pg_s(&r, "constraint_catalog", PG_DATABASE_NAME)
				pg_s(&r, "constraint_schema", "public")
				pg_s(&r, "constraint_name", c.name)
				pg_s(&r, "table_catalog", PG_DATABASE_NAME)
				pg_s(&r, "table_schema", "public")
				pg_s(&r, "table_name", c.table.table.schema.name)
				pg_s(&r, "column_name", c.table.table.schema.columns[position].name)
				pg_i(&r, "ordinal_position", i + 1)
				if c.kind == 'f' do pg_i(&r, "position_in_unique_constraint", i + 1)
			}
		}
	case "information_schema.constraint_column_usage":
		for c in pg_constraints(&snap, context.temp_allocator) {
			// The columns a constraint uses: a foreign key's are the parent's.
			table_name := c.table.table.schema.name
			columns := c.columns
			names := c.table.table.schema.columns
			if c.kind == 'f' {
				table_name = c.ref_table
				columns = c.ref_columns
				names = nil
				for other in snap.tables do if strings.equal_fold(other.table.schema.name, c.ref_table) do names = other.table.schema.columns
			}
			for position in columns {
				if position < 0 || position >= len(names) do continue
				pg_row(&r)
				pg_s(&r, "table_catalog", PG_DATABASE_NAME)
				pg_s(&r, "table_schema", "public")
				pg_s(&r, "table_name", table_name)
				pg_s(&r, "column_name", names[position].name)
				pg_s(&r, "constraint_catalog", PG_DATABASE_NAME)
				pg_s(&r, "constraint_schema", "public")
				pg_s(&r, "constraint_name", c.name)
			}
		}
	case "information_schema.referential_constraints":
		constraints := pg_constraints(&snap, context.temp_allocator)
		for c in constraints {
			if c.kind != 'f' do continue
			pg_row(&r)
			pg_s(&r, "constraint_catalog", PG_DATABASE_NAME)
			pg_s(&r, "constraint_schema", "public")
			pg_s(&r, "constraint_name", c.name)
			for other in constraints {
				if other.table.oid == c.ref_oid && (other.kind == 'p' || other.kind == 'u') && slice.equal(other.columns, c.ref_columns) {
					pg_s(&r, "unique_constraint_catalog", PG_DATABASE_NAME)
					pg_s(&r, "unique_constraint_schema", "public")
					pg_s(&r, "unique_constraint_name", other.name)
				}
			}
			pg_s(&r, "match_option", "NONE")
			pg_s(&r, "update_rule", pg_fk_rule(c.on_update))
			pg_s(&r, "delete_rule", pg_fk_rule(c.on_delete))
		}
	case "information_schema.check_constraints":
		for c in pg_constraints(&snap, context.temp_allocator) {
			if c.kind != 'c' do continue
			pg_row(&r)
			pg_s(&r, "constraint_catalog", PG_DATABASE_NAME)
			pg_s(&r, "constraint_schema", "public")
			pg_s(&r, "constraint_name", c.name)
			pg_s(&r, "check_clause", strings.concatenate({"(", c.check_sql, ")"}, context.temp_allocator))
		}
	}
	return r.columns, r.rows
}

// tx_materialize_pg_relation builds a catalog relation as a temporary table
// the statement reads like a view.
tx_materialize_pg_relation :: proc(tx: ^Tx, name: string) -> (^Table, Error) {
	columns, rows := pg_relation_rows(tx, name, tx.alloc)
	schema := Table_Schema{name = strings.clone(name, tx.alloc), columns = columns}
	table, table_err := table_create(&schema)
	if table_err.kind != .None do return nil, table_err
	for row, i in rows {
		if insert_err := table_insert(table, Row_Id(i + 1), row); insert_err.kind != .None {
			table_destroy(table)
			return nil, insert_err
		}
	}
	append(&tx.temp_tables, table)
	return table, ERROR_NONE
}

// --- settings ---------------------------------------------------------------

Pg_Setting :: struct {
	name:    string,
	value:   string,
	unit:    string,
	vartype: string,
}

// PG_SETTINGS are the server settings a client reads with SHOW,
// current_setting() or pg_settings: the ones a driver or an ORM asks for, with
// what this engine does. A session's SET of one of them is what it reads back.
PG_SETTINGS := []Pg_Setting {
	{"application_name", "", "", "string"},
	{"client_encoding", "UTF8", "", "string"},
	{"client_min_messages", "notice", "", "enum"},
	{"DateStyle", "ISO, MDY", "", "string"},
	{"default_transaction_isolation", "serializable", "", "enum"},
	{"default_transaction_read_only", "off", "", "bool"},
	{"extra_float_digits", "1", "", "integer"},
	{"idle_in_transaction_session_timeout", "0", "ms", "integer"},
	{"integer_datetimes", "on", "", "bool"},
	{"IntervalStyle", "postgres", "", "enum"},
	{"is_superuser", "off", "", "bool"},
	{"lc_collate", "C", "", "string"},
	{"lc_ctype", "C", "", "string"},
	{"lock_timeout", "0", "ms", "integer"},
	{"max_connections", "100", "", "integer"},
	{"max_identifier_length", "63", "", "integer"},
	{"search_path", "\"$user\", public", "", "string"},
	{"server_encoding", "UTF8", "", "string"},
	{"server_version", PG_SERVER_VERSION, "", "string"},
	{"server_version_num", PG_SERVER_VERSION_NUM, "", "integer"},
	{"session_authorization", PG_ROLE_NAME, "", "string"},
	{"standard_conforming_strings", "on", "", "bool"},
	{"statement_timeout", "0", "ms", "integer"},
	{"TimeZone", "UTC", "", "string"},
	{"transaction_isolation", "serializable", "", "enum"},
	{"transaction_read_only", "off", "", "bool"},
}

// pg_setting finds one of PG_SETTINGS, by its name in any case.
pg_setting :: proc(name: string) -> (Pg_Setting, bool) {
	for setting in PG_SETTINGS {
		if strings.equal_fold(setting.name, name) do return setting, true
	}
	return {}, false
}

// pg_setting_value is what a session SET for a setting, as text.
pg_setting_value :: proc(session: ^Session, name: string) -> (string, bool) {
	if session == nil do return "", false
	// Read in place: the session keeps the value.
	value, found := session.variables[strings.to_lower(name, context.temp_allocator)]
	if !found do return "", false
	if value.kind == .Null do return "", true
	return strings.clone(value_to_text(value), context.temp_allocator), true
}

// --- functions ---------------------------------------------------------------

// pg_relation_oid finds a relation by the name a regclass cast reads:
// optionally `public.`, optionally quoted.
pg_relation_oid :: proc(snap: ^Pg_Snapshot, text: string) -> (u32, bool) {
	name := strings.trim_space(text)
	name = strings.trim_prefix(name, "public.")
	// The catalog's own relations have PostgreSQL's fixed oids: a query
	// compares pg_description.classoid with 'pg_catalog.pg_constraint'::regclass.
	switch strings.to_lower(strings.trim_prefix(name, "pg_catalog."), context.temp_allocator) {
	case "pg_class":
		return 1259, true
	case "pg_type":
		return 1247, true
	case "pg_attribute":
		return 1249, true
	case "pg_proc":
		return 1255, true
	case "pg_constraint":
		return 2606, true
	case "pg_namespace":
		return 2615, true
	case "pg_index":
		return 2610, true
	case "pg_attrdef":
		return 2604, true
	case "pg_description":
		return 2609, true
	case "pg_trigger":
		return 2620, true
	}
	if len(name) >= 2 && name[0] == '"' && name[len(name) - 1] == '"' do name = name[1:len(name) - 1]
	for t in snap.tables {
		if strings.equal_fold(t.table.schema.name, name) do return t.oid, true
		for &index, i in t.table.schema.indexes {
			if strings.equal_fold(pg_index_name(t.table, &index, context.temp_allocator), name) || strings.equal_fold(index.name, name) {
				return t.oid + 1 + u32(i), true
			}
		}
	}
	for view in snap.views do if strings.equal_fold(view[0], name) do return pg_view_oid(view[0]), true
	for s in snap.sequences do if strings.equal_fold(s.name, name) do return pg_sequence_oid(s.name), true
	return 0, false
}

// pg_relation_by_oid is the name of the relation an oid names.
pg_relation_by_oid :: proc(snap: ^Pg_Snapshot, oid: u32) -> (string, bool) {
	for t in snap.tables {
		if t.oid == oid do return t.table.schema.name, true
		if oid > t.oid && oid <= t.oid + u32(len(t.table.schema.indexes)) {
			index := &t.table.schema.indexes[oid - t.oid - 1]
			return pg_index_name(t.table, index, context.temp_allocator), true
		}
	}
	for view in snap.views do if pg_view_oid(view[0]) == oid do return view[0], true
	for s in snap.sequences do if pg_sequence_oid(s.name) == oid do return s.name, true
	return "", false
}

@(private = "file")
pg_oid_arg :: proc(v: Value) -> (u32, bool) {
	n, ok := value_to_i64(v)
	if !ok || n < 0 do return 0, false
	return u32(n), true
}

// pg_value_type is pg_typeof: the type PostgreSQL gives a value of this kind.
pg_value_type :: proc(v: Value) -> string {
	#partial switch v.kind {
	case .Null:
		return "unknown"
	case .Bool:
		return "boolean"
	case .Int:
		return v.i >= i64(min(i32)) && v.i <= i64(max(i32)) ? "integer" : "bigint"
	case .Uint, .Int128, .Uint128, .Decimal:
		return "numeric"
	case .Float:
		return "double precision"
	case .Bytes:
		return "bytea"
	case .Timestamp:
		if v.scale == 1 do return "timestamp with time zone"
		return "timestamp without time zone"
	case .Duration:
		return "interval"
	case .Uuid:
		return "uuid"
	case .Array:
		if len(v.list) > 0 do return strings.concatenate({pg_value_type(v.list[0]), "[]"}, context.temp_allocator)
		return "text[]"
	}
	if v.subtype == JSON_SUBTYPE do return "json"
	return "text"
}

// pg_quote_ident is quote_ident: a name that would not read back as itself
// unquoted is quoted.
pg_quote_ident :: proc(name: string, alloc: mem.Allocator) -> string {
	plain := len(name) > 0 && !(name[0] >= '0' && name[0] <= '9')
	for c in transmute([]u8)name {
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') do plain = false
	}
	if plain do return strings.clone(name, alloc)
	escaped, _ := strings.replace_all(name, "\"", "\"\"", context.temp_allocator)
	return strings.concatenate({"\"", escaped, "\""}, alloc)
}

// pg_call answers the functions PostgreSQL's catalog queries call. handled is
// false for any other name. They read the transaction's catalog, so without
// a transaction they answer as an empty database would.
pg_call :: proc(ctx: ^Eval_Ctx, name: string, args: []Value) -> (value: Value, handled: bool, err: Error) {
	text_of :: proc(v: Value) -> string {
		return v.kind == .String ? v.s : value_to_text(v)
	}
	snapshot :: proc(ctx: ^Eval_Ctx) -> Pg_Snapshot {
		if ctx.tx == nil do return {}
		return pg_snapshot(ctx.tx, context.temp_allocator)
	}
	handled = true
	switch name {
	case "format_type":
		if len(args) != 2 do return {}, true, errf(.Invalid_Argument, "format_type() takes a type oid and a typmod")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		oid, _ := pg_oid_arg(args[0])
		if oid >= PG_ENUM_OID_BASE && ctx.tx != nil {
			for e in pg_enums(ctx.tx) do if pg_enum_oid(e.name) == oid do return value_string(strings.clone(e.name)), true, ERROR_NONE
		}
		typmod := i64(-1)
		if args[1].kind != .Null do typmod, _ = value_to_i64(args[1])
		return value_string(pg_format_type(oid, i32(typmod), context.allocator)), true, ERROR_NONE
	case "pg_get_expr":
		if len(args) < 2 || len(args) > 3 do return {}, true, errf(.Invalid_Argument, "pg_get_expr() takes an expression and a relation")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		return value_string(strings.clone(text_of(args[0]))), true, ERROR_NONE
	case "pg_get_constraintdef":
		if len(args) < 1 || len(args) > 2 do return {}, true, errf(.Invalid_Argument, "pg_get_constraintdef() takes a constraint oid")
		oid, ok := pg_oid_arg(args[0])
		if !ok do return value_null(), true, ERROR_NONE
		snap := snapshot(ctx)
		for c in pg_constraints(&snap, context.temp_allocator) {
			if c.oid == oid do return value_string(pg_constraint_def(&snap, c, context.allocator)), true, ERROR_NONE
		}
		return value_null(), true, ERROR_NONE
	case "pg_get_indexdef":
		if len(args) < 1 || len(args) > 3 do return {}, true, errf(.Invalid_Argument, "pg_get_indexdef() takes an index oid")
		oid, ok := pg_oid_arg(args[0])
		if !ok do return value_null(), true, ERROR_NONE
		column := i64(0)
		if len(args) > 1 && args[1].kind != .Null do column, _ = value_to_i64(args[1])
		snap := snapshot(ctx)
		for t in snap.tables {
			if oid <= t.oid || oid > t.oid + u32(len(t.table.schema.indexes)) do continue
			index := &t.table.schema.indexes[oid - t.oid - 1]
			if column > 0 {
				if int(column) > len(index.columns) do return value_string(strings.clone("")), true, ERROR_NONE
				i := int(column) - 1
				if i < len(index.exprs) && len(index.exprs[i]) > 0 do return value_string(strings.clone(index.exprs[i])), true, ERROR_NONE
				position := index.columns[i]
				if position >= 0 && position < len(t.table.schema.columns) do return value_string(strings.clone(t.table.schema.columns[position].name)), true, ERROR_NONE
				return value_string(strings.clone("")), true, ERROR_NONE
			}
			return value_string(pg_index_def(t.table, index, context.allocator)), true, ERROR_NONE
		}
		return value_null(), true, ERROR_NONE
	case "pg_get_viewdef":
		if len(args) < 1 || len(args) > 2 do return {}, true, errf(.Invalid_Argument, "pg_get_viewdef() takes a view")
		snap := snapshot(ctx)
		for view in snap.views {
			match := args[0].kind == .String ? strings.equal_fold(strings.trim_prefix(args[0].s, "public."), view[0]) : false
			if oid, ok := pg_oid_arg(args[0]); ok && args[0].kind != .String do match = oid == pg_view_oid(view[0])
			if match do return value_string(strings.clone(pg_view_select(view[1]))), true, ERROR_NONE
		}
		return value_null(), true, ERROR_NONE
	case "obj_description":
		// The comment on a relation, by its oid (COMMENT ON).
		if len(args) < 1 || len(args) > 2 do return {}, true, errf(.Invalid_Argument, "obj_description() takes an oid and a catalog")
		oid, ok := pg_oid_arg(args[0])
		if !ok || ctx.tx == nil do return value_null(), true, ERROR_NONE
		snap := snapshot(ctx)
		relation, found := pg_relation_by_oid(&snap, oid)
		if !found do return value_null(), true, ERROR_NONE
		if comment, has := pg_comment_of(ctx.tx, relation, ""); has do return value_string(strings.clone(comment)), true, ERROR_NONE
		return value_null(), true, ERROR_NONE
	case "col_description":
		if len(args) != 2 do return {}, true, errf(.Invalid_Argument, "col_description() takes a table oid and a column number")
		oid, ok := pg_oid_arg(args[0])
		attnum, attnum_ok := value_to_i64(args[1])
		if !ok || !attnum_ok || ctx.tx == nil do return value_null(), true, ERROR_NONE
		snap := snapshot(ctx)
		for t in snap.tables {
			if t.oid != oid || attnum < 1 || int(attnum) > len(t.table.schema.columns) do continue
			if comment, has := pg_comment_of(ctx.tx, t.table.schema.name, t.table.schema.columns[attnum - 1].name); has {
				return value_string(strings.clone(comment)), true, ERROR_NONE
			}
		}
		return value_null(), true, ERROR_NONE
	case "shobj_description":
		return value_null(), true, ERROR_NONE
	case "nextval":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "nextval() takes a sequence")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		if ctx.tx == nil do return {}, true, errf(.Invalid_Argument, "nextval() needs a transaction")
		next, next_err := pg_sequence_next(ctx.tx, pg_sequence_arg(ctx, args[0]))
		if next_err.kind != .None do return {}, true, next_err
		return value_int(next), true, ERROR_NONE
	case "currval", "lastval":
		if ctx.tx == nil do return {}, true, errf(.Invalid_Argument, "%s() needs a session", name)
		key := "pg_lastval"
		if name == "currval" {
			if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "currval() takes a sequence")
			key = strings.concatenate({"pg_currval.", strings.to_lower(pg_sequence_arg(ctx, args[0]), context.temp_allocator)}, context.temp_allocator)
		}
		remembered, found := tx_session(ctx.tx).variables[key]
		if !found {
			if name == "lastval" do return {}, true, errf(.Invalid_Argument, "lastval is not yet defined in this session")
			return {}, true, errf(.Invalid_Argument, "currval of sequence \"%s\" is not yet defined in this session", pg_sequence_arg(ctx, args[0]))
		}
		return remembered, true, ERROR_NONE
	case "setval":
		if len(args) < 2 || len(args) > 3 do return {}, true, errf(.Invalid_Argument, "setval() takes a sequence, a value and is_called")
		if ctx.tx == nil do return {}, true, errf(.Invalid_Argument, "setval() needs a transaction")
		target, target_ok := value_to_i64(args[1])
		if !target_ok do return {}, true, errf(.Invalid_Type, "setval() expects an integer")
		called := len(args) < 3 || (args[2].kind == .Bool && args[2].b) || (args[2].kind == .Int && args[2].i != 0)
		if set_err := pg_sequence_set(ctx.tx, pg_sequence_arg(ctx, args[0]), target, called); set_err.kind != .None do return {}, true, set_err
		return value_int(target), true, ERROR_NONE
	case "pg_get_userbyid":
		return value_string(PG_ROLE_NAME), true, ERROR_NONE
	case "pg_encoding_to_char":
		return value_string("UTF8"), true, ERROR_NONE
	case "pg_table_is_visible", "pg_type_is_visible", "pg_function_is_visible":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "%s() takes an oid", name)
		return value_bool(args[0].kind != .Null), true, ERROR_NONE
	case "pg_is_in_recovery":
		return value_bool(false), true, ERROR_NONE
	case "current_setting":
		if len(args) < 1 || len(args) > 2 do return {}, true, errf(.Invalid_Argument, "current_setting() takes a setting name")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		setting_name := text_of(args[0])
		session := ctx.tx != nil ? tx_session(ctx.tx) : nil
		if value, set := pg_setting_value(session, setting_name); set do return value_string(strings.clone(value)), true, ERROR_NONE
		if setting, known := pg_setting(setting_name); known do return value_string(strings.clone(setting.value)), true, ERROR_NONE
		missing_ok := len(args) == 2 && args[1].kind == .Bool && args[1].b
		if missing_ok do return value_null(), true, ERROR_NONE
		return {}, true, errf(.Invalid_Argument, "unrecognized configuration parameter \"%s\"", setting_name)
	case "set_config":
		if len(args) != 3 do return {}, true, errf(.Invalid_Argument, "set_config() takes a name, a value and is_local")
		if args[0].kind == .Null do return {}, true, errf(.Invalid_Argument, "set_config() needs a setting name")
		if ctx.tx != nil {
			session := tx_session(ctx.tx)
			// The current role decides grants and policies: setting it asks
			// what SET ROLE asks (DE-123).
			if strings.equal_fold(text_of(args[0]), "role") && client_untrusted(ctx.tx.store) {
				if take_err := pg_role_take_check(ctx.tx, strings.to_lower(text_of(args[1]), context.temp_allocator)); take_err.kind != .None do return {}, true, take_err
			}
			// The session keeps it past the statement, not in its arena.
			set_err: Error
			{
				context.allocator = session.store.alloc
				set_err = session_set_variable(session, text_of(args[0]), args[1])
			}
			if set_err.kind != .None do return {}, true, set_err
		}
		if args[1].kind == .Null do return value_null(), true, ERROR_NONE
		return value_string(strings.clone(text_of(args[1]))), true, ERROR_NONE
	case "has_table_privilege", "pg_has_role", "pg_policy_exempt", "pg_role_in":
		if answer, answered, access_err := pg_access_call(ctx, name, args); answered do return answer, true, access_err
		return value_bool(true), true, ERROR_NONE
	case "has_schema_privilege", "has_database_privilege", "has_column_privilege", "has_any_column_privilege", "has_sequence_privilege", "has_function_privilege":
		// One role holds every privilege until roles land (Phase 3.4).
		if len(args) < 2 || len(args) > 4 do return {}, true, errf(.Invalid_Argument, "%s() takes an object and a privilege", name)
		return value_bool(true), true, ERROR_NONE
	case "pg_get_serial_sequence":
		if len(args) != 2 do return {}, true, errf(.Invalid_Argument, "pg_get_serial_sequence() takes a table and a column")
		if args[0].kind == .Null || args[1].kind == .Null do return value_null(), true, ERROR_NONE
		snap := snapshot(ctx)
		table_name := strings.trim_prefix(text_of(args[0]), "public.")
		for t in snap.tables {
			if !strings.equal_fold(t.table.schema.name, table_name) do continue
			for column, position in t.table.schema.columns {
				if !strings.equal_fold(column.name, text_of(args[1])) do continue
				sequence, has := pg_column_sequence(t, position)
				if !has do return value_null(), true, ERROR_NONE
				return value_string(strings.concatenate({"public.", sequence})), true, ERROR_NONE
			}
			return {}, true, errf(.Column_Not_Found, "column \"%s\" of relation \"%s\" does not exist", text_of(args[1]), table_name)
		}
		return {}, true, errf(.Table_Not_Found, "relation \"%s\" does not exist", table_name)
	case "pg_regclass":
		// `x::regclass`: a relation's oid, from its name or its oid.
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "regclass takes one value")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		if args[0].kind != .String {
			oid, _ := pg_oid_arg(args[0])
			return value_int(i64(oid)), true, ERROR_NONE
		}
		snap := snapshot(ctx)
		oid, found := pg_relation_oid(&snap, args[0].s)
		if !found do return {}, true, errf(.Table_Not_Found, "relation \"%s\" does not exist", args[0].s)
		return value_int(i64(oid)), true, ERROR_NONE
	case "pg_regclass_name":
		// `x::regclass::text`: the relation's name.
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "regclass takes one value")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		snap := snapshot(ctx)
		oid: u32
		if args[0].kind == .String {
			found: bool
			oid, found = pg_relation_oid(&snap, args[0].s)
			if !found do return {}, true, errf(.Table_Not_Found, "relation \"%s\" does not exist", args[0].s)
		} else {
			oid, _ = pg_oid_arg(args[0])
		}
		if relation, found := pg_relation_by_oid(&snap, oid); found do return value_string(strings.clone(relation)), true, ERROR_NONE
		return value_string(fmt.aprintf("%d", oid)), true, ERROR_NONE
	case "pg_regtype":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "regtype takes one value")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		if args[0].kind != .String {
			oid, _ := pg_oid_arg(args[0])
			return value_int(i64(oid)), true, ERROR_NONE
		}
		oid, found := pg_type_by_name(args[0].s)
		if !found do return {}, true, errf(.Invalid_Argument, "type \"%s\" does not exist", args[0].s)
		return value_int(i64(oid)), true, ERROR_NONE
	case "pg_regtype_name":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "regtype takes one value")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		oid: u32
		if args[0].kind == .String {
			found: bool
			oid, found = pg_type_by_name(args[0].s)
			if !found do return {}, true, errf(.Invalid_Argument, "type \"%s\" does not exist", args[0].s)
		} else {
			oid, _ = pg_oid_arg(args[0])
		}
		return value_string(pg_format_type(oid, -1, context.allocator)), true, ERROR_NONE
	case "to_regclass", "to_regtype":
		// The lookups that answer NULL instead of failing: SQLAlchemy asks
		// to_regtype('hstore') on every first connection.
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "%s() takes a name", name)
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		if name == "to_regtype" {
			oid, found := pg_type_by_name(text_of(args[0]))
			if !found do return value_null(), true, ERROR_NONE
			return value_int(i64(oid)), true, ERROR_NONE
		}
		snap := snapshot(ctx)
		oid, found := pg_relation_oid(&snap, text_of(args[0]))
		if !found do return value_null(), true, ERROR_NONE
		return value_int(i64(oid)), true, ERROR_NONE
	case "pg_typeof":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "pg_typeof() takes one value")
		return value_string(strings.clone(pg_value_type(args[0]))), true, ERROR_NONE
	case "quote_ident":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "quote_ident() takes one value")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		return value_string(pg_quote_ident(text_of(args[0]), context.allocator)), true, ERROR_NONE
	}
	return pg_dialect_call(ctx, name, args)
}

// pg_unqualified_relation is the catalog relation an unqualified name means:
// `pg_type` is `pg_catalog.pg_type` when no table, view or other relation of
// that name exists, as PostgreSQL searches pg_catalog first. A SQLite
// database keeps SQLite's names.
pg_unqualified_relation :: proc(tx: ^Tx, name: string) -> (string, bool) {
	if tx.store.sqlite_rules || len(name) < 3 || (name[0] | 0x20) != 'p' || (name[1] | 0x20) != 'g' || name[2] != '_' do return "", false
	relation, known := pg_relation_name("pg_catalog", name)
	if !known || tx_table_probe(tx, name) != nil do return "", false
	if _, is_view := view_sql(tx, name); is_view do return "", false
	return relation, true
}

// pg_sequence_arg is the sequence a nextval names: by name, or by its oid
// (`nextval('s'::regclass)`).
@(private = "file")
pg_sequence_arg :: proc(ctx: ^Eval_Ctx, v: Value) -> string {
	if v.kind == .String do return v.s
	oid, ok := pg_oid_arg(v)
	if !ok || ctx.tx == nil do return value_to_text(v)
	snap := pg_snapshot(ctx.tx, context.temp_allocator)
	for s in snap.sequences do if pg_sequence_oid(s.name) == oid do return s.name
	return value_to_text(v)
}

