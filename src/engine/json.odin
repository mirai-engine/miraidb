package engine

// JSON support: a small parser for the text form, the writers the functions
// return, and the dispatcher the expression evaluator calls.
//
// The tree owns its strings and arrays; json_destroy releases them. The text a
// function returns is owned by the caller, like every other SQL result.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Json_Kind :: enum {
	Null,
	Bool,
	Number,
	String,
	Array,
	Object,
}

Json_Value :: struct {
	kind:    Json_Kind,
	boolean: bool,
	number:  f64,
	// is_integer separates 1 from 1.0: the number alone cannot, and a caller
	// asking for the type of a JSON value has to get it back unchanged.
	is_integer: bool,
	// raw is a parsed number's text, which the document gives back as it was
	// written (`1.50` stays `1.50`), as SQLite does; empty for a number that
	// came from a SQL value.
	raw:     string,
	text:    string,
	items:   []Json_Value,
	keys:    []string,
	values:  []Json_Value,
}

Json_Parser :: struct {
	text:   string,
	at:     int,
	alloc:  mem.Allocator,
	failed: bool,
}

json_parse :: proc(text: string, alloc: mem.Allocator) -> (Json_Value, bool) {
	parser := Json_Parser{text = text, alloc = alloc}
	json_skip_space(&parser)
	value := json_parse_value(&parser, 0)
	json_skip_space(&parser)
	if parser.failed || parser.at != len(parser.text) {
		json_destroy(value, alloc)
		return {}, false
	}
	return value, true
}

// json_parse_result is json_parse with the byte position the parse stopped at,
// which is what json_error_position reports (1-based, as SQLite does).
json_parse_result :: proc(text: string, alloc: mem.Allocator) -> (value: Json_Value, ok: bool, position: int) {
	parser := Json_Parser{text = text, alloc = alloc}
	json_skip_space(&parser)
	value = json_parse_value(&parser, 0)
	json_skip_space(&parser)
	if parser.failed || parser.at != len(parser.text) {
		json_destroy(value, alloc)
		return {}, false, parser.at + 1
	}
	return value, true, 0
}

@(private)
json_skip_space :: proc(p: ^Json_Parser) {
	for p.at < len(p.text) {
		switch p.text[p.at] {
		case ' ', '\t', '\n', '\r':
			p.at += 1
		case:
			return
		}
	}
}

@(private)
json_parse_value :: proc(p: ^Json_Parser, depth: int) -> Json_Value {
	if p.failed || depth > JSON_MAX_DEPTH || p.at >= len(p.text) {
		p.failed = true
		return {}
	}
	switch p.text[p.at] {
	case '{':
		return json_parse_object(p, depth)
	case '[':
		return json_parse_array(p, depth)
	case '"':
		text, ok := json_parse_string(p)
		if !ok {
			p.failed = true
			return {}
		}
		return Json_Value{kind = .String, text = text}
	case 't':
		if strings.has_prefix(p.text[p.at:], "true") {
			p.at += 4
			return Json_Value{kind = .Bool, boolean = true}
		}
	case 'f':
		if strings.has_prefix(p.text[p.at:], "false") {
			p.at += 5
			return Json_Value{kind = .Bool, boolean = false}
		}
	case 'n':
		if strings.has_prefix(p.text[p.at:], "null") {
			p.at += 4
			return Json_Value{kind = .Null}
		}
	}
	literal_start := p.at
	number, ok := json_parse_number(p)
	if !ok {
		p.failed = true
		return {}
	}
	// The text says which of the two numbers this is; a point or an exponent
	// makes it a real even when the value happens to be integral.
	literal := p.text[literal_start:p.at]
	integral := true
	for c in literal {
		if c == '.' || c == 'e' || c == 'E' {
			integral = false
			break
		}
	}
	return Json_Value{kind = .Number, number = number, is_integer = integral, raw = strings.clone(literal, p.alloc)}
}

JSON_MAX_DEPTH :: 64

@(private)
json_parse_number :: proc(p: ^Json_Parser) -> (f64, bool) {
	start := p.at
	if p.at < len(p.text) && p.text[p.at] == '-' do p.at += 1
	digits := 0
	for p.at < len(p.text) && p.text[p.at] >= '0' && p.text[p.at] <= '9' {
		p.at += 1
		digits += 1
	}
	if digits == 0 do return 0, false
	if p.at < len(p.text) && p.text[p.at] == '.' {
		p.at += 1
		fraction := 0
		for p.at < len(p.text) && p.text[p.at] >= '0' && p.text[p.at] <= '9' {
			p.at += 1
			fraction += 1
		}
		if fraction == 0 do return 0, false
	}
	if p.at < len(p.text) && (p.text[p.at] == 'e' || p.text[p.at] == 'E') {
		p.at += 1
		if p.at < len(p.text) && (p.text[p.at] == '+' || p.text[p.at] == '-') do p.at += 1
		exponent := 0
		for p.at < len(p.text) && p.text[p.at] >= '0' && p.text[p.at] <= '9' {
			p.at += 1
			exponent += 1
		}
		if exponent == 0 do return 0, false
	}
	number: f64
	text := p.text[start:p.at]
	if parsed, ok := parse_time_number(text); ok {
		number = parsed
	} else if parsed_f64, ok_f64 := strconv.parse_f64(text); ok_f64 {
		// A literal past an i64 is still a JSON number.
		number = parsed_f64
	} else {
		// Past the range of a double it is infinity, as SQLite reads 1e400.
		number = sqlite_text_to_real(text)
	}
	return number, true
}

