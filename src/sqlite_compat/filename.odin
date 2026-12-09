package sqlite_compat

import "base:runtime"
import "core:c"
import "core:strconv"
import "core:strings"

import engine "../engine"

// A database filename as SQLite lays it out for a VFS, and as
// sqlite3_db_filename answers it: four zero bytes, the name, the URI
// parameters as key and value strings, an empty string, the journal's name,
// the WAL's name and an empty string. The pointer handed out is the name; the
// functions below walk back to the four zero bytes and forward to the rest,
// exactly as SQLite's (main.c), so a program reads its URI parameters off the
// name of the database it opened.

// filename_make lays a filename out. `params` holds keys and values in turn;
// the journal and the WAL are the name's, as SQLite's pager names them (none
// for an empty name, a database in memory).
@(private)
filename_make :: proc(name: string, params: []string, journal := "", wal := "") -> cstring {
	journal, wal := journal, wal
	if len(journal) == 0 && len(name) > 0 do journal = strings.concatenate({name, "-journal"}, context.temp_allocator)
	if len(wal) == 0 && len(name) > 0 do wal = strings.concatenate({name, "-wal"}, context.temp_allocator)
	size := 4 + len(name) + 1 + 1 + len(journal) + 1 + len(wal) + 1 + 1
	for param in params do size += len(param) + 1
	buffer := make([]u8, size)
	at := 4
	put :: proc(buffer: []u8, at: ^int, text: string) {
		copy(buffer[at^:], text)
		at^ += len(text) + 1
	}
	put(buffer, &at, name)
	for param in params do put(buffer, &at, param)
	at += 1
	put(buffer, &at, journal)
	put(buffer, &at, wal)
	return cstring(&buffer[4])
}

// filename_base is the start of a laid-out filename: the four zero bytes in
// front of the name (databaseName in SQLite).
@(private)
filename_base :: proc "contextless" (name: cstring) -> [^]u8 {
	p := ([^]u8)(name)
	for p[-1] != 0 || p[-2] != 0 || p[-3] != 0 || p[-4] != 0 do p = p[-1:]
	return p
}

@(private)
filename_free :: proc(name: cstring) {
	if name == nil do return
	free(rawptr(&filename_base(name)[-4]))
}

// filename_next is the string after the one at `p`.
@(private)
filename_next :: proc "contextless" (p: [^]u8) -> [^]u8 {
	return p[len(cstring(p)) + 1:]
}

// filename_parameter is the value of `key` among the parameters after the
// name at `name` (uriParameter in SQLite).
@(private)
filename_parameter :: proc "contextless" (name: [^]u8, key: cstring) -> cstring {
	p := filename_next(name)
	for p[0] != 0 {
		found := cstring(p) == key
		p = filename_next(p)
		if found do return cstring(p)
		p = filename_next(p)
	}
	return nil
}

@(export)
sqlite3_create_filename :: proc "c" (database, journal, wal: cstring, count: c.int, params: [^]cstring) -> cstring {
	context = engine.oom_context()
	pairs := make([]string, max(int(count), 0) * 2, context.temp_allocator)
	for i in 0 ..< len(pairs) do pairs[i] = string(params[i])
	return filename_make(string(database), pairs, string(journal), string(wal))
}

@(export)
sqlite3_free_filename :: proc "c" (name: cstring) {
	context = engine.oom_context()
	filename_free(name)
}

// sqlite3_filename_database is the database file a filename names.
@(export)
sqlite3_filename_database :: proc "c" (name: cstring) -> cstring {
	if name == nil do return nil
	return cstring(filename_base(name))
}

@(export)
sqlite3_filename_journal :: proc "c" (name: cstring) -> cstring {
	if name == nil do return nil
	p := filename_next(filename_base(name))
	for p[0] != 0 {
		p = filename_next(p)
		p = filename_next(p)
	}
	return cstring(p[1:])
}

@(export)
sqlite3_filename_wal :: proc "c" (name: cstring) -> cstring {
	journal := sqlite3_filename_journal(name)
	if journal == nil do return nil
	return cstring(filename_next(([^]u8)(journal)))
}

@(export)
sqlite3_uri_parameter :: proc "c" (name: cstring, key: cstring) -> cstring {
	if name == nil || key == nil do return nil
	return filename_parameter(filename_base(name), key)
}

@(export)
sqlite3_uri_key :: proc "c" (name: cstring, index: c.int) -> cstring {
	if name == nil || index < 0 do return nil
	p := filename_next(filename_base(name))
	for n := index; p[0] != 0 && n > 0; n -= 1 {
		p = filename_next(p)
		p = filename_next(p)
	}
	return p[0] != 0 ? cstring(p) : nil
}

// sqlite3_uri_boolean reads a parameter as SQLite reads a boolean: a number
// is true unless zero, and on, yes, true, off, no and false are themselves;
// anything else, or no parameter, is the default.
@(export)
sqlite3_uri_boolean :: proc "c" (name: cstring, key: cstring, default_value: c.int) -> c.int {
	fallback: c.int = default_value != 0 ? 1 : 0
	value := sqlite3_uri_parameter(name, key)
	if value == nil do return fallback
	text := string(value)
	if len(text) > 0 && text[0] >= '0' && text[0] <= '9' {
		digits := 0
		for digits < len(text) && text[digits] >= '0' && text[digits] <= '9' do digits += 1
		context = runtime.default_context()
		number, _ := strconv.parse_i64(text[:digits])
		return number != 0 ? 1 : 0
	}
	words := [?]struct {
		word:  string,
		value: c.int,
	}{{"on", 1}, {"no", 0}, {"off", 0}, {"false", 0}, {"yes", 1}, {"true", 1}}
	for entry in words do if len(entry.word) == len(text) && ascii_equal_fold(entry.word, text) do return entry.value
	return fallback
}

// sqlite3_uri_int64 reads a parameter as a decimal or hexadecimal integer,
// or answers the default.
@(export)
sqlite3_uri_int64 :: proc "c" (name: cstring, key: cstring, default_value: i64) -> i64 {
	value := sqlite3_uri_parameter(name, key)
	if value == nil do return default_value
	context = runtime.default_context()
	text := string(value)
	if len(text) > 2 && text[0] == '0' && (text[1] == 'x' || text[1] == 'X') {
		number: u64
		for digit in text[2:] {
			nibble: u64
			switch digit {
			case '0' ..= '9':
				nibble = u64(digit - '0')
			case 'a' ..= 'f':
				nibble = u64(digit - 'a' + 10)
			case 'A' ..= 'F':
				nibble = u64(digit - 'A' + 10)
			case:
				return default_value
			}
			number = number << 4 | nibble
		}
		return i64(number)
	}
	if number, ok := strconv.parse_i64(strings.trim_space(text)); ok do return number
	return default_value
}

// sqlite3_database_file_object answers the sqlite3_file a VFS opened for a
// database. The engine's files are its own and open through no VFS, so there
// is none.
@(export)
sqlite3_database_file_object :: proc "c" (name: cstring) -> rawptr {
	return nil
}

@(private)
ascii_equal_fold :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) do return false
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' do x += 32
		if y >= 'A' && y <= 'Z' do y += 32
		if x != y do return false
	}
	return true
}

