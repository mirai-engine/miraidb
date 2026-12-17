package engine

import "core:crypto"
import "core:crypto/legacy/md5"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:text/regex"
import "core:time"
import "core:unicode/utf8"

// PostgreSQL's string and comparison functions a program and an ORM call,
// answered outside a SQLite database (pg_call hands them over). Lengths and
// positions count characters, as PostgreSQL's do.

// pg_regex_compile compiles a POSIX-style pattern the way `~` and the
// regexp_ functions read it, with the flags PostgreSQL spells as letters:
// i (case-insensitive), g (every match; the caller reads it), n and m (lines).
pg_regex_compile :: proc(pattern: string, flags: string) -> (regex.Regular_Expression, Error) {
	set: regex.Flags
	for c in flags {
		switch c {
		case 'i':
			set += {.Case_Insensitive}
		case 'n', 'm':
			set += {.Multiline}
		case 'g', 'c':
		case:
			return {}, errf(.Invalid_Argument, "invalid regular expression option: \"%c\"", c)
		}
	}
	compiled, err := regex.create(pattern, set + {.Unicode}, context.temp_allocator, context.temp_allocator)
	if err != nil do return {}, errf(.Invalid_Argument, "invalid regular expression: %v", err)
	return compiled, ERROR_NONE
}

// pg_regex_find is the first match of a compiled pattern at or after `from`:
// its groups' byte ranges, the whole match first.
pg_regex_find :: proc(compiled: regex.Regular_Expression, text: string, from: int) -> (pos: [][2]int, found: bool) {
	if from > len(text) do return nil, false
	capture, ok := regex.match_and_allocate_capture(compiled, text[from:], context.temp_allocator, context.temp_allocator)
	if !ok do return nil, false
	out := make([][2]int, len(capture.pos), context.temp_allocator)
	for p, i in capture.pos do out[i] = {p[0] + from, p[1] + from}
	return out, true
}

// pg_similar_pattern turns SIMILAR TO's pattern into a regular expression:
// % and _ are LIKE's, the rest is the regular expression's, and the match is
// of the whole text.
pg_similar_pattern :: proc(pattern: string, escape: u8) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "^(?:")
	for i := 0; i < len(pattern); i += 1 {
		c := pattern[i]
		switch {
		case escape != 0 && c == escape && i + 1 < len(pattern):
			i += 1
			strings.write_byte(&b, '\\')
			strings.write_byte(&b, pattern[i])
		case c == '%':
			strings.write_string(&b, ".*")
		case c == '_':
			strings.write_byte(&b, '.')
		case c == '.':
			strings.write_string(&b, "\\.")
		case:
			strings.write_byte(&b, c)
		}
	}
	strings.write_string(&b, ")$")
	return strings.to_string(b)
}

// pg_regex_replace is regexp_replace: the first match, or every one with g,
// replaced; \1 to \9 in the replacement are the groups and \& the match.
pg_regex_replace :: proc(text, pattern, replacement, flags: string) -> (string, Error) {
	compiled, err := pg_regex_compile(pattern, flags)
	if err.kind != .None do return "", err
	global := strings.contains_rune(flags, 'g')
	b := strings.builder_make()
	at := 0
	for at <= len(text) {
		pos, found := pg_regex_find(compiled, text, at)
		if !found do break
		strings.write_string(&b, text[at:pos[0][0]])
		for i := 0; i < len(replacement); i += 1 {
			c := replacement[i]
			if c == '\\' && i + 1 < len(replacement) {
				next := replacement[i + 1]
				switch {
				case next >= '1' && next <= '9':
					group := int(next - '0')
					if group < len(pos) do strings.write_string(&b, text[pos[group][0]:pos[group][1]])
					i += 1
					continue
				case next == '&':
					strings.write_string(&b, text[pos[0][0]:pos[0][1]])
					i += 1
					continue
				case next == '\\':
					strings.write_byte(&b, '\\')
					i += 1
					continue
				}
			}
			strings.write_byte(&b, c)
		}
		if pos[0][1] == pos[0][0] {
			// An empty match moves on one character, or it would match again here.
			if pos[0][1] < len(text) {
				_, size := utf8.decode_rune_in_string(text[pos[0][1]:])
				strings.write_string(&b, text[pos[0][1]:pos[0][1] + size])
				at = pos[0][1] + size
			} else {
				at = len(text) + 1
			}
		} else {
			at = pos[0][1]
		}
		if !global do break
	}
	if at < len(text) do strings.write_string(&b, text[at:])
	return strings.to_string(b), ERROR_NONE
}

// pg_rune_slice is the characters [from, to) of a text, clamped.
pg_rune_slice :: proc(text: string, from, to: int) -> string {
	count := utf8.rune_count_in_string(text)
	start := clamp(from, 0, count)
	end := clamp(to, start, count)
	byte_start, byte_end := len(text), len(text)
	i := 0
	for offset in 0 ..= len(text) {
		if offset < len(text) && !utf8.rune_start(text[offset]) do continue
		if i == start do byte_start = offset
		if i == end {
			byte_end = offset
			break
		}
		i += 1
	}
	return text[byte_start:byte_end]
}