@(private)
json_parse_string :: proc(p: ^Json_Parser) -> (string, bool) {
	if p.at >= len(p.text) || p.text[p.at] != '"' do return "", false
	p.at += 1
	builder := strings.builder_make(p.alloc)
	for p.at < len(p.text) {
		c := p.text[p.at]
		if c == '"' {
			p.at += 1
			return strings.to_string(builder), true
		}
		if c == '\\' {
			p.at += 1
			if p.at >= len(p.text) do break
			escape := p.text[p.at]
			p.at += 1
			switch escape {
			case '"':
				strings.write_byte(&builder, '"')
			case '\\':
				strings.write_byte(&builder, '\\')
			case '/':
				strings.write_byte(&builder, '/')
			case 'b':
				strings.write_byte(&builder, 8)
			case 'f':
				strings.write_byte(&builder, 12)
			case 'n':
				strings.write_byte(&builder, '\n')
			case 'r':
				strings.write_byte(&builder, '\r')
			case 't':
				strings.write_byte(&builder, '\t')
			case 'u':
				if p.at + 4 > len(p.text) do break
				code := u32(0)
				for i in 0 ..< 4 {
					digit, digit_ok := sql_hex_digit(p.text[p.at + i])
					if !digit_ok {
						strings.builder_destroy(&builder)
						return "", false
					}
					code = code << 4 | u32(digit)
				}
				p.at += 4
				// A high surrogate pairs with the following \u escape.
				if code >= 0xD800 && code <= 0xDBFF && p.at + 6 <= len(p.text) &&
				   p.text[p.at] == '\\' && p.text[p.at + 1] == 'u' {
					low := u32(0)
					valid := true
					for i in 0 ..< 4 {
						digit, digit_ok := sql_hex_digit(p.text[p.at + 2 + i])
						if !digit_ok {
							valid = false
							break
						}
						low = low << 4 | u32(digit)
					}
					if valid && low >= 0xDC00 && low <= 0xDFFF {
						code = 0x10000 + (code - 0xD800) << 10 + (low - 0xDC00)
						p.at += 6
					}
				}
				strings.write_rune(&builder, rune(code))
			case:
				strings.builder_destroy(&builder)
				return "", false
			}
			continue
		}
		if c < 0x20 {
			strings.builder_destroy(&builder)
			return "", false
		}
		// Copy a whole UTF-8 sequence.
		size := utf8.rune_size(rune(p.text[p.at])) if p.text[p.at] < 0x80 else utf8_char_size(p.text[p.at])
		strings.write_string(&builder, p.text[p.at:min(p.at + size, len(p.text))])
		p.at += size
	}
	strings.builder_destroy(&builder)
	return "", false
}

@(private)
utf8_char_size :: proc(lead: u8) -> int {
	switch {
	case lead < 0x80:
		return 1
	case lead >> 5 == 0b110:
		return 2
	case lead >> 4 == 0b1110:
		return 3
	case lead >> 3 == 0b11110:
		return 4
	}
	return 1
}

@(private)
json_parse_array :: proc(p: ^Json_Parser, depth: int) -> Json_Value {
	p.at += 1 // '['
	items := make([dynamic]Json_Value, 0, 4, p.alloc)
	json_skip_space(p)
	if p.at < len(p.text) && p.text[p.at] == ']' {
		p.at += 1
		return Json_Value{kind = .Array, items = items[:]}
	}
	for {
		json_skip_space(p)
		item := json_parse_value(p, depth + 1)
		if p.failed {
			return Json_Value{kind = .Array, items = items[:]}
		}
		append(&items, item)
		json_skip_space(p)
		if p.at >= len(p.text) {
			p.failed = true
			return Json_Value{kind = .Array, items = items[:]}
		}
		if p.text[p.at] == ',' {
			p.at += 1
			continue
		}
		if p.text[p.at] == ']' {
			p.at += 1
			return Json_Value{kind = .Array, items = items[:]}
		}
		p.failed = true
		return Json_Value{kind = .Array, items = items[:]}
	}
}

@(private)
json_parse_object :: proc(p: ^Json_Parser, depth: int) -> Json_Value {
	p.at += 1 // '{'
	keys := make([dynamic]string, 0, 4, p.alloc)
	values := make([dynamic]Json_Value, 0, 4, p.alloc)
	json_skip_space(p)
	if p.at < len(p.text) && p.text[p.at] == '}' {
		p.at += 1
		return Json_Value{kind = .Object, keys = keys[:], values = values[:]}
	}
	for {
		json_skip_space(p)
		key, key_ok := json_parse_string(p)
		if !key_ok {
			p.failed = true
			return Json_Value{kind = .Object, keys = keys[:], values = values[:]}
		}
		json_skip_space(p)
		if p.at >= len(p.text) || p.text[p.at] != ':' {
			p.failed = true
			return Json_Value{kind = .Object, keys = keys[:], values = values[:]}
		}
		p.at += 1
		json_skip_space(p)
		value := json_parse_value(p, depth + 1)
		if p.failed {
			return Json_Value{kind = .Object, keys = keys[:], values = values[:]}
		}
		append(&keys, key)
		append(&values, value)
		json_skip_space(p)
		if p.at >= len(p.text) {
			p.failed = true
			return Json_Value{kind = .Object, keys = keys[:], values = values[:]}
		}
		if p.text[p.at] == ',' {
			p.at += 1
			continue
		}
		if p.text[p.at] == '}' {
			p.at += 1
			return Json_Value{kind = .Object, keys = keys[:], values = values[:]}
		}
		p.failed = true
		return Json_Value{kind = .Object, keys = keys[:], values = values[:]}
	}
}

json_destroy :: proc(value: Json_Value, alloc: mem.Allocator) {
	#partial switch value.kind {
	case .Number:
		if len(value.raw) > 0 do delete(value.raw, alloc)
	case .String:
		delete(value.text, alloc)
	case .Array:
		for item in value.items do json_destroy(item, alloc)
		delete(value.items, alloc)
	case .Object:
		for key in value.keys do delete(key, alloc)
		for item in value.values do json_destroy(item, alloc)
		delete(value.keys, alloc)
		delete(value.values, alloc)
	}
}

// --- Writing ---------------------------------------------------------------

json_write :: proc(value: Json_Value, alloc: mem.Allocator) -> string {
	builder := strings.builder_make(alloc)
	json_write_to(&builder, value)
	return strings.to_string(builder)
}

json_write_to :: proc(b: ^strings.Builder, value: Json_Value) {
	switch value.kind {
	case .Null:
		strings.write_string(b, "null")
	case .Bool:
		strings.write_string(b, value.boolean ? "true" : "false")
	case .Number:
		if len(value.raw) > 0 {
			strings.write_string(b, value.raw)
		} else if value.is_integer && math.abs(value.number) < 9.2e18 {
			fmt.sbprintf(b, "%d", i64(value.number))
		} else if math.is_nan(value.number) {
			strings.write_string(b, "null")
		} else if math.is_inf(value.number) {
			// SQLite writes an infinity as a number too large to read back.
			strings.write_string(b, value.number > 0 ? "9.0e+999" : "-9.0e+999")
		} else {
			// A real as SQLite writes one: 1.0e+20, 1.0e-05, 100.0.
			strings.write_string(b, sqlite_real_text(value.number, context.temp_allocator))
		}
	case .String:
		json_write_string(b, value.text)
	case .Array:
		strings.write_byte(b, '[')
		for item, i in value.items {
			if i > 0 do strings.write_byte(b, ',')
			json_write_to(b, item)
		}
		strings.write_byte(b, ']')
	case .Object:
		strings.write_byte(b, '{')
		for key, i in value.keys {
			if i > 0 do strings.write_byte(b, ',')
			json_write_string(b, key)
			strings.write_byte(b, ':')
			json_write_to(b, value.values[i])
		}
		strings.write_byte(b, '}')
	}
}

