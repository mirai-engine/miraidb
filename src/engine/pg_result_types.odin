package engine

import "core:strings"

// The type a result column announces over the wire comes from its values: an
// integer is int8, a string text. A column declared DATE, TIME, JSON, JSONB or
// NUMERIC keeps a string or a number, so it went out as text or int8/float8,
// and a driver handed back a str where PostgreSQL gives a date, a dict or a
// Decimal (psycopg, and SQLAlchemy on top of it, read the type from the
// RowDescription). pg_result_declared_oids looks up the declared type of each
// result column that names a table column, and announces it when the text the
// engine prints is that type's text form.

// pg_result_declared_oids rewrites `oids` in place. None of the types it
// announces has a binary encoder, so a client that asked for binary gets these
// columns as text, and the RowDescription says so.
pg_result_declared_oids :: proc(host: ^Host, session: ^Pg_Session, sql: string, columns: []string, oids: []u32) {
	candidate := false
	for oid in oids {
		if oid == 25 || oid == 20 || oid == 701 || oid == 1016 || oid == 1009 || oid == 1114 {
			candidate = true
			break
		}
	}
	if !candidate do return
	query, parse_err := sql_parse(sql)
	if parse_err.kind != .None {
		error_free(&parse_err)
		return
	}
	defer query_destroy(&query)
	items: []Select_Item
	tables := make([dynamic]string, 0, 2, context.temp_allocator)
	#partial switch s in query.statement {
	case Select_Stmt:
		items = s.projections
		if len(s.from.name) > 0 && s.from.subquery == nil do append(&tables, s.from.name)
		for join in s.joins {
			if len(join.table.name) > 0 && join.table.subquery == nil do append(&tables, join.table.name)
		}
	case Insert_Stmt:
		if s.returning != nil {
			items = s.returning.items
			append(&tables, s.table)
		}
	case Update_Stmt:
		if s.returning != nil {
			items = s.returning.items
			append(&tables, s.table)
		}
	case Delete_Stmt:
		if s.returning != nil {
			items = s.returning.items
			append(&tables, s.table)
		}
	}
	if len(tables) == 0 || len(items) == 0 do return

	tx: ^Tx
	own := false
	if session != nil && session.tx != nil {
		tx = session.tx
	} else {
		tx = tx_begin_read_in(host_session(host))
		own = true
	}
	defer if own do tx_end(tx)
	declared := make([]map[string]string, len(tables), context.temp_allocator)
	for name, i in tables {
		// pg_index's key columns are int2vector and oidvector, which a driver
		// reads as text, `1 2` (SQLAlchemy splits it): the catalog keeps them as
		// arrays, so unnest() reads them too.
		if strings.equal_fold(strings.trim_prefix(name, "pg_catalog."), "pg_index") {
			declared[i] = make(map[string]string, 4, context.temp_allocator)
			declared[i]["indkey"] = "INT2VECTOR"
			declared[i]["indoption"] = "INT2VECTOR"
			declared[i]["indclass"] = "OIDVECTOR"
			declared[i]["indcollation"] = "OIDVECTOR"
			continue
		}
		declared[i], _ = tx_table_declared_types(tx, name, false, context.temp_allocator)
	}

	// The declared type of a column name, when exactly one source table has it.
	find :: proc(tables: []string, declared: []map[string]string, table, name: string) -> (string, bool) {
		found := ""
		count := 0
		for types, i in declared {
			if len(table) > 0 && !strings.equal_fold(table, tables[i]) && !strings.equal_fold(table, strings.trim_prefix(tables[i], "pg_catalog.")) do continue
			if text, has := types[name]; has {
				found = text
				count += 1
			}
		}
		return found, count == 1
	}

	named := make(map[string]string, len(items), context.temp_allocator)
	star := false
	for item in items {
		if item.star {
			star = true
			continue
		}
		if item.expr == nil do continue
		column, is_column := item.expr^.(Column_Expr)
		if !is_column do continue
		key := strings.to_lower(column.name, context.temp_allocator)
		text, ok := find(tables[:], declared, column.table, key)
		// A qualifier that is an alias, not a table name, finds nothing: try
		// the name alone.
		if !ok && len(column.table) > 0 do text, ok = find(tables[:], declared, "", key)
		if !ok do continue
		out := len(item.alias) > 0 ? item.alias : column.name
		named[strings.to_lower(out, context.temp_allocator)] = text
	}
	for column, i in columns {
		if i >= len(oids) do break
		key := strings.to_lower(column, context.temp_allocator)
		text, ok := named[key]
		if !ok && star do text, ok = find(tables[:], declared, "", key)
		if !ok do continue
		declared_oid, _ := pg_declared_oid(text)
		if text == "INT2VECTOR" do declared_oid = 22
		if text == "OIDVECTOR" do declared_oid = 30
		switch declared_oid {
		case 22, 30:
			if oids[i] != 25 && oids[i] != 20 && oids[i] != 701 do oids[i] = declared_oid
		case 1082, 1083, 114, 3802:
			if oids[i] == 25 do oids[i] = declared_oid
		case 1700:
			if oids[i] == 20 || oids[i] == 701 do oids[i] = 1700
		case 1184:
			if oids[i] == 1114 do oids[i] = 1184
		}
	}
}

// pg_rows_vectorize writes the int2vector and oidvector columns as PostgreSQL
// prints them, numbers apart by a space, where the engine holds an array.
pg_rows_vectorize :: proc(rows: [][]Value, oids: []u32) {
	vector, zoned := false, false
	for oid in oids {
		vector ||= oid == 22 || oid == 30
		zoned ||= oid == 1184
	}
	// A TIMESTAMP WITH TIME ZONE column's values print with their zone: the
	// table keeps the instant, the column says it has a zone.
	if zoned {
		for row in rows {
			for &value, i in row do if i < len(oids) && oids[i] == 1184 && value.kind == .Timestamp do value.scale = 1
		}
	}
	if !vector do return
	for row in rows {
		for &value, i in row {
			if i >= len(oids) || (oids[i] != 22 && oids[i] != 30) || value.kind != .Array do continue
			builder := strings.builder_make()
			for item, k in value.list {
				if k > 0 do strings.write_byte(&builder, ' ')
				strings.write_string(&builder, value_to_text(item))
			}
			value_deep_free(value, context.allocator)
			value = value_string(strings.to_string(builder))
		}
	}
}