// pg_dialect_call answers PostgreSQL's string and comparison functions;
// handled is false for any other name.
pg_dialect_call :: proc(ctx: ^Eval_Ctx, name: string, args: []Value) -> (value: Value, handled: bool, err: Error) {
	text_of :: proc(v: Value) -> string {
		return v.kind == .String ? v.s : value_to_text(v)
	}
	any_null :: proc(args: []Value) -> bool {
		for arg in args do if arg.kind == .Null do return true
		return false
	}
	int_of :: proc(v: Value, function: string) -> (int, Error) {
		n, ok := value_to_i64(v)
		if !ok do return 0, errf(.Invalid_Type, "%s() expects an integer", function)
		return int(n), ERROR_NONE
	}
	handled = true
	switch name {
	case "jsonb_path_json", "jsonb_path_text", "jsonb_exists", "jsonb_contains", "jsonb_build_object", "json_build_object", "jsonb_build_array", "json_build_array", "pg_jsonb_text", "pg_json_text", "to_jsonb":
		value, err = pg_json_call(name, args)
		return
	case "greatest", "least":
		// The largest (smallest) argument; NULLs are skipped, as PostgreSQL
		// skips them, and only all NULL answers NULL.
		if len(args) == 0 do return {}, true, errf(.Invalid_Argument, "%s() needs an argument", name)
		best := value_null()
		for arg in args {
			if arg.kind == .Null do continue
			if best.kind == .Null {
				best = arg
				continue
			}
			order, ok := value_compare(arg, best)
			if !ok do return {}, true, errf(.Invalid_Type, "%s() cannot compare %s with %s", name, value_kind_name(arg.kind), value_kind_name(best.kind))
			if (name == "greatest" && order == .Greater) || (name == "least" && order == .Less) do best = arg
		}
		return value_clone(best, context.allocator), true, ERROR_NONE
	case "md5":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "md5() takes one argument")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		data := args[0].kind == .Bytes ? args[0].bytes : transmute([]u8)text_of(args[0])
		digest: [md5.DIGEST_SIZE]u8
		hasher: md5.Context
		md5.init(&hasher)
		md5.update(&hasher, data)
		md5.final(&hasher, digest[:])
		HEX := "0123456789abcdef"
		out := make([]u8, md5.DIGEST_SIZE * 2)
		for byte, i in digest {
			out[i * 2] = HEX[byte >> 4]
			out[i * 2 + 1] = HEX[byte & 15]
		}
		return value_string(string(out)), true, ERROR_NONE
	case "gen_random_uuid":
		if len(args) != 0 do return {}, true, errf(.Invalid_Argument, "gen_random_uuid() takes no arguments")
		u: Uuid
		crypto.rand_bytes(u[:])
		// Version 4, variant 10.
		u[6] = (u[6] & 0x0f) | 0x40
		u[8] = (u[8] & 0x3f) | 0x80
		return value_uuid(u), true, ERROR_NONE
	case "split_part":
		if len(args) != 3 do return {}, true, errf(.Invalid_Argument, "split_part() takes a text, a delimiter and a field")
		if any_null(args) do return value_null(), true, ERROR_NONE
		field, field_err := int_of(args[2], name)
		if field_err.kind != .None do return {}, true, field_err
		if field == 0 do return {}, true, errf(.Invalid_Argument, "field position must not be zero")
		text, delimiter := text_of(args[0]), text_of(args[1])
		parts: []string
		if len(delimiter) == 0 {
			parts = []string{text}
		} else {
			parts = strings.split(text, delimiter, context.temp_allocator)
		}
		index := field > 0 ? field - 1 : len(parts) + field
		if index < 0 || index >= len(parts) do return value_string(strings.clone("")), true, ERROR_NONE
		return value_string(strings.clone(parts[index])), true, ERROR_NONE
	case "left", "right":
		if len(args) != 2 do return {}, true, errf(.Invalid_Argument, "%s() takes a text and a count", name)
		if any_null(args) do return value_null(), true, ERROR_NONE
		n, n_err := int_of(args[1], name)
		if n_err.kind != .None do return {}, true, n_err
		text := text_of(args[0])
		count := utf8.rune_count_in_string(text)
		// A negative count is every character but the last (first) |n|.
		keep := n >= 0 ? min(n, count) : max(count + n, 0)
		piece := name == "left" ? pg_rune_slice(text, 0, keep) : pg_rune_slice(text, count - keep, count)
		return value_string(strings.clone(piece)), true, ERROR_NONE
	case "repeat":
		if len(args) != 2 do return {}, true, errf(.Invalid_Argument, "repeat() takes a text and a count")
		if any_null(args) do return value_null(), true, ERROR_NONE
		n, n_err := int_of(args[1], name)
		if n_err.kind != .None do return {}, true, n_err
		text := text_of(args[0])
		if n <= 0 || len(text) == 0 do return value_string(strings.clone("")), true, ERROR_NONE
		if len(text) * n > sql_max_length() do return {}, true, errf(.Invalid_Argument, "requested length too large")
		return value_string(strings.repeat(text, n)), true, ERROR_NONE
	case "strpos":
		if len(args) != 2 do return {}, true, errf(.Invalid_Argument, "strpos() takes a text and a substring")
		if any_null(args) do return value_null(), true, ERROR_NONE
		text := text_of(args[0])
		at := strings.index(text, text_of(args[1]))
		if at < 0 do return value_int(0), true, ERROR_NONE
		return value_int(i64(utf8.rune_count_in_string(text[:at]) + 1)), true, ERROR_NONE
	case "lpad", "rpad":
		if len(args) < 2 || len(args) > 3 do return {}, true, errf(.Invalid_Argument, "%s() takes a text, a length and a fill", name)
		if any_null(args) do return value_null(), true, ERROR_NONE
		n, n_err := int_of(args[1], name)
		if n_err.kind != .None do return {}, true, n_err
		text := text_of(args[0])
		fill := len(args) == 3 ? text_of(args[2]) : " "
		count := utf8.rune_count_in_string(text)
		if n <= count || len(fill) == 0 do return value_string(strings.clone(pg_rune_slice(text, 0, max(n, 0)))), true, ERROR_NONE
		if n > sql_max_length() do return {}, true, errf(.Invalid_Argument, "requested length too large")
		pad := strings.builder_make(context.temp_allocator)
		fill_runes := utf8.rune_count_in_string(fill)
		for added := 0; added < n - count; {
			take := min(fill_runes, n - count - added)
			strings.write_string(&pad, pg_rune_slice(fill, 0, take))
			added += take
		}
		padding := strings.to_string(pad)
		joined := name == "lpad" ? strings.concatenate({padding, text}) : strings.concatenate({text, padding})
		return value_string(joined), true, ERROR_NONE
	case "reverse":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "reverse() takes one argument")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		return value_string(strings.reverse(text_of(args[0]))), true, ERROR_NONE
	case "initcap":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "initcap() takes one argument")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		b := strings.builder_make()
		word_start := true
		for r in text_of(args[0]) {
			alnum := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r > 127
			out := r
			if alnum && word_start && r >= 'a' && r <= 'z' do out = r - 32
			if alnum && !word_start && r >= 'A' && r <= 'Z' do out = r + 32
			strings.write_rune(&b, out)
			word_start = !alnum
		}
		return value_string(strings.to_string(b)), true, ERROR_NONE
	case "starts_with":
		if len(args) != 2 do return {}, true, errf(.Invalid_Argument, "starts_with() takes a text and a prefix")
		if any_null(args) do return value_null(), true, ERROR_NONE
		return value_bool(strings.has_prefix(text_of(args[0]), text_of(args[1]))), true, ERROR_NONE
	case "chr":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "chr() takes one argument")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		n, n_err := int_of(args[0], name)
		if n_err.kind != .None do return {}, true, n_err
		if n <= 0 || n > 0x10FFFF do return {}, true, errf(.Invalid_Argument, "requested character too large for encoding: %d", n)
		encoded, size := utf8.encode_rune(rune(n))
		return value_string(strings.clone(string(encoded[:size]))), true, ERROR_NONE
	case "ascii":
		if len(args) != 1 do return {}, true, errf(.Invalid_Argument, "ascii() takes one argument")
		if args[0].kind == .Null do return value_null(), true, ERROR_NONE
		text := text_of(args[0])
		if len(text) == 0 do return value_int(0), true, ERROR_NONE
		r, _ := utf8.decode_rune_in_string(text)
		return value_int(i64(r)), true, ERROR_NONE
	case "translate":
		if len(args) != 3 do return {}, true, errf(.Invalid_Argument, "translate() takes a text, the characters to change and their replacements")
		if any_null(args) do return value_null(), true, ERROR_NONE
		from := utf8.string_to_runes(text_of(args[1]), context.temp_allocator)
		to := utf8.string_to_runes(text_of(args[2]), context.temp_allocator)
		b := strings.builder_make()
		for r in text_of(args[0]) {
			at := slice.linear_search(from, r) or_else -1
			if at < 0 {
				strings.write_rune(&b, r)
			} else if at < len(to) {
				strings.write_rune(&b, to[at])
			}
		}
		return value_string(strings.to_string(b)), true, ERROR_NONE
	case "regexp_like", "pg_regex_match":
		// `text ~ pattern`, `~*` (flag i), and PostgreSQL 15's regexp_like.
		if len(args) < 2 || len(args) > 3 do return {}, true, errf(.Invalid_Argument, "%s() takes a text, a pattern and flags", name)
		if any_null(args) do return value_null(), true, ERROR_NONE
		flags := len(args) == 3 ? text_of(args[2]) : ""
		compiled, compile_err := pg_regex_compile(text_of(args[1]), flags)
		if compile_err.kind != .None do return {}, true, compile_err
		_, found := pg_regex_find(compiled, text_of(args[0]), 0)
		return value_bool(found), true, ERROR_NONE
	case "pg_similar":
		// `text SIMILAR TO pattern [ESCAPE e]`.
		if len(args) < 2 || len(args) > 3 do return {}, true, errf(.Invalid_Argument, "SIMILAR TO takes a text and a pattern")
		if any_null(args) do return value_null(), true, ERROR_NONE
		escape := u8('\\')
		if len(args) == 3 {
			e := text_of(args[2])
			escape = len(e) > 0 ? e[0] : 0
		}
		compiled, compile_err := pg_regex_compile(pg_similar_pattern(text_of(args[1]), escape), "")
		if compile_err.kind != .None do return {}, true, compile_err
		_, found := pg_regex_find(compiled, text_of(args[0]), 0)
		return value_bool(found), true, ERROR_NONE
	case "regexp_replace":
		if len(args) < 3 || len(args) > 4 do return {}, true, errf(.Invalid_Argument, "regexp_replace() takes a text, a pattern, a replacement and flags")
		if any_null(args) do return value_null(), true, ERROR_NONE
		flags := len(args) == 4 ? text_of(args[3]) : ""
		replaced, replace_err := pg_regex_replace(text_of(args[0]), text_of(args[1]), text_of(args[2]), flags)
		if replace_err.kind != .None do return {}, true, replace_err
		return value_string(replaced), true, ERROR_NONE
	case "regexp_match":
		// The first match's groups (or the whole match when there are none),
		// as a text array.
		if len(args) < 2 || len(args) > 3 do return {}, true, errf(.Invalid_Argument, "regexp_match() takes a text, a pattern and flags")
		if any_null(args) do return value_null(), true, ERROR_NONE
		flags := len(args) == 3 ? text_of(args[2]) : ""
		compiled, compile_err := pg_regex_compile(text_of(args[1]), flags)
		if compile_err.kind != .None do return {}, true, compile_err
		text := text_of(args[0])
		pos, found := pg_regex_find(compiled, text, 0)
		if !found do return value_null(), true, ERROR_NONE
		first := len(pos) > 1 ? 1 : 0
		items := make([]Value, len(pos) - first)
		for i in first ..< len(pos) do items[i - first] = value_string(strings.clone(text[pos[i][0]:pos[i][1]]))
		return value_array(items), true, ERROR_NONE
	}
	if locked, advisory, advisory_err := pg_advisory_call(ctx, name, args); advisory do return locked, true, advisory_err
	return pg_date_call(name, args)
}