json_write_string :: proc(b: ^strings.Builder, text: string) {
	strings.write_byte(b, '"')
	at := 0
	for at < len(text) {
		c := text[at]
		if c < 0x80 {
			switch c {
			case '"':
				strings.write_string(b, "\\\"")
			case '\\':
				strings.write_string(b, "\\\\")
			case '\n':
				strings.write_string(b, "\\n")
			case '\r':
				strings.write_string(b, "\\r")
			case '\t':
				strings.write_string(b, "\\t")
			case:
				if c < 0x20 {
					fmt.sbprintf(b, "\\u%04x", c)
				} else {
					strings.write_byte(b, c)
				}
			}
			at += 1
			continue
		}
		// A valid multi-byte character goes out as it came; a byte that is not
		// part of one is escaped, so a document is always valid JSON (D32).
		_, size := utf8.decode_rune_in_string(text[at:])
		if size <= 1 {
			fmt.sbprintf(b, "\\u%04x", rune(c))
			at += 1
			continue
		}
		strings.write_string(b, text[at:at + size])
		at += size
	}
	strings.write_byte(b, '"')
}

// --- Conversion between SQL values and JSON --------------------------------

json_from_value :: proc(value: Value, alloc: mem.Allocator) -> Json_Value {
	#partial switch value.kind {
	case .Null, .Default:
		return Json_Value{kind = .Null}
	case .Bool:
		return Json_Value{kind = .Bool, boolean = value.b}
	case .Int:
		// The digits are kept: a double has no room for every 64-bit integer.
		return Json_Value{kind = .Number, number = f64(value.i), is_integer = true, raw = fmt.aprintf("%d", value.i, allocator = alloc)}
	case .Uint:
		return Json_Value{kind = .Number, number = f64(value.u), is_integer = true, raw = fmt.aprintf("%d", value.u, allocator = alloc)}
	case .Float:
		return Json_Value{kind = .Number, number = value.f}
	case .Decimal:
		// Its digits, scale included: to_json(1.50) is 1.50 in PostgreSQL.
		return Json_Value{kind = .Number, number = decimal_to_f64(value), raw = strings.clone(decimal_text(value), alloc)}
	case .String:
		// Text a JSON function produced is JSON, not a string to quote.
		if value.subtype == JSON_SUBTYPE {
			if doc, ok := json_parse(value.s, alloc); ok do return doc
		}
		return Json_Value{kind = .String, text = strings.clone(value.s, alloc)}
	case .Bytes:
		if doc, ok := jsonb_decode(value.bytes, alloc); ok do return doc
	}
	text := value_format(value, alloc)
	return Json_Value{kind = .String, text = text}
}

json_to_value :: proc(value: Json_Value, alloc: mem.Allocator) -> Value {
	#partial switch value.kind {
	case .Null:
		return value_null()
	case .Bool:
		return value_bool(value.boolean)
	case .Number:
		if value.is_integer {
			// From its digits when it has them; one past 64 bits is a real, as
			// SQLite reads it (it wrapped to the smallest integer).
			if len(value.raw) > 0 {
				digits := value.raw[0] == '+' ? value.raw[1:] : value.raw
				if number, ok := parse_i64_decimal(digits); ok do return value_int(number)
				return value_float(sqlite_text_to_real(value.raw))
			}
			if value.number >= -9223372036854775808.0 && value.number < 9223372036854775808.0 do return value_int(i64(value.number))
		}
		return value_float(value.number)
	case .String:
		return value_string(strings.clone(value.text, alloc))
	}
	text := json_write(value, alloc)
	return value_string(text)
}

// --- Paths -----------------------------------------------------------------

// json_path_find resolves a JSON path such as `$.a[0].b` against a value.
// json_path_valid reports a path SQLite reads; one it does not is an error
// ("bad JSON path"), not a value that is not there.
json_path_valid :: proc(path: string) -> bool {
	_, ok := json_path_segments(path)
	return ok
}

json_path_find :: proc(root: Json_Value, path: string) -> (Json_Value, bool) {
	segments, ok := json_path_segments(path)
	if !ok do return {}, false
	current := root
	for segment in segments {
		if segment.is_index {
			if current.kind != .Array do return {}, false
			slot, slot_ok := json_segment_slot(segment, len(current.items))
			if !slot_ok || slot >= len(current.items) do return {}, false
			current = current.items[slot]
			continue
		}
		if current.kind != .Object do return {}, false
		member := json_member(current, segment.name)
		if member < 0 do return {}, false
		current = current.values[member]
	}
	return current, true
}

// json_member is the place of `name` among an object's keys, the last one
// when a key repeats, as SQLite finds it; -1 when it is not there. Keys
// compare as they are written: "A" is not "a".
@(private)
json_member :: proc(object: Json_Value, name: string) -> int {
	found := -1
	for key, i in object.keys do if key == name do found = i
	return found
}

// json_path_segments reads a path into its steps: `.key`, `."any key"`,
// `[N]`, `[#]`, `[#-N]` (and `["key"]`), after the `$` every path starts with,
// as SQLite requires (`->` adds it to a bare key). `start` of each is where it
// begins in the trimmed path.
json_path_segments :: proc(path: string) -> (segments: []Json_Segment, ok: bool) {
	trimmed := strings.trim_space(path)
	out := make([dynamic]Json_Segment, 0, 4, context.temp_allocator)
	if len(trimmed) == 0 || trimmed[0] != '$' do return nil, false
	at := 1
	for at < len(trimmed) {
		start := at
		switch trimmed[at] {
		case '.':
			at += 1
			if at < len(trimmed) && trimmed[at] == '"' {
				at += 1
				name_start := at
				for at < len(trimmed) && trimmed[at] != '"' do at += 1
				if at >= len(trimmed) do return nil, false
				append(&out, Json_Segment{name = trimmed[name_start:at], start = start})
				at += 1
				continue
			}
			name_start := at
			for at < len(trimmed) && trimmed[at] != '.' && trimmed[at] != '[' do at += 1
			if at == name_start do return nil, false
			append(&out, Json_Segment{name = trimmed[name_start:at], start = start})
		case '[':
			at += 1
			if at < len(trimmed) && trimmed[at] == '"' {
				at += 1
				name_start := at
				for at < len(trimmed) && trimmed[at] != '"' do at += 1
				if at + 1 >= len(trimmed) || trimmed[at + 1] != ']' do return nil, false
				append(&out, Json_Segment{name = trimmed[name_start:at], start = start})
				at += 2
				continue
			}
			slot_start := at
			for at < len(trimmed) && trimmed[at] != ']' do at += 1
			if at >= len(trimmed) do return nil, false
			slot := trimmed[slot_start:at]
			at += 1
			if strings.has_prefix(slot, "#") {
				back := 0
				if len(slot) > 1 {
					if slot[1] != '-' do return nil, false
					parsed, parsed_ok := parse_i64_decimal(slot[2:])
					if !parsed_ok || parsed < 0 do return nil, false
					back = int(parsed)
				}
				append(&out, Json_Segment{is_index = true, index = back, from_end = true, start = start})
				continue
			}
			index, index_ok := parse_i64_decimal(slot)
			if !index_ok || index < 0 || slot[0] == '+' || slot[0] == '-' do return nil, false
			append(&out, Json_Segment{is_index = true, index = int(index), start = start})
		case:
			return nil, false
		}
	}
	return out[:], true
}

