package engine

import "core:strings"

// --- SQLite's conversions of a function's arguments (DE-81) ----------------
//
// A SQLite function reads each argument the way it wants it, whatever was
// given: sqlite3_value_numeric_type gives a text the numeric affinity (and a
// math function answers NULL when it is no number), sqlite3_value_double and
// _int64 read the number a text or a blob starts with, and sqlite3_value_text
// writes a number as its text. The engine's functions refused what they did
// not expect (`substr(12345, 2, 2)`, `abs('7')`, `json(12)`). Under SQLite's
// rules the arguments are converted here, once, before the function runs, as
// each of SQLite's functions converts them; the function then sees the kinds
// it expects. scripts/sqlite_conversions.py holds this to SQLite.

// Sqlite_Arg_Rule is how one of SQLite's functions reads its arguments.
@(private)
Sqlite_Arg_Rule :: enum u8 {
	None,
	// sqlite3_value_numeric_type: a text that is a number becomes it, and any
	// other text, a blob or a NULL makes the answer NULL (math.c, mathFunc).
	Numeric,
	// abs() and round(): the first argument as sqlite3_value_double reads it
	// (an integer stays one for abs; sqlite_round reads round's digits).
	Double,
	// sqlite3_value_int64 for every argument: char(), zeroblob().
	Int64,
	// sqlite3_value_text for every argument, a blob's bytes included.
	Text,
	// substr(): a number is its text, a blob stays one; the positions are
	// integers.
	Substr,
	// instr(): two blobs are searched as bytes, anything else as text.
	Instr,
	// The JSON functions read a number as the JSON it writes.
	Json,
	// json_array() and json_object() refuse a blob value.
	Json_Build,
}

@(private)
sqlite_arg_rule :: proc(name: string) -> Sqlite_Arg_Rule {
	switch name {
	case "acos", "asin", "atan", "acosh", "asinh", "atanh", "cos", "sin", "tan", "cosh", "sinh", "tanh", "exp", "ln", "log", "log10", "log2", "sqrt", "degrees", "radians", "pow", "power", "atan2", "mod", "ceil", "ceiling", "floor", "trunc", "sign":
		return .Numeric
	case "abs", "round":
		return .Double
	case "char", "zeroblob":
		return .Int64
	case "replace", "ltrim", "rtrim", "trim", "like", "glob", "unhex", "upper", "lower", "unistr", "soundex", "unicode":
		return .Text
	case "substr", "substring":
		return .Substr
	case "instr":
		return .Instr
	case "json", "jsonb", "json_valid", "json_type", "json_extract", "jsonb_extract", "json_remove", "jsonb_remove", "json_insert", "jsonb_insert", "json_replace", "jsonb_replace", "json_set", "jsonb_set", "json_patch", "jsonb_patch", "json_array_length", "json_pretty", "json_array_insert", "jsonb_array_insert", "json_error_position":
		return .Json
	case "json_array", "jsonb_array", "json_object", "jsonb_object", "json_quote":
		return .Json_Build
	}
	return .None
}