// --- dates and times ---------------------------------------------------------

US_PER_DAY :: i64(86_400_000_000)

// pg_digits reads a run of digits at `at`: its value and where it ends.
@(private = "file")
pg_digits :: proc(text: string, at: int) -> (value: i64, end: int, ok: bool) {
	end = at
	for end < len(text) && text[end] >= '0' && text[end] <= '9' {
		value = value * 10 + i64(text[end] - '0')
		end += 1
	}
	return value, end, end > at
}

// pg_timestamp_parse reads `YYYY-MM-DD[ |T]HH:MM[:SS[.ffffff]]`, as a
// timestamp literal and a text cast to TIMESTAMP spell it, into microseconds
// since the epoch. A trailing zone (`Z`, `+00`, `+02:00`) is applied.
// `local` reads a TIMESTAMP WITHOUT TIME ZONE as PostgreSQL does: an offset
// in the text is read and ignored, so `10:00+02` is 10:00.
pg_timestamp_parse :: proc(input: string, local := false) -> (i64, bool) {
	text := strings.trim_space(input)
	year, at, ok := pg_digits(text, 0)
	if !ok || at >= len(text) || text[at] != '-' do return 0, false
	month: i64
	month, at, ok = pg_digits(text, at + 1)
	if !ok || at >= len(text) || text[at] != '-' do return 0, false
	day: i64
	day, at, ok = pg_digits(text, at + 1)
	if !ok || month < 1 || month > 12 || day < 1 || day > 31 do return 0, false
	us := db_days_from_civil(int(year), int(month), int(day)) * US_PER_DAY
	if at < len(text) && (text[at] == ' ' || text[at] == 'T') {
		hour, minute, second: i64
		hour, at, ok = pg_digits(text, at + 1)
		if !ok || at >= len(text) || text[at] != ':' do return 0, false
		minute, at, ok = pg_digits(text, at + 1)
		if !ok do return 0, false
		if at < len(text) && text[at] == ':' {
			second, at, ok = pg_digits(text, at + 1)
			if !ok do return 0, false
		}
		fraction := i64(0)
		if at < len(text) && text[at] == '.' {
			start := at + 1
			digits: i64
			digits, at, _ = pg_digits(text, start)
			places := at - start
			for places < 6 {
				digits *= 10
				places += 1
			}
			for places > 6 {
				digits /= 10
				places -= 1
			}
			fraction = digits
		}
		if hour > 24 || minute > 59 || second > 60 do return 0, false
		us += ((hour * 60 + minute) * 60 + second) * 1_000_000 + fraction
	}
	rest := strings.trim_space(text[at:])
	if len(rest) > 0 {
		if rest == "Z" || strings.equal_fold(rest, "UTC") do return us, true
		if rest[0] != '+' && rest[0] != '-' do return 0, false
		sign := rest[0] == '-' ? i64(-1) : 1
		hours, end, hours_ok := pg_digits(rest, 1)
		if !hours_ok do return 0, false
		minutes := i64(0)
		if end < len(rest) && rest[end] == ':' do minutes, end, _ = pg_digits(rest, end + 1)
		if end != len(rest) do return 0, false
		if !local do us -= sign * (hours * 60 + minutes) * 60_000_000
	}
	return us, true
}