// --- Functions -------------------------------------------------------------

json_type_name :: proc(value: Json_Value) -> string {
	#partial switch value.kind {
	case .Null:
		return "null"
	case .Bool:
		return value.boolean ? "true" : "false"
	case .Number:
		return value.is_integer ? "integer" : "real"
	case .String:
		return "text"
	case .Array:
		return "array"
	case .Object:
		return "object"
	}
	return "null"
}

// json_call runs a JSON function. It reports false when the name is not one of
// them, and returns a NULL value for invalid input or a missing path.
json_call :: proc(name: string, given: []Value) -> (Value, bool, Error) {
	args := given
	if !json_call_name(name) do return {}, false, ERROR_NONE
	// jsonb_X answers what json_X answers, as JSONB.
	if len(name) >= 5 && strings.equal_fold(name[:5], "jsonb") {
		plain := strings.concatenate({"json", name[5:]}, context.temp_allocator)
		if strings.equal_fold(plain, "json_extract") do return jsonb_extract_call(args)
		result, _, err := json_call(plain, args)
		if err.kind != .None do return {}, true, err
		encoded, encode_err := jsonb_from_text(result)
		if result.kind == .String do delete(result.s)
		return encoded, true, encode_err
	}
	// A document given as JSONB reads as the JSON it holds; another BLOB is
	// not a document.
	documents_ok: bool
	args, documents_ok = json_documents_as_text(name, args)
	if !documents_ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
	if strings.equal_fold(name, "json_array_insert") do return json_array_insert_call(args)
	if strings.equal_fold(name, "json_set") || strings.equal_fold(name, "json_replace") ||
	   strings.equal_fold(name, "json_remove") || strings.equal_fold(name, "json_insert") {
		return json_mutation(name, args)
	}
	if strings.equal_fold(name, "json_patch") {
		return json_patch_call(args)
	}
	if strings.equal_fold(name, "json_pretty") {
		if len(args) < 1 || len(args) > 2 do return {}, true, errf(.Invalid_Argument, "json_pretty() takes one or two arguments")
		if args[0].kind != .String do return value_null(), true, ERROR_NONE
		doc, ok := json_parse(args[0].s, context.temp_allocator)
		if !ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
		defer json_destroy(doc, context.temp_allocator)
		indent := "    "
		if len(args) == 2 {
			if args[1].kind == .String do indent = args[1].s
		}
		builder := strings.builder_make(context.allocator)
		json_pretty_write(&builder, doc, indent, 0)
		return value_string(strings.clone(strings.to_string(builder), context.allocator)), true, ERROR_NONE
	}
	if strings.equal_fold(name, "json_error_position") {
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "json_error_position() takes one argument")
		if args[0].kind != .String do return value_int(0), true, ERROR_NONE
		doc, ok, position := json_parse_result(args[0].s, context.temp_allocator)
		if ok {
			json_destroy(doc, context.temp_allocator)
			return value_int(0), true, ERROR_NONE
		}
		return value_int(i64(position)), true, ERROR_NONE
	}
	if len(args) > 0 && args[0].kind == .Null && !strings.equal_fold(name, "json_array") &&
	   !strings.equal_fold(name, "json_object") && !strings.equal_fold(name, "json_quote") && !strings.equal_fold(name, "json_valid") {
		return value_null(), true, ERROR_NONE
	}
	switch strings.to_lower(name, context.temp_allocator) {
	case "json_valid":
		// json_valid(X, FLAGS): bit 1 and 2 accept text (RFC 8259, JSON5),
		// 4 and 8 a JSONB blob; the default is 1, as SQLite reads it.
		if len(args) != 1 && len(args) != 2 do return {}, true, errf(.Invalid_Argument, "json_valid() takes one or two arguments")
		flags := i64(1)
		if len(args) == 2 {
			// The flags are read as sqlite3_value_int reads them (NULL is 0,
			// out of range).
			flag_value := args[1]
			#partial switch flag_value.kind {
			case .Float:
				flag_value = value_int(sqlite_real_to_int(flag_value.f))
			case .String, .Bytes:
				flag_value = value_int(sqlite_text_to_int(flag_value.kind == .Bytes ? string(flag_value.bytes) : flag_value.s))
			}
			parsed, parsed_ok := value_to_i64(flag_value)
			if !parsed_ok || parsed < 1 || parsed > 15 {
				return {}, true, errf(.Invalid_Argument, "FLAGS parameter to json_valid() must be between 1 and 15")
			}
			flags = parsed
		}
		// The flags are checked first: NULL is NULL only with good ones.
		#partial switch args[0].kind {
		case .Null:
			return value_null(), true, ERROR_NONE
		case .String:
			if flags & 3 == 0 do return value_int(0), true, ERROR_NONE
			doc, ok := json_parse(args[0].s, context.temp_allocator)
			if ok do json_destroy(doc, context.temp_allocator)
			return value_int(ok ? 1 : 0), true, ERROR_NONE
		case .Bytes:
			if flags & 0xc != 0 {
				if doc, ok := jsonb_decode(args[0].bytes, context.temp_allocator); ok {
					json_destroy(doc, context.temp_allocator)
					return value_int(1), true, ERROR_NONE
				}
			}
			// A blob that is no JSONB is read as the text its bytes spell.
			if flags & 3 == 0 do return value_int(0), true, ERROR_NONE
			doc, ok := json_parse(string(args[0].bytes), context.temp_allocator)
			if ok do json_destroy(doc, context.temp_allocator)
			return value_int(ok ? 1 : 0), true, ERROR_NONE
		}
		return value_int(0), true, ERROR_NONE
	case "json":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "json() takes one argument")
		if args[0].kind != .String do return {}, true, errf(.Invalid_Type, "json() expects text")
		doc, ok := json_parse(args[0].s, context.allocator)
		if !ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
		text := json_write(doc, context.allocator)
		json_destroy(doc, context.allocator)
		return value_string(text), true, ERROR_NONE
	case "json_type":
		if len(args) != 1 && len(args) != 2 do return {}, true, errf(.Invalid_Argument, "json_type() takes one or two arguments")
		if args[0].kind != .String do return {}, true, errf(.Invalid_Type, "json_type() expects text")
		doc, ok := json_parse(args[0].s, context.allocator)
		if !ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
		defer json_destroy(doc, context.allocator)
		target := doc
		if len(args) == 2 {
			if args[1].kind != .String do return value_null(), true, ERROR_NONE
			if !json_path_valid(args[1].s) do return {}, true, errf(.Invalid_Argument, "bad JSON path: '%s'", args[1].s)
			found: bool
			target, found = json_path_find(doc, args[1].s)
			if !found do return value_null(), true, ERROR_NONE
		}
		return value_string(strings.clone(json_type_name(target), context.allocator)), true, ERROR_NONE
	case "json_extract":
		// Without a path there is nothing to extract: NULL, as SQLite answers
		// before reading the document.
		if len(args) < 2 do return value_null(), true, ERROR_NONE
		if args[0].kind != .String do return {}, true, errf(.Invalid_Type, "json_extract() expects text")
		doc, ok := json_parse(args[0].s, context.allocator)
		if !ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
		defer json_destroy(doc, context.allocator)
		if len(args) == 2 {
			if args[1].kind != .String do return value_null(), true, ERROR_NONE
			if !json_path_valid(args[1].s) do return {}, true, errf(.Invalid_Argument, "bad JSON path: '%s'", args[1].s)
			target, found := json_path_find(doc, args[1].s)
			if !found do return value_null(), true, ERROR_NONE
			// An array or an object comes back as JSON text with the subtype.
			result := json_to_value(target, context.allocator)
			if target.kind == .Array || target.kind == .Object do result = value_json(result)
			return result, true, ERROR_NONE
		}
		// Several paths produce a JSON array of the results.
		items := make([dynamic]Json_Value, 0, len(args) - 1, context.temp_allocator)
		for path in args[1:] {
			if path.kind != .String do return value_null(), true, ERROR_NONE
			if !json_path_valid(path.s) do return {}, true, errf(.Invalid_Argument, "bad JSON path: '%s'", path.s)
			target, found := json_path_find(doc, path.s)
			append(&items, Json_Value{kind = .Null} if !found else target)
		}
		return value_json(value_string(json_write(Json_Value{kind = .Array, items = items[:]}, context.allocator))), true, ERROR_NONE
	case "json_arrow", "json_arrow_value":
		// `doc -> x` and `doc ->> x`. A path starting with `$` is a path; any other
		// text is one object key and an integer one array slot, as SQLite reads them.
		if len(args) != 2 do return {}, true, errf(.Invalid_Argument, "-> takes a document and a path")
		if args[0].kind != .String || args[1].kind == .Null do return value_null(), true, ERROR_NONE
		doc, ok := json_parse(args[0].s, context.allocator)
		if !ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
		defer json_destroy(doc, context.allocator)
		path: string
		#partial switch args[1].kind {
		case .String:
			path = strings.has_prefix(args[1].s, "$") ? args[1].s : fmt.tprintf("$[\"%s\"]", args[1].s)
		case .Int, .Uint:
			path = fmt.tprintf("$[%s]", value_format(args[1], context.temp_allocator))
			// A negative slot counts back from the end, as `[#-N]` does.
			if args[1].kind == .Int && args[1].i < 0 do path = fmt.tprintf("$[#%d]", args[1].i)
		case:
			return value_null(), true, ERROR_NONE
		}
		target, found := json_path_find(doc, path)
		if !found do return value_null(), true, ERROR_NONE
		if strings.equal_fold(name, "json_arrow") {
			return value_json(value_string(json_write(target, context.allocator))), true, ERROR_NONE
		}
		return json_to_value(target, context.allocator), true, ERROR_NONE
	case "json_array_length":
		if len(args) != 1 && len(args) != 2 do return {}, true, errf(.Invalid_Argument, "json_array_length() takes one or two arguments")
		if args[0].kind != .String do return {}, true, errf(.Invalid_Type, "json_array_length() expects text")
		doc, ok := json_parse(args[0].s, context.temp_allocator)
		if !ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
		defer json_destroy(doc, context.temp_allocator)
		target := doc
		if len(args) == 2 {
			if args[1].kind != .String do return value_null(), true, ERROR_NONE
			if !json_path_valid(args[1].s) do return {}, true, errf(.Invalid_Argument, "bad JSON path: '%s'", args[1].s)
			found: bool
			target, found = json_path_find(doc, args[1].s)
			if !found do return value_null(), true, ERROR_NONE
		}
		if target.kind != .Array do return value_int(0), true, ERROR_NONE
		return value_int(i64(len(target.items))), true, ERROR_NONE
	case "json_array":
		items := make([]Json_Value, len(args), context.temp_allocator)
		for arg, i in args do items[i] = json_from_value(arg, context.temp_allocator)
		text := json_write(Json_Value{kind = .Array, items = items}, context.allocator)
		return value_string(text), true, ERROR_NONE
	case "json_object":
		if len(args) % 2 != 0 do return {}, true, errf(.Invalid_Argument, "json_object() takes key/value pairs")
		count := len(args) / 2
		keys := make([]string, count, context.temp_allocator)
		values := make([]Json_Value, count, context.temp_allocator)
		for i in 0 ..< count {
			key := args[i * 2]
			if key.kind != .String do return {}, true, errf(.Invalid_Type, "json_object() keys must be text")
			keys[i] = key.s
			values[i] = json_from_value(args[i * 2 + 1], context.temp_allocator)
		}
		text := json_write(Json_Value{kind = .Object, keys = keys, values = values}, context.allocator)
		return value_string(text), true, ERROR_NONE
	case "json_quote":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "json_quote() takes one argument")
		item := json_from_value(args[0], context.temp_allocator)
		return value_string(json_write(item, context.allocator)), true, ERROR_NONE
	}
	return {}, false, ERROR_NONE
}