// sqlite_args_convert converts `args` in place for function `name` under
// SQLite's rules, and answers the function's result when the conversion
// decides it (a math function given no number answers NULL; ceil() of an
// integer is that integer). The texts it makes are the caller's allocator's.
sqlite_args_convert :: proc(name: string, args: []Value) -> (answer: Value, answered: bool, err: Error) {
	rule := sqlite_arg_rule(name)
	switch rule {
	case .None:
	case .Numeric:
		// log(B, X) reads X with sqlite3_value_double: a blob is the number
		// its bytes spell.
		if name == "log" && len(args) == 2 && args[1].kind == .Bytes {
			args[1] = value_float(sqlite_text_to_real(string(args[1].bytes)))
		}
		for &arg in args {
			#partial switch arg.kind {
			case .Null, .Bytes:
				return value_null(), true, ERROR_NONE
			case .Bool:
				arg = value_int(arg.b ? 1 : 0)
			case .String:
				number, ok := sqlite_text_number(arg.s)
				if !ok do return value_null(), true, ERROR_NONE
				arg = number
			}
		}
		// ceil(), floor() and trunc() of an integer are that integer.
		if len(args) == 1 && args[0].kind == .Int {
			switch name {
			case "ceil", "ceiling", "floor", "trunc":
				return args[0], true, ERROR_NONE
			}
		}
	case .Double:
		if len(args) > 0 {
			#partial switch args[0].kind {
			case .Bool:
				args[0] = value_int(args[0].b ? 1 : 0)
			case .String, .Bytes:
				args[0] = value_float(sqlite_text_to_real(sqlite_arg_text(args[0])))
			}
		}
	case .Int64:
		// sqlite3_value_int64 reads NULL as 0: zeroblob(NULL) is empty.
		for &arg in args {
			if arg.kind == .Null do arg = value_int(0)
			sqlite_arg_int64(&arg)
		}
	case .Text:
		for &arg in args {
			if arg.kind == .Bytes {
				arg = value_string(strings.clone(string(arg.bytes)))
				continue
			}
			sqlite_arg_number_text(&arg)
		}
	case .Substr:
		if len(args) > 0 do sqlite_arg_number_text(&args[0])
		for &arg in args[min(1, len(args)):] do sqlite_arg_int64(&arg)
	case .Instr:
		if len(args) == 2 && args[0].kind == .Bytes && args[1].kind == .Bytes do break
		for &arg in args {
			if arg.kind == .Bytes {
				arg = value_string(strings.clone(string(arg.bytes)))
				continue
			}
			sqlite_arg_number_text(&arg)
		}
	case .Json:
		if len(args) > 0 {
			if args[0].kind == .Null && name == "json_error_position" do return value_null(), true, ERROR_NONE
			sqlite_arg_number_text(&args[0])
			// json_patch's patch is a document too.
			if len(args) > 1 && (name == "json_patch" || name == "jsonb_patch") do sqlite_arg_number_text(&args[1])
		}
		if len(args) == 0 || args[0].kind == .Null do break
		// The paths, in order: NULL answers NULL, and a path is its text,
		// which has to start with `$` (DE-118).
		step := 0
		switch name {
		case "json_extract", "jsonb_extract", "json_type", "json_array_length", "json_remove", "jsonb_remove":
			step = 1
		case "json_set", "jsonb_set", "json_insert", "jsonb_insert", "json_replace", "jsonb_replace", "json_array_insert", "jsonb_array_insert":
			step = 2
		}
		if step == 0 do break
		for i := 1; i < len(args); i += step {
			// The setters skip a pair whose path is NULL.
			if args[i].kind == .Null && step == 2 do continue
			if args[i].kind == .Null {
				// The document is read before the path: a malformed one is
				// an error even beside a NULL path.
				if args[0].kind == .String {
					doc, ok := json_parse(args[0].s, context.temp_allocator)
					if !ok do return {}, true, errf(.Invalid_Argument, "malformed JSON")
					json_destroy(doc, context.temp_allocator)
				}
				return value_null(), true, ERROR_NONE
			}
			if args[i].kind != .String do args[i] = value_string(sqlite_arg_text_of(args[i]))
			if !json_path_valid(args[i].s) do return {}, true, errf(.Invalid_Argument, "bad JSON path: '%s'", args[i].s)
		}
	case .Json_Build:
		for arg in args {
			if arg.kind == .Bytes do return {}, true, errf(.Invalid_Argument, "JSON cannot hold BLOB values")
		}
	}
	return {}, false, ERROR_NONE
}

// sqlite_arg_text is the text sqlite3_value_text reads from a text or a blob.
@(private)
sqlite_arg_text :: proc(v: Value) -> string {
	return v.kind == .Bytes ? string(v.bytes) : v.s
}

// sqlite_arg_text_of is sqlite3_value_text of any value.
@(private)
sqlite_arg_text_of :: proc(v: Value) -> string {
	if v.kind == .Bytes do return strings.clone(string(v.bytes))
	if v.kind == .String do return v.s
	return sqlite_value_text(v, context.allocator)
}

// sqlite_arg_int64 reads an argument as sqlite3_value_int64 does: a real
// truncated, a text's or a blob's integer prefix (0 for none).
@(private)
sqlite_arg_int64 :: proc(arg: ^Value) {
	#partial switch arg.kind {
	case .Bool:
		arg^ = value_int(arg.b ? 1 : 0)
	case .Float:
		arg^ = value_int(sqlite_real_to_int(arg.f))
	case .String, .Bytes:
		arg^ = value_int(sqlite_text_to_int(sqlite_arg_text(arg^)))
	}
}

// sqlite_arg_number_text writes a number as the text SQLite gives it.
@(private)
sqlite_arg_number_text :: proc(arg: ^Value) {
	#partial switch arg.kind {
	case .Int, .Float, .Bool:
		arg^ = value_string(sqlite_value_text(arg^, context.allocator))
	}
}