// pg_timestamp_text writes a timestamp as PostgreSQL prints one: the
// fraction only when there is one, without its trailing zeros.
pg_timestamp_text :: proc(us: i64, alloc := context.allocator) -> string {
	days := us / US_PER_DAY
	rest := us % US_PER_DAY
	if rest < 0 {
		rest += US_PER_DAY
		days -= 1
	}
	year, month, day := db_civil_from_days(days)
	seconds := rest / 1_000_000
	micros := rest % 1_000_000
	text := fmt.tprintf("%04d-%02d-%02d %02d:%02d:%02d", year, month, day, seconds / 3600, seconds / 60 % 60, seconds % 60)
	if micros == 0 do return strings.clone(text, alloc)
	fraction := strings.trim_right(fmt.tprintf("%06d", micros), "0")
	return strings.concatenate({text, ".", fraction}, alloc)
}

// pg_interval_parse reads an interval: `1 day`, `2 hours 30 minutes`,
// `1 day 02:00:00`, `-3 mins`, `@ 1 week`. A month is thirty days and a year
// twelve months, the lengths PostgreSQL justifies them to.
pg_interval_parse :: proc(input: string) -> (i64, bool) {
	words := strings.fields(strings.to_lower(strings.trim_space(input), context.temp_allocator), context.temp_allocator)
	total := i64(0)
	seen := false
	for i := 0; i < len(words); i += 1 {
		word := words[i]
		if word == "@" do continue
		if strings.contains_rune(word, ':') {
			sign := i64(1)
			clock := word
			if clock[0] == '-' {
				sign = -1
				clock = clock[1:]
			}
			parts := strings.split(clock, ":", context.temp_allocator)
			if len(parts) < 2 || len(parts) > 3 do return 0, false
			h, _, h_ok := pg_digits(parts[0], 0)
			m, _, m_ok := pg_digits(parts[1], 0)
			if !h_ok || !m_ok do return 0, false
			us := (h * 60 + m) * 60_000_000
			if len(parts) == 3 {
				seconds, seconds_ok := pg_interval_number(parts[2])
				if !seconds_ok do return 0, false
				us += i64(seconds * 1e6)
			}
			total += sign * us
			seen = true
			continue
		}
		amount, amount_ok := pg_interval_number(word)
		if !amount_ok || i + 1 >= len(words) do return 0, false
		i += 1
		unit := strings.trim_right(words[i], "s")
		scale: f64
		switch unit {
		case "microsecond", "usec", "us":
			scale = 1
		case "millisecond", "msec", "m":
			scale = 1e3
		case "second", "sec":
			scale = 1e6
		case "minute", "min":
			scale = 60e6
		case "hour", "hr", "h":
			scale = 3600e6
		case "day", "d":
			scale = 86400e6
		case "week", "w":
			scale = 7 * 86400e6
		case "month", "mon":
			scale = 30 * 86400e6
		case "year", "yr", "y":
			scale = 360 * 86400e6
		case:
			return 0, false
		}
		total += i64(amount * scale)
		seen = true
	}
	return total, seen
}