// json_call_name reports whether a function name belongs to the JSON family.
json_call_name :: proc(name: string) -> bool {
	for candidate in ([]string{"json", "json_arrow", "json_arrow_value", "json_valid", "json_type", "json_extract", "json_array", "json_object", "json_quote", "json_array_length", "json_set", "json_replace", "json_remove", "json_insert", "json_patch", "json_pretty", "json_error_position", "json_array_insert", "jsonb", "jsonb_array", "jsonb_array_insert", "jsonb_extract", "jsonb_insert", "jsonb_object", "jsonb_patch", "jsonb_remove", "jsonb_replace", "jsonb_set"}) {
		if strings.equal_fold(name, candidate) do return true
	}
	return false
}

// --- Mutation --------------------------------------------------------------

Json_Segment :: struct {
	is_index: bool,
	name:     string,
	index:    int,
	// from_end is `[#-n]` (index is n) or `[#]` (n is 0): the slot counts back
	// from the array's length.
	from_end: bool,
	// start is where the step begins in its path (json_path_segments).
	start:    int,
}

// json_slot reads an array slot of a path against the array's length: `N`,
// `#` (one past the last element) or `#-N`. A slot before the first element is
// not one.
@(private)
json_slot :: proc(text: string, length: int) -> (int, bool) {
	if strings.has_prefix(text, "#") {
		if len(text) == 1 do return length, true
		if text[1] != '-' do return 0, false
		back, ok := strconv.parse_int(text[2:], 10)
		if !ok || back < 0 || back > length do return 0, false
		return length - back, true
	}
	index, ok := strconv.parse_int(text, 10)
	if !ok || index < 0 do return 0, false
	return index, true
}

