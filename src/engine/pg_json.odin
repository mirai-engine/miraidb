package engine

import "core:strings"

// PostgreSQL's json and jsonb functions and operators a program calls over the
// wire: `#>` and `#>>` (a path of keys), `?` (has the key), `@>` between two
// documents (contains), json(b)_build_object and json(b)_build_array, and the
// text PostgreSQL writes, with a space after `,` and `:`; jsonb also orders an
// object's keys (shorter first, then by bytes) and keeps the last of two equal
// ones, as jsonb stores them. SQLite's jsonb_* functions are its binary JSONB
// and keep their names; these are only the ones it does not have.

pg_json_call :: proc(name: string, args: []Value) -> (Value, Error) {
	switch name {
	case "jsonb_path_json", "jsonb_path_text":
		if len(args) != 2 do return {}, errf(.Invalid_Argument, "#> takes a document and a path")
		if args[0].kind == .Null || args[1].kind == .Null do return value_null(), ERROR_NONE
		doc, ok := json_parse(value_to_text(args[0]), context.temp_allocator)
		if !ok do return {}, errf(.Invalid_Argument, "invalid input syntax for type json")
		path, path_ok := array_parse_text(value_to_text(args[1]), Column_Type{kind = .String})
		if path_ok.kind != .None {
			error_drop(path_ok)
			return {}, errf(.Invalid_Argument, "malformed array literal: \"%s\"", value_to_text(args[1]))
		}
		target := doc
		for key in path.list {
			if key.kind != .String do return value_null(), ERROR_NONE
			found := false
			#partial switch target.kind {
			case .Object:
				for k, i in target.keys do if k == key.s {
					target, found = target.values[i], true
				}
			case .Array:
				index, index_ok := parse_i64_decimal(key.s)
				if index_ok && index < 0 do index += i64(len(target.items))
				if index_ok && index >= 0 && index < i64(len(target.items)) {
					target, found = target.items[index], true
				}
			}
			if !found do return value_null(), ERROR_NONE
		}
		if name == "jsonb_path_text" {
			if target.kind == .Null do return value_null(), ERROR_NONE
			if target.kind == .String do return value_string(strings.clone(target.text)), ERROR_NONE
		}
		return value_json(value_string(pg_json_text(target, true, context.allocator))), ERROR_NONE
	case "jsonb_exists":
		if len(args) != 2 do return {}, errf(.Invalid_Argument, "? takes a document and a key")
		if args[0].kind == .Null || args[1].kind == .Null do return value_null(), ERROR_NONE
		doc, ok := json_parse(value_to_text(args[0]), context.temp_allocator)
		if !ok do return {}, errf(.Invalid_Argument, "invalid input syntax for type json")
		key := value_to_text(args[1])
		#partial switch doc.kind {
		case .Object:
			for k in doc.keys do if k == key do return value_bool(true), ERROR_NONE
		case .Array:
			for item in doc.items do if item.kind == .String && item.text == key do return value_bool(true), ERROR_NONE
		case .String:
			return value_bool(doc.text == key), ERROR_NONE
		}
		return value_bool(false), ERROR_NONE
	case "jsonb_contains":
		if len(args) != 2 do return {}, errf(.Invalid_Argument, "@> takes two documents")
		if args[0].kind == .Null || args[1].kind == .Null do return value_null(), ERROR_NONE
		a, a_ok := json_parse(value_to_text(args[0]), context.temp_allocator)
		b, b_ok := json_parse(value_to_text(args[1]), context.temp_allocator)
		if !a_ok || !b_ok do return {}, errf(.Invalid_Argument, "invalid input syntax for type json")
		return value_bool(pg_json_contains(a, b, true)), ERROR_NONE
	case "jsonb_build_object", "json_build_object":
		if len(args) % 2 != 0 do return {}, errf(.Invalid_Argument, "argument list must have even number of elements")
		count := len(args) / 2
		keys := make([]string, count, context.temp_allocator)
		values := make([]Json_Value, count, context.temp_allocator)
		for i in 0 ..< count {
			if args[i * 2].kind == .Null do return {}, errf(.Invalid_Argument, "argument %d: key must not be null", i * 2 + 1)
			keys[i] = value_to_text(args[i * 2])
			values[i] = json_from_value(args[i * 2 + 1], context.temp_allocator)
		}
		doc := Json_Value{kind = .Object, keys = keys, values = values}
		return value_json(value_string(pg_json_text(doc, name == "jsonb_build_object", context.allocator))), ERROR_NONE
	case "jsonb_build_array", "json_build_array":
		items := make([]Json_Value, len(args), context.temp_allocator)
		for arg, i in args do items[i] = json_from_value(arg, context.temp_allocator)
		doc := Json_Value{kind = .Array, items = items}
		return value_json(value_string(pg_json_text(doc, name == "jsonb_build_array", context.allocator))), ERROR_NONE
	case "to_jsonb":
		if len(args) != 1 do return {}, errf(.Invalid_Argument, "to_jsonb() takes one value")
		if args[0].kind == .Null do return value_null(), ERROR_NONE
		return value_json(value_string(pg_json_text(json_from_value(args[0], context.temp_allocator), true, context.allocator))), ERROR_NONE
	case "pg_jsonb_text", "pg_json_text":
		// What json_agg and jsonb_agg answer: the array json_group_array built,
		// written as PostgreSQL writes it.
		if len(args) != 1 || args[0].kind == .Null do return value_null(), ERROR_NONE
		doc, ok := json_parse(value_to_text(args[0]), context.temp_allocator)
		if !ok do return args[0], ERROR_NONE
		return value_json(value_string(pg_json_text(doc, name == "pg_jsonb_text", context.allocator))), ERROR_NONE
	}
	return {}, errf(.Internal, "unknown json function %s", name)
}