@(private = "file")
pg_interval_number :: proc(word: string) -> (f64, bool) {
	value, ok := value_parse_number(word)
	if !ok do return 0, false
	#partial switch value.kind {
	case .Int:
		return f64(value.i), true
	case .Float:
		return value.f, true
	}
	return 0, false
}

// pg_interval_text writes an interval as PostgreSQL's default style does:
// `1 day 02:00:00`, `3 days`, `00:00:01.5`, `-1 days -02:00:00`.
pg_interval_text :: proc(us: i64, alloc := context.allocator) -> string {
	days := us / US_PER_DAY
	rest := us % US_PER_DAY
	b := strings.builder_make(context.temp_allocator)
	if days != 0 do fmt.sbprintf(&b, "%d %s", days, days == 1 ? "day" : "days")
	if rest != 0 || days == 0 {
		if days != 0 do strings.write_byte(&b, ' ')
		if rest < 0 {
			strings.write_byte(&b, '-')
			rest = -rest
		}
		seconds := rest / 1_000_000
		fmt.sbprintf(&b, "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
		if micros := rest % 1_000_000; micros != 0 {
			strings.write_byte(&b, '.')
			strings.write_string(&b, strings.trim_right(fmt.tprintf("%06d", micros), "0"))
		}
	}
	return strings.clone(strings.to_string(b), alloc)
}

// pg_time_of reads a date function's argument: a timestamp, or text.
pg_time_of :: proc(v: Value) -> (us: i64, ok: bool) {
	#partial switch v.kind {
	case .Timestamp:
		return v.i, true
	case .String:
		return pg_timestamp_parse(v.s)
	}
	return 0, false
}

// pg_time_fields splits a timestamp into its calendar fields.
pg_time_fields :: proc(us: i64) -> (year, month, day, hour, minute, second, micro, weekday, yearday: int) {
	days := us / US_PER_DAY
	rest := us % US_PER_DAY
	if rest < 0 {
		rest += US_PER_DAY
		days -= 1
	}
	year, month, day = db_civil_from_days(days)
	seconds := int(rest / 1_000_000)
	hour, minute, second = seconds / 3600, seconds / 60 % 60, seconds % 60
	micro = int(rest % 1_000_000)
	weekday = int((days % 7 + 7 + 4) % 7)
	yearday = int(days - db_days_from_civil(year, 1, 1)) + 1
	return
}