// json_segment_slot is a segment's slot in an array of `length` elements.
@(private)
json_segment_slot :: proc(segment: Json_Segment, length: int) -> (int, bool) {
	if !segment.from_end do return segment.index, true
	if segment.index > length do return 0, false
	return length - segment.index, true
}

// json_path_split separates the parent path from the last segment: object keys
// and array slots are the only things a mutator can reach.
json_path_split :: proc(path: string) -> (parent: string, last: Json_Segment, ok: bool) {
	segments, segments_ok := json_path_segments(path)
	if !segments_ok || len(segments) == 0 do return "", {}, false
	trimmed := strings.trim_space(path)
	last = segments[len(segments) - 1]
	return trimmed[:last.start], last, true
}

// json_path_find_ptr resolves a path to a pointer inside the tree, so mutators
// can change the value in place (the containers are slices).
json_path_find_ptr :: proc(root: ^Json_Value, path: string) -> (^Json_Value, bool) {
	segments, ok := json_path_segments(path)
	if !ok do return nil, false
	current := root
	for segment in segments {
		if segment.is_index {
			if current.kind != .Array do return nil, false
			slot, slot_ok := json_segment_slot(segment, len(current.items))
			if !slot_ok || slot >= len(current.items) do return nil, false
			current = &current.items[slot]
			continue
		}
		if current.kind != .Object do return nil, false
		member := json_member(current^, segment.name)
		if member < 0 do return nil, false
		current = &current.values[member]
	}
	return current, true
}

// json_set_path writes a value at a path. With replace_only, a missing path is
// an error unless it already exists (json_replace).
// Json_Set_Mode is what a mutator does when the path is already there.
Json_Set_Mode :: enum u8 {
	// Set replaces an existing value and appends one that is not there.
	Set,
	// Replace_Only leaves a path that is not there alone.
	Replace_Only,
	// Insert_Only leaves a path that is there alone.
	Insert_Only,
}

json_set_path :: proc(
	root: ^Json_Value,
	path: string,
	new_value: Json_Value,
	mode: Json_Set_Mode,
	alloc: mem.Allocator,
) -> (applied: bool, well_formed: bool) {
	// As SQLite does it: a missing member (or the slot just past an array's
	// end) is created, with the objects and arrays the rest of the path needs;
	// a path that cannot be reached (a slot further out, a step into a scalar)
	// leaves the document as it is. Only a path that is not one is an error.
	segments, ok := json_path_segments(path)
	if !ok do return false, false
	if len(segments) == 0 {
		if mode == .Insert_Only do return false, true
		json_destroy(root^, alloc)
		root^ = new_value
		return true, true
	}
	// What is created after step `i`: each later array step has to be the
	// first slot of the empty array made for it.
	creatable :: proc(segments: []Json_Segment, i: int) -> bool {
		for segment in segments[i + 1:] {
			if segment.is_index && segment.index != 0 do return false
		}
		return true
	}
	container_for :: proc(next: Json_Segment) -> Json_Value {
		return Json_Value{kind = next.is_index ? .Array : .Object}
	}
	current := root
	for segment, i in segments {
		last := i == len(segments) - 1
		if segment.is_index {
			if current.kind != .Array do return false, true
			slot, slot_ok := json_segment_slot(segment, len(current.items))
			if !slot_ok do return false, true
			if slot < len(current.items) {
				if !last {
					current = &current.items[slot]
					continue
				}
				if mode == .Insert_Only do return false, true
				json_destroy(current.items[slot], alloc)
				current.items[slot] = new_value
				return true, true
			}
			if slot > len(current.items) || mode == .Replace_Only || !creatable(segments, i) do return false, true
			grown := make([]Json_Value, len(current.items) + 1, alloc)
			copy(grown, current.items)
			grown[len(current.items)] = last ? new_value : container_for(segments[i + 1])
			delete(current.items, alloc)
			current.items = grown
			if last do return true, true
			current = &current.items[len(current.items) - 1]
			continue
		}
		if current.kind != .Object do return false, true
		member := json_member(current^, segment.name)
		if member >= 0 {
			if !last {
				current = &current.values[member]
				continue
			}
			if mode == .Insert_Only do return false, true
			json_destroy(current.values[member], alloc)
			current.values[member] = new_value
			return true, true
		}
		if mode == .Replace_Only || !creatable(segments, i) do return false, true
		keys := make([]string, len(current.keys) + 1, alloc)
		copy(keys, current.keys)
		keys[len(current.keys)] = strings.clone(segment.name, alloc)
		values := make([]Json_Value, len(current.values) + 1, alloc)
		copy(values, current.values)
		values[len(current.values)] = last ? new_value : container_for(segments[i + 1])
		delete(current.keys, alloc)
		delete(current.values, alloc)
		current.keys = keys
		current.values = values
		if last do return true, true
		current = &current.values[len(current.values) - 1]
	}
	return false, true
}

// json_remove_path drops the value a path names.
json_remove_path :: proc(root: ^Json_Value, path: string, alloc: mem.Allocator) -> bool {
	parent_path, last, split_ok := json_path_split(path)
	if !split_ok do return false
	parent, parent_ok := json_path_find_ptr(root, parent_path)
	if !parent_ok do return false
	if last.is_index {
		if parent.kind != .Array do return false
		slot, slot_ok := json_segment_slot(last, len(parent.items))
		if !slot_ok || slot >= len(parent.items) do return false
		json_destroy(parent.items[slot], alloc)
		for i in slot ..< len(parent.items) - 1 do parent.items[i] = parent.items[i + 1]
		parent.items = parent.items[:len(parent.items) - 1]
		return true
	}
	if parent.kind != .Object do return false
	i := json_member(parent^, last.name)
	if i < 0 do return false
	delete(parent.keys[i], alloc)
	json_destroy(parent.values[i], alloc)
	for j in i ..< len(parent.values) - 1 {
		parent.keys[j] = parent.keys[j + 1]
		parent.values[j] = parent.values[j + 1]
	}
	parent.keys = parent.keys[:len(parent.keys) - 1]
	parent.values = parent.values[:len(parent.values) - 1]
	return true
}