// pg_json_text writes a document as PostgreSQL prints json and jsonb: `, `
// between items and `: ` after a key. `jsonb` orders an object's keys as jsonb
// keeps them and keeps one of two equal keys, the last.
pg_json_text :: proc(doc: Json_Value, jsonb: bool, alloc := context.allocator) -> string {
	b := strings.builder_make(alloc)
	pg_json_write(&b, doc, jsonb)
	return strings.to_string(b)
}

@(private)
pg_json_write :: proc(b: ^strings.Builder, doc: Json_Value, jsonb: bool) {
	#partial switch doc.kind {
	case .Array:
		strings.write_byte(b, '[')
		for item, i in doc.items {
			if i > 0 do strings.write_string(b, ", ")
			pg_json_write(b, item, jsonb)
		}
		strings.write_byte(b, ']')
		return
	case .Object:
		order := make([]int, len(doc.keys), context.temp_allocator)
		for i in 0 ..< len(order) do order[i] = i
		if jsonb {
			// Shorter keys first, then by bytes; an insertion sort is stable, so
			// equal keys keep their order and the last of them is the one written.
			keys := doc.keys
			sorted := make([dynamic]int, 0, len(order), context.temp_allocator)
			for i in order do append(&sorted, i)
			for i := 1; i < len(sorted); i += 1 {
				for j := i; j > 0 && pg_jsonb_key_less(keys[sorted[j]], keys[sorted[j - 1]]); j -= 1 {
					sorted[j], sorted[j - 1] = sorted[j - 1], sorted[j]
				}
			}
			kept := make([dynamic]int, 0, len(sorted), context.temp_allocator)
			for i, n in sorted {
				if n + 1 < len(sorted) && keys[sorted[n + 1]] == keys[i] do continue
				append(&kept, i)
			}
			order = kept[:]
		}
		strings.write_byte(b, '{')
		for i, n in order {
			if n > 0 do strings.write_string(b, ", ")
			pg_json_write(b, Json_Value{kind = .String, text = doc.keys[i]}, jsonb)
			strings.write_string(b, ": ")
			pg_json_write(b, doc.values[i], jsonb)
		}
		strings.write_byte(b, '}')
		return
	}
	json_write_to(b, doc)
}

@(private)
pg_jsonb_key_less :: proc(a, b: string) -> bool {
	if len(a) != len(b) do return len(a) < len(b)
	return a < b
}

// pg_json_contains is jsonb's `@>`: every key of an object in `b` is in `a`
// with a value that contains its value, every element of an array in `b` is
// contained by some element of `a`, and scalars are equal.
pg_json_contains :: proc(a, b: Json_Value, top: bool) -> bool {
	if b.kind == .Array && a.kind == .Array {
		for want in b.items {
			found := false
			for have in a.items do if pg_json_contains(have, want, false) {
				found = true
				break
			}
			if !found do return false
		}
		return true
	}
	// At the top an array contains a scalar it holds, as jsonb's does.
	if top && a.kind == .Array && b.kind != .Array && b.kind != .Object {
		for have in a.items do if pg_json_contains(have, b, false) do return true
		return false
	}
	if a.kind != b.kind do return false
	#partial switch b.kind {
	case .Object:
		for key, i in b.keys {
			found := false
			for k, j in a.keys do if k == key && pg_json_contains(a.values[j], b.values[i], false) {
				found = true
				break
			}
			if !found do return false
		}
		return true
	case .Null:
		return true
	case .Bool:
		return a.boolean == b.boolean
	case .Number:
		return a.number == b.number
	case .String:
		return a.text == b.text
	}
	return false
}