PG_MONTHS := [12]string{"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"}
PG_DAYS := [7]string{"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}

// pg_to_char formats a timestamp with PostgreSQL's template patterns.
pg_to_char :: proc(us: i64, template: string) -> string {
	year, month, day, hour, minute, second, micro, weekday, yearday := pg_time_fields(us)
	b := strings.builder_make()
	Pattern :: struct {
		text: string,
		code: int,
	}
	patterns := [?]Pattern {
		{"HH24", 1}, {"HH12", 2}, {"HH", 2}, {"MI", 3}, {"SS", 4}, {"MS", 5}, {"US", 6},
		{"YYYY", 7}, {"YY", 8}, {"MONTH", 9}, {"Month", 10}, {"month", 11}, {"MON", 12}, {"Mon", 13}, {"mon", 14},
		{"MM", 15}, {"DAY", 16}, {"Day", 17}, {"day", 18}, {"DY", 19}, {"Dy", 20}, {"dy", 21},
		{"DDD", 22}, {"DD", 23}, {"D", 24}, {"AM", 25}, {"PM", 25}, {"am", 26}, {"pm", 26}, {"Q", 27},
	}
	for i := 0; i < len(template); {
		matched := false
		for pattern in patterns {
			if !strings.has_prefix(template[i:], pattern.text) do continue
			hour12 := hour % 12 == 0 ? 12 : hour % 12
			switch pattern.code {
			case 1: fmt.sbprintf(&b, "%02d", hour)
			case 2: fmt.sbprintf(&b, "%02d", hour12)
			case 3: fmt.sbprintf(&b, "%02d", minute)
			case 4: fmt.sbprintf(&b, "%02d", second)
			case 5: fmt.sbprintf(&b, "%03d", micro / 1000)
			case 6: fmt.sbprintf(&b, "%06d", micro)
			case 7: fmt.sbprintf(&b, "%04d", year)
			case 8: fmt.sbprintf(&b, "%02d", year % 100)
			case 9: fmt.sbprintf(&b, "%-9s", strings.to_upper(PG_MONTHS[month - 1], context.temp_allocator))
			case 10: fmt.sbprintf(&b, "%-9s", PG_MONTHS[month - 1])
			case 11: fmt.sbprintf(&b, "%-9s", strings.to_lower(PG_MONTHS[month - 1], context.temp_allocator))
			case 12: strings.write_string(&b, strings.to_upper(PG_MONTHS[month - 1][:3], context.temp_allocator))
			case 13: strings.write_string(&b, PG_MONTHS[month - 1][:3])
			case 14: strings.write_string(&b, strings.to_lower(PG_MONTHS[month - 1][:3], context.temp_allocator))
			case 15: fmt.sbprintf(&b, "%02d", month)
			case 16: fmt.sbprintf(&b, "%-9s", strings.to_upper(PG_DAYS[weekday], context.temp_allocator))
			case 17: fmt.sbprintf(&b, "%-9s", PG_DAYS[weekday])
			case 18: fmt.sbprintf(&b, "%-9s", strings.to_lower(PG_DAYS[weekday], context.temp_allocator))
			case 19: strings.write_string(&b, strings.to_upper(PG_DAYS[weekday][:3], context.temp_allocator))
			case 20: strings.write_string(&b, PG_DAYS[weekday][:3])
			case 21: strings.write_string(&b, strings.to_lower(PG_DAYS[weekday][:3], context.temp_allocator))
			case 22: fmt.sbprintf(&b, "%03d", yearday)
			case 23: fmt.sbprintf(&b, "%02d", day)
			case 24: fmt.sbprintf(&b, "%d", weekday + 1)
			case 25: strings.write_string(&b, hour < 12 ? "AM" : "PM")
			case 26: strings.write_string(&b, hour < 12 ? "am" : "pm")
			case 27: fmt.sbprintf(&b, "%d", (month - 1) / 3 + 1)
			}
			i += len(pattern.text)
			matched = true
			break
		}
		if matched do continue
		strings.write_byte(&b, template[i])
		i += 1
	}
	return strings.to_string(b)
}

// pg_date_call answers extract, date_trunc and to_char, and the bounds of
// BETWEEN SYMMETRIC; handled is false for any other name.
pg_date_call :: proc(name: string, args: []Value) -> (value: Value, handled: bool, err: Error) {
	handled = true
	switch name {
	case "pg_symmetric_low", "pg_symmetric_high":
		if len(args) != 2 do return {}, true, errf(.Internal, "%s takes two bounds", name)
		if args[0].kind == .Null || args[1].kind == .Null do return value_null(), true, ERROR_NONE
		order, ok := value_compare(args[0], args[1])
		if !ok do return args[0], true, ERROR_NONE
		low, high := args[0], args[1]
		if order == .Greater do low, high = high, low
		return name == "pg_symmetric_low" ? low : high, true, ERROR_NONE
	case "pg_extract", "date_part":
		if len(args) != 2 do return {}, true, errf(.Invalid_Argument, "extract takes a field and a time")
		if args[0].kind == .Null || args[1].kind == .Null do return value_null(), true, ERROR_NONE
		field := strings.to_lower(args[0].kind == .String ? args[0].s : value_to_text(args[0]), context.temp_allocator)
		if args[1].kind == .Duration {
			us := args[1].i
			switch field {
			case "epoch":
				return value_float(f64(us) / 1e6), true, ERROR_NONE
			case "day", "days":
				return value_int(us / US_PER_DAY), true, ERROR_NONE
			case "hour", "hours":
				return value_int(us % US_PER_DAY / 3_600_000_000), true, ERROR_NONE
			case "minute", "minutes":
				return value_int(us % 3_600_000_000 / 60_000_000), true, ERROR_NONE
			case "second", "seconds":
				return value_float(f64(us % 60_000_000) / 1e6), true, ERROR_NONE
			}
			return {}, true, errf(.Invalid_Argument, "interval units \"%s\" not supported", field)
		}
		us, ok := pg_time_of(args[1])
		if !ok do return {}, true, errf(.Invalid_Argument, "invalid input syntax for type timestamp: \"%s\"", value_to_text(args[1]))
		year, month, day, hour, minute, second, micro, weekday, yearday := pg_time_fields(us)
		switch field {
		case "year", "years":
			return value_int(i64(year)), true, ERROR_NONE
		case "month", "months":
			return value_int(i64(month)), true, ERROR_NONE
		case "day", "days":
			return value_int(i64(day)), true, ERROR_NONE
		case "hour", "hours":
			return value_int(i64(hour)), true, ERROR_NONE
		case "minute", "minutes":
			return value_int(i64(minute)), true, ERROR_NONE
		case "second", "seconds":
			if micro == 0 do return value_int(i64(second)), true, ERROR_NONE
			return value_float(f64(second) + f64(micro) / 1e6), true, ERROR_NONE
		case "milliseconds":
			return value_float(f64(second) * 1e3 + f64(micro) / 1e3), true, ERROR_NONE
		case "microseconds":
			return value_int(i64(second) * 1_000_000 + i64(micro)), true, ERROR_NONE
		case "dow":
			return value_int(i64(weekday)), true, ERROR_NONE
		case "isodow":
			return value_int(i64(weekday == 0 ? 7 : weekday)), true, ERROR_NONE
		case "doy":
			return value_int(i64(yearday)), true, ERROR_NONE
		case "quarter":
			return value_int(i64((month - 1) / 3 + 1)), true, ERROR_NONE
		case "decade":
			return value_int(i64(year / 10)), true, ERROR_NONE
		case "century":
			return value_int(i64((year + 99) / 100)), true, ERROR_NONE
		case "epoch":
			if us % 1_000_000 == 0 do return value_int(us / 1_000_000), true, ERROR_NONE
			return value_float(f64(us) / 1e6), true, ERROR_NONE
		}
		return {}, true, errf(.Invalid_Argument, "unit \"%s\" not recognized for type timestamp", field)
	case "date_trunc":
		if len(args) < 2 || len(args) > 3 do return {}, true, errf(.Invalid_Argument, "date_trunc() takes a field and a time")
		if args[0].kind == .Null || args[1].kind == .Null do return value_null(), true, ERROR_NONE
		us, ok := pg_time_of(args[1])
		if !ok do return {}, true, errf(.Invalid_Argument, "invalid input syntax for type timestamp: \"%s\"", value_to_text(args[1]))
		year, month, day, hour, minute, second, _, weekday, _ := pg_time_fields(us)
		field := strings.to_lower(args[0].kind == .String ? args[0].s : value_to_text(args[0]), context.temp_allocator)
		days := db_days_from_civil(year, month, day)
		clock := i64(0)
		switch field {
		case "microseconds":
			return args[1].kind == .Timestamp ? args[1] : value_timestamp(Timestamp(us)), true, ERROR_NONE
		case "milliseconds":
			clock = us % US_PER_DAY / 1000 * 1000
			if clock < 0 do clock += US_PER_DAY
		case "second":
			clock = i64((hour * 60 + minute) * 60 + second) * 1_000_000
		case "minute":
			clock = i64(hour * 60 + minute) * 60_000_000
		case "hour":
			clock = i64(hour) * 3_600_000_000
		case "day":
		case "week":
			days -= i64((weekday + 6) % 7)
		case "month":
			days = db_days_from_civil(year, month, 1)
		case "quarter":
			days = db_days_from_civil(year, (month - 1) / 3 * 3 + 1, 1)
		case "year":
			days = db_days_from_civil(year, 1, 1)
		case "decade":
			days = db_days_from_civil(year - year % 10, 1, 1)
		case "century":
			days = db_days_from_civil((year - 1) / 100 * 100 + 1, 1, 1)
		case:
			return {}, true, errf(.Invalid_Argument, "unit \"%s\" not recognized for type timestamp", field)
		}
		return value_timestamp(Timestamp(days * US_PER_DAY + clock)), true, ERROR_NONE
	case "to_char":
		if len(args) != 2 do return {}, true, errf(.Invalid_Argument, "to_char() takes a value and a template")
		if args[0].kind == .Null || args[1].kind == .Null do return value_null(), true, ERROR_NONE
		us, ok := pg_time_of(args[0])
		if !ok {
			// A date as text: midnight of that day.
			return {}, true, errf(.Invalid_Argument, "to_char() needs a date or a timestamp")
		}
		template := args[1].kind == .String ? args[1].s : value_to_text(args[1])
		return value_string(pg_to_char(us, template)), true, ERROR_NONE
	}
	return {}, false, ERROR_NONE
}

// --- advisory locks ----------------------------------------------------------

// Advisory_Hold is who holds an advisory key and how many times: count in
// all, xact of them for the transaction xact_tx, which gives them back when
// it ends (pg_advisory_xact_lock).
Advisory_Hold :: struct {
	owner:   ^Session,
	count:   int,
	xact:    int,
	xact_tx: ^Tx,
}

// pg_advisory_key is the lock's key: one bigint, or two ints side by side.
@(private = "file")
pg_advisory_key :: proc(args: []Value) -> (i64, bool) {
	if len(args) == 1 do return value_to_i64(args[0])
	if len(args) != 2 do return 0, false
	high, high_ok := value_to_i64(args[0])
	low, low_ok := value_to_i64(args[1])
	return high << 32 | (low & 0xFFFF_FFFF), high_ok && low_ok
}

// pg_advisory_take takes a key for a session, which may hold it already
// (the count goes up). It answers false when another session holds it.
@(private = "file")
pg_advisory_take :: proc(store: ^Store, session: ^Session, key: i64, xact_tx: ^Tx = nil) -> bool {
	sync.mutex_lock(&store.advisory_mutex)
	defer sync.mutex_unlock(&store.advisory_mutex)
	hold, held := store.advisory_locks[key]
	if held && hold.owner != session do return false
	if store.advisory_locks == nil {
		context.allocator = store.alloc
		store.advisory_locks = make(map[i64]Advisory_Hold)
	}
	hold.owner = session
	hold.count += 1
	if xact_tx != nil {
		hold.xact += 1
		hold.xact_tx = xact_tx
		sync.atomic_add(&store.advisory_xact_holds, 1)
	}
	store.advisory_locks[key] = hold
	return true
}

// pg_advisory_end_transaction gives back the keys a transaction took with
// pg_advisory_xact_lock, as its end does in PostgreSQL. tx_discard calls it
// while any such key is held.
pg_advisory_end_transaction :: proc(tx: ^Tx) {
	store := tx.store
	sync.mutex_lock(&store.advisory_mutex)
	defer sync.mutex_unlock(&store.advisory_mutex)
	keys := make([dynamic]i64, 0, 4, context.temp_allocator)
	for key, hold in store.advisory_locks do if hold.xact_tx == tx do append(&keys, key)
	for key in keys {
		hold := store.advisory_locks[key]
		sync.atomic_sub(&store.advisory_xact_holds, hold.xact)
		hold.count -= hold.xact
		hold.xact = 0
		hold.xact_tx = nil
		if hold.count <= 0 {
			delete_key(&store.advisory_locks, key)
		} else {
			store.advisory_locks[key] = hold
		}
	}
}

// pg_advisory_end_session gives back every key a session holds: a
// connection that closes lets its locks go, as PostgreSQL's does.
pg_advisory_end_session :: proc(store: ^Store, session: ^Session) {
	if store == nil do return
	sync.mutex_lock(&store.advisory_mutex)
	defer sync.mutex_unlock(&store.advisory_mutex)
	keys := make([dynamic]i64, 0, 4, context.temp_allocator)
	for key, hold in store.advisory_locks do if hold.owner == session do append(&keys, key)
	for key in keys {
		sync.atomic_sub(&store.advisory_xact_holds, store.advisory_locks[key].xact)
		delete_key(&store.advisory_locks, key)
	}
}

// pg_advisory_call answers the advisory lock functions; handled is false for
// any other name. A lock is the session's until it unlocks it.
pg_advisory_call :: proc(ctx: ^Eval_Ctx, name: string, args: []Value) -> (value: Value, handled: bool, err: Error) {
	switch name {
	case "pg_advisory_lock", "pg_try_advisory_lock", "pg_advisory_xact_lock", "pg_try_advisory_xact_lock", "pg_advisory_unlock", "pg_advisory_unlock_all":
	case:
		return {}, false, ERROR_NONE
	}
	if ctx.tx == nil do return {}, true, errf(.Invalid_Argument, "%s() needs a session", name)
	store := ctx.tx.store
	session := tx_session(ctx.tx)
	if name == "pg_advisory_unlock_all" {
		// The session's own holds go; a transaction's stay to its end.
		sync.mutex_lock(&store.advisory_mutex)
		defer sync.mutex_unlock(&store.advisory_mutex)
		keys := make([dynamic]i64, 0, 4, context.temp_allocator)
		for key, hold in store.advisory_locks do if hold.owner == session do append(&keys, key)
		for key in keys {
			hold := store.advisory_locks[key]
			if hold.xact == 0 {
				delete_key(&store.advisory_locks, key)
			} else {
				hold.count = hold.xact
				store.advisory_locks[key] = hold
			}
		}
		return value_null(), true, ERROR_NONE
	}
	key, key_ok := pg_advisory_key(args)
	if !key_ok do return {}, true, errf(.Invalid_Argument, "%s() takes a bigint key or two int keys", name)
	switch name {
	case "pg_try_advisory_lock", "pg_try_advisory_xact_lock":
		xact_tx := name == "pg_try_advisory_xact_lock" ? ctx.tx : nil
		return value_bool(pg_advisory_take(store, session, key, xact_tx)), true, ERROR_NONE
	case "pg_advisory_lock", "pg_advisory_xact_lock":
		// Waits for the session that holds it, as long as the statement may.
		xact_tx := name == "pg_advisory_xact_lock" ? ctx.tx : nil
		for !pg_advisory_take(store, session, key, xact_tx) {
			if session_cancelled(session) do return {}, true, errf(.Cancelled, "query cancelled")
			time.sleep(time.Millisecond)
		}
		return value_null(), true, ERROR_NONE
	case "pg_advisory_unlock":
		sync.mutex_lock(&store.advisory_mutex)
		defer sync.mutex_unlock(&store.advisory_mutex)
		// pg_advisory_unlock gives back a session's hold, not a transaction's.
		hold, held := store.advisory_locks[key]
		if !held || hold.owner != session || hold.count <= hold.xact do return value_bool(false), true, ERROR_NONE
		if hold.count > 1 {
			hold.count -= 1
			store.advisory_locks[key] = hold
		} else {
			delete_key(&store.advisory_locks, key)
		}
		return value_bool(true), true, ERROR_NONE
	}
	return {}, false, ERROR_NONE
}