// json_mutation runs json_set, json_replace and json_remove.
json_mutation :: proc(name: string, args: []Value) -> (Value, bool, Error) {
	// With the document alone it comes back as it is, written again.
	if len(args) < 1 do return {}, true, errf(.Invalid_Argument, "%s() needs a document", name)
	setting := !strings.equal_fold(name, "json_remove")
	if setting && (len(args) - 1) % 2 != 0 {
		return {}, true, errf(.Invalid_Argument, "json_%s() needs an odd number of arguments", name[5:])
	}
	if args[0].kind == .Null do return value_null(), true, ERROR_NONE
	if args[0].kind != .String do return {}, true, errf(.Invalid_Type, "%s() expects text", name)
	doc, ok := json_parse(args[0].s, context.allocator)
	if !ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
	if strings.equal_fold(name, "json_remove") {
		for path in args[1:] {
			if path.kind != .String do break
			json_remove_path(&doc, path.s, context.allocator)
		}
	} else {
		mode: Json_Set_Mode = .Set
		if strings.equal_fold(name, "json_replace") do mode = .Replace_Only
		if strings.equal_fold(name, "json_insert") do mode = .Insert_Only
		for i := 1; i + 1 < len(args); i += 2 {
			path := args[i]
			// A pair whose path is NULL changes nothing; the next ones still do.
			if path.kind != .String do continue
			proposed := json_from_value(args[i + 1], context.allocator)
			applied, well_formed := json_set_path(&doc, path.s, proposed, mode, context.allocator)
			if !applied do json_destroy(proposed, context.allocator)
			if !well_formed {
				json_destroy(doc, context.allocator)
				return {}, true, errf(.Invalid_Argument, "bad JSON path: '%s'", path.s)
			}
		}
	}
	text := json_write(doc, context.allocator)
	json_destroy(doc, context.allocator)
	return value_string(text), true, ERROR_NONE
}

// json_patch_call runs RFC 7396's merge patch: an object in the patch is merged
// into the target, a null removes the key, and anything else replaces the value.
json_patch_call :: proc(args: []Value) -> (Value, bool, Error) {
	if len(args) != 2 do return {}, true, errf(.Invalid_Argument, "json_patch() takes two documents")
	if args[0].kind != .String do return value_null(), true, ERROR_NONE
	// The target is read first: a malformed one is an error beside a NULL
	// patch, as SQLite answers.
	target, target_ok := json_parse(args[0].s, context.allocator)
	if !target_ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
	if args[1].kind != .String {
		json_destroy(target, context.allocator)
		return value_null(), true, ERROR_NONE
	}
	patch, patch_ok := json_parse(args[1].s, context.allocator)
	if !patch_ok {
		json_destroy(target, context.allocator)
		return {}, true, errf(.Invalid_Argument, "malformed JSON")
	}
	json_merge_patch(&target, patch, context.allocator)
	text := json_write(target, context.allocator)
	json_destroy(target, context.allocator)
	return value_string(text), true, ERROR_NONE
}

// json_merge_patch applies `patch` to `target` in place and takes ownership of
// it: a patch that is not an object replaces the target whole.
json_merge_patch :: proc(target: ^Json_Value, patch: Json_Value, alloc: mem.Allocator) {
	if patch.kind != .Object {
		json_destroy(target^, alloc)
		target^ = patch
		return
	}
	if target.kind != .Object {
		json_destroy(target^, alloc)
		target^ = Json_Value{kind = .Object}
	}
	for key, i in patch.keys {
		value := patch.values[i]
		position := -1
		for existing, j in target.keys {
			if strings.equal_fold(existing, key) {
				position = j
				break
			}
		}
		if value.kind == .Null {
			if position >= 0 {
				delete(target.keys[position], alloc)
				json_destroy(target.values[position], alloc)
				for k in position ..< len(target.values) - 1 {
					target.keys[k] = target.keys[k + 1]
					target.values[k] = target.values[k + 1]
				}
				target.keys = target.keys[:len(target.keys) - 1]
				target.values = target.values[:len(target.values) - 1]
			}
			continue
		}
		if position < 0 {
			grown_keys := make([]string, len(target.keys) + 1, alloc)
			copy(grown_keys, target.keys)
			grown_keys[len(target.keys)] = strings.clone(key, alloc)
			grown_values := make([]Json_Value, len(target.values) + 1, alloc)
			copy(grown_values, target.values)
			grown_values[len(target.values)] = value
			delete(target.keys, alloc)
			delete(target.values, alloc)
			target.keys = grown_keys
			target.values = grown_values
			continue
		}
		json_merge_patch(&target.values[position], value, alloc)
	}
}

// json_pretty_write writes a document with one member per line, indented by
// `indent` per level, which is the form SQLite's json_pretty answers.
json_pretty_write :: proc(builder: ^strings.Builder, value: Json_Value, indent: string, depth: int) {
	#partial switch value.kind {
	case .Array:
		if len(value.items) == 0 {
			strings.write_string(builder, "[]")
			return
		}
		strings.write_string(builder, "[\n")
		for item, i in value.items {
			json_pretty_indent(builder, indent, depth + 1)
			json_pretty_write(builder, item, indent, depth + 1)
			if i + 1 < len(value.items) do strings.write_byte(builder, ',')
			strings.write_byte(builder, '\n')
		}
		json_pretty_indent(builder, indent, depth)
		strings.write_byte(builder, ']')
	case .Object:
		if len(value.keys) == 0 {
			strings.write_string(builder, "{}")
			return
		}
		strings.write_string(builder, "{\n")
		for key, i in value.keys {
			json_pretty_indent(builder, indent, depth + 1)
			json_write_string(builder, key)
			strings.write_string(builder, ": ")
			json_pretty_write(builder, value.values[i], indent, depth + 1)
			if i + 1 < len(value.keys) do strings.write_byte(builder, ',')
			strings.write_byte(builder, '\n')
		}
			json_pretty_indent(builder, indent, depth)
		strings.write_byte(builder, '}')
	case .Null, .Bool, .Number, .String:
		strings.write_string(builder, json_write(value, context.temp_allocator))
	}
}

@(private)
json_pretty_indent :: proc(builder: ^strings.Builder, indent: string, depth: int) {
	for _ in 0 ..< depth do strings.write_string(builder, indent)
}

// json_documents_as_text gives the JSON text of every argument a function reads
// as a document (the first, and both of json_patch's) when it is JSONB. A value
// argument stays as it is: json_from_value reads JSONB there.
@(private)
json_documents_as_text :: proc(name: string, args: []Value) -> ([]Value, bool) {
	// json_valid and json_error_position read a BLOB as SQLite does by default:
	// as something other than JSON text.
	for plain in ([]string{"json_array", "json_object", "json_valid", "json_error_position"}) {
		if strings.equal_fold(name, plain) do return args, true
	}
	documents := strings.equal_fold(name, "json_patch") ? 2 : 1
	out: []Value
	for i in 0 ..< min(documents, len(args)) {
		if args[i].kind != .Bytes do continue
		if out == nil {
			out = make([]Value, len(args), context.temp_allocator)
			copy(out, args)
		}
		// A blob that is no JSONB is read as the JSON text its bytes spell,
		// as SQLite reads it.
		doc, ok := jsonb_decode(args[i].bytes, context.temp_allocator)
		out[i] = value_string(ok ? json_write(doc, context.temp_allocator) : string(args[i].bytes))
	}
	return out != nil ? out : args, true
}

// jsonb_extract_call is json_extract answering JSONB: one path gives an array
// or an object as JSONB and anything else as its SQL value; several paths give
// a JSONB array of what each found.
@(private)
jsonb_extract_call :: proc(given: []Value) -> (Value, bool, Error) {
	args, documents_ok := json_documents_as_text("jsonb_extract", given)
	if !documents_ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
	if len(args) < 2 do return value_null(), true, ERROR_NONE
	if args[0].kind == .Null do return value_null(), true, ERROR_NONE
	if args[0].kind != .String do return {}, true, errf(.Invalid_Argument, "malformed JSON")
	doc, ok := json_parse(args[0].s, context.temp_allocator)
	if !ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
	if len(args) == 2 {
		if args[1].kind != .String do return value_null(), true, ERROR_NONE
		target, found := json_path_find(doc, args[1].s)
		if !found do return value_null(), true, ERROR_NONE
		if target.kind == .Array || target.kind == .Object do return jsonb_value(target, context.allocator), true, ERROR_NONE
		return json_to_value(target, context.allocator), true, ERROR_NONE
	}
	items := make([dynamic]Json_Value, 0, len(args) - 1, context.temp_allocator)
	for path in args[1:] {
		if path.kind != .String do return value_null(), true, ERROR_NONE
		target, found := json_path_find(doc, path.s)
		append(&items, Json_Value{kind = .Null} if !found else target)
	}
	return jsonb_value(Json_Value{kind = .Array, items = items[:]}, context.allocator), true, ERROR_NONE
}

// json_array_insert_call inserts each value before the array element its path
// names, as SQLite 3.51's json_array_insert: `$[#]` (or the length) appends,
// `$[#-n]` counts from the end, a slot past the end changes nothing, missing
// objects on the way are created, and a path that does not end in an array
// slot is an error.
@(private)
json_array_insert_call :: proc(args: []Value) -> (Value, bool, Error) {
	if len(args) < 1 do return {}, true, errf(.Invalid_Argument, "json_array_insert() needs a document")
	if (len(args) - 1) % 2 != 0 {
		return {}, true, errf(.Invalid_Argument, "json_array_insert() needs an odd number of arguments")
	}
	if args[0].kind == .Null do return value_null(), true, ERROR_NONE
	if args[0].kind != .String do return {}, true, errf(.Invalid_Argument, "malformed JSON")
	doc, ok := json_parse(args[0].s, context.allocator)
	if !ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
	for i := 1; i + 1 < len(args); i += 2 {
		if args[i].kind != .String do continue
		path := strings.trim_space(args[i].s)
		open := strings.last_index_byte(path, '[')
		if !strings.has_suffix(path, "]") || open < 1 || !strings.has_prefix(path, "$") {
			json_destroy(doc, context.allocator)
			return {}, true, errf(.Invalid_Argument, "not an array element: '%s'", path)
		}
		parent, reached := json_path_reach(&doc, path[:open], context.allocator)
		if !reached || parent.kind != .Array do continue
		slot := path[open + 1:len(path) - 1]
		index := 0
		if strings.has_prefix(slot, "#") {
			index = len(parent.items)
			if len(slot) > 1 {
				back, back_ok := strconv.parse_int(slot[2:], 10)
				if slot[1] != '-' || !back_ok || back < 0 do continue
				if back > index do continue
				index -= back
			}
		} else {
			parsed, parsed_ok := strconv.parse_int(slot, 10)
			if !parsed_ok || parsed < 0 do continue
			index = parsed
		}
		if index > len(parent.items) do continue
		grown := make([]Json_Value, len(parent.items) + 1, context.allocator)
		copy(grown[:index], parent.items[:index])
		grown[index] = json_from_value(args[i + 1], context.allocator)
		copy(grown[index + 1:], parent.items[index:])
		delete(parent.items, context.allocator)
		parent.items = grown
	}
	text := json_write(doc, context.allocator)
	json_destroy(doc, context.allocator)
	return value_string(text), true, ERROR_NONE
}

// json_path_reach finds the value a path names and creates what is missing on
// the way: an object member for `.key`, and an empty array for the last step
// when it is missing. It does not create array elements.
@(private)
json_path_reach :: proc(root: ^Json_Value, path: string, alloc: mem.Allocator, as_array := true) -> (^Json_Value, bool) {
	if found, ok := json_path_find_ptr(root, path); ok do return found, true
	parent_path, last, split_ok := json_path_split(path)
	if !split_ok || last.is_index do return nil, false
	parent, reached := json_path_reach(root, parent_path, alloc, false)
	if !reached || parent.kind != .Object do return nil, false
	// A missing member on the way is an empty object, and the last one the
	// empty array the caller inserts into.
	created := Json_Value{kind = .Object}
	keys := make([]string, len(parent.keys) + 1, alloc)
	copy(keys, parent.keys)
	keys[len(parent.keys)] = strings.clone(last.name, alloc)
	values := make([]Json_Value, len(parent.values) + 1, alloc)
	copy(values, parent.values)
	values[len(parent.values)] = created
	delete(parent.keys, alloc)
	delete(parent.values, alloc)
	parent.keys = keys
	parent.values = values
	member := &parent.values[len(parent.values) - 1]
	if as_array do member.kind = .Array
	return member, true
}
