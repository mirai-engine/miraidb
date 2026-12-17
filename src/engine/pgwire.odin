package engine

import "core:crypto"
import "core:crypto/hmac"
import "core:crypto/pbkdf2"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:strconv"
import "core:sync"

// PostgreSQL wire protocol: the frontend startup (with the SSLRequest probe and
// SCRAM-SHA-256 authentication), simple queries, and the extended query protocol
// (Parse/Bind/Describe/Execute/Close/Sync), with text and binary parameters and
// results.
//
// The server side of this file is transport independent: pg_handle_message
// takes the bytes of one frontend message and returns the bytes to send back.

PG_PROTOCOL_3 :: u32(196608) // 3.0
PG_SSL_REQUEST :: u32(80877103)

@(private)
pg_put_i16 :: proc(b: ^[dynamic]u8, value: i16) {
	v := u16(value)
	append(b, u8(v >> 8), u8(v))
}

@(private)
pg_put_i32 :: proc(b: ^[dynamic]u8, value: i32) {
	v := u32(value)
	append(b, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
}

@(private)
pg_put_cstring :: proc(b: ^[dynamic]u8, text: string) {
	append(b, ..transmute([]u8)text)
	append(b, 0)
}

// pg_append adds a message to a response and frees it: every message is built
// for one response, and appending a copy kept the message.
@(private)
pg_append :: proc(out: ^[dynamic]u8, message: []u8) {
	append(out, ..message)
	delete(message)
}

// pg_out_fail ends a message with an error in the response being built, which
// the caller returns: answering with a separate error left that response
// unfreed, and the error not marking the extended-query session to skip to
// the next Sync, as PostgreSQL does after one.
pg_out_fail :: proc(out: ^[dynamic]u8, message: []u8) -> []u8 {
	pg_append(out, message)
	return out[:]
}

// pg_message wraps a body with its type byte and big-endian length.
@(private)
pg_message :: proc(kind: u8, body: []u8) -> []u8 {
	out := make([dynamic]u8, 0, len(body) + 5)
	append(&out, kind)
	pg_put_i32(&out, i32(len(body) + 4))
	append(&out, ..body)
	return out[:]
}

@(private)
pg_get_i32 :: proc(data: []u8, offset: int) -> i32 {
	if offset + 4 > len(data) do return 0
	return i32(
		u32(data[offset]) << 24 |
		u32(data[offset + 1]) << 16 |
		u32(data[offset + 2]) << 8 |
		u32(data[offset + 3]),
	)
}

Pg_Startup :: struct {
	protocol:    u32,
	ssl_request: bool,
	user:        string,
}

// pg_parse_startup parses the untyped startup packet. It also reports the
// SSLRequest probe, whose protocol field carries a magic number.
pg_parse_startup :: proc(data: []u8) -> (startup: Pg_Startup, ok: bool) {
	if len(data) < 8 do return {}, false
	length := int(pg_get_i32(data, 0))
	if length < 8 || length > len(data) do return {}, false
	code := u32(pg_get_i32(data, 4))
	if code == PG_SSL_REQUEST {
		startup.ssl_request = true
		return startup, true
	}
	if code != PG_PROTOCOL_3 do return {}, false
	startup.protocol = code
	position := 8
	for position < length {
		key, consumed := pg_read_cstring(data[position:length])
		if consumed == 0 do break
		position += consumed
		if len(key) == 0 do break
		value, value_consumed := pg_read_cstring(data[position:length])
		position += value_consumed
		if key == "user" do startup.user = strings.clone(value)
	}
	return startup, true
}

@(private)
pg_get_i16 :: proc(data: []u8, offset: int) -> i16 {
	if offset + 2 > len(data) do return 0
	return i16(u16(data[offset]) << 8 | u16(data[offset + 1]))
}

@(private)
pg_read_cstring :: proc(data: []u8) -> (text: string, consumed: int) {
	for i in 0 ..< len(data) {
		if data[i] == 0 do return string(data[:i]), i + 1
	}
	return "", 0
}

// --- Backend messages ------------------------------------------------------

pg_authentication_ok :: proc() -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	pg_put_i32(&body, 0)
	return pg_message('R', body[:])
}

pg_parameter_status :: proc(name, value: string) -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	pg_put_cstring(&body, name)
	pg_put_cstring(&body, value)
	return pg_message('S', body[:])
}

// pg_notification_response is PostgreSQL's NotificationResponse: the sender's pid,
// the channel and the payload. The sender is nobody here, which is what the
// protocol allows a server to say.
pg_notification_response :: proc(channel, payload: string) -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	pg_put_i32(&body, 0)
	pg_put_cstring(&body, channel)
	pg_put_cstring(&body, payload)
	return pg_message('A', body[:])
}

pg_ready_for_query :: proc(status: u8) -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	append(&body, status)
	return pg_message('Z', body[:])
}

// PG_STARTUP_PARAMETERS are the ParameterStatus messages a server sends once a
// client is authenticated, with the values that describe this engine: text is
// UTF-8, timestamps are integers in ISO format and `\` in a string is a
// character, not an escape.
PG_STARTUP_PARAMETERS :: [][2]string {
	{"server_version", PG_SERVER_VERSION},
	{"server_encoding", "UTF8"},
	{"client_encoding", "UTF8"},
	{"DateStyle", "ISO, MDY"},
	{"IntervalStyle", "postgres"},
	{"TimeZone", "UTC"},
	{"integer_datetimes", "on"},
	{"standard_conforming_strings", "on"},
	{"is_superuser", "off"},
	{"session_authorization", "miraidb"},
	{"application_name", ""},
}

pg_command_complete :: proc(tag: string) -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	pg_put_cstring(&body, tag)
	return pg_message('C', body[:])
}

pg_error_response :: proc(message: string, code := "XX000") -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	append(&body, 'S')
	pg_put_cstring(&body, "ERROR")
	// V is the severity that is never translated; C is the SQLSTATE a driver
	// turns into an exception class (psycopg's UniqueViolation, JDBC's state).
	append(&body, 'V')
	pg_put_cstring(&body, "ERROR")
	append(&body, 'C')
	pg_put_cstring(&body, code)
	append(&body, 'M')
	pg_put_cstring(&body, message)
	append(&body, 0)
	return pg_message('E', body[:])
}

// pg_error_from is an engine error as an ErrorResponse with its SQLSTATE.
pg_error_from :: proc(err: Error) -> []u8 {
	// A prepared statement's own codes: the kind alone does not tell them.
	if strings.has_prefix(err.message, "prepared statement \"") {
		if strings.has_suffix(err.message, "does not exist") do return pg_error_response(err.message, "26000")
		if strings.has_suffix(err.message, "already exists") do return pg_error_response(err.message, "42P05")
	}
	return pg_error_response(err.message, pg_sqlstate(err.kind))
}

// pg_sqlstate is the PostgreSQL error code closest to an engine error kind.
pg_sqlstate :: proc(kind: Error_Kind) -> string {
	#partial switch kind {
	case .Full:
		return "53100" // disk_full
	case .Foreign_Key_Violation:
		return "23503" // foreign_key_violation
	case .Trigger_Raise:
		return "P0001" // raise_exception
	case .Table_Not_Found:
		return "42P01" // undefined_table
	case .Column_Not_Found:
		return "42703" // undefined_column
	case .Table_Exists:
		return "42P07" // duplicate_table
	case .Index_Exists:
		return "42P07"
	case .Index_Not_Found:
		return "42704" // undefined_object
	case .Duplicate_Primary_Key, .Duplicate_Unique:
		return "23505" // unique_violation
	case .Not_Null_Violation:
		return "23502" // not_null_violation
	case .Check_Violation:
		return "23514" // check_violation
	case .Invalid_Type:
		return "42804" // datatype_mismatch
	case .Invalid_Argument:
		return "22023" // invalid_parameter_value
	case .Sql_Syntax:
		return "42601" // syntax_error
	case .Sql_Unsupported, .Sql_Not_A_Query:
		return "0A000" // feature_not_supported
	case .Transaction_Read_Only:
		return "25006" // read_only_sql_transaction
	case .Transaction_Closed:
		return "25P01" // no_active_sql_transaction
	case .Permission_Denied:
		return "42501" // insufficient_privilege
	case .Cancelled:
		return "57014" // query_canceled
	case .Quota_Exceeded:
		return "54000" // program_limit_exceeded
	case .Locked:
		return "55P03" // lock_not_available
	case .Out_Of_Memory:
		return "53200" // out_of_memory
	case .Io:
		return "58030" // io_error
	case .Corrupt_Log:
		return "XX001" // data_corrupted
	}
	return "XX000" // internal_error
}

pg_row_description :: proc(columns: []string) -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	pg_put_i16(&body, i16(len(columns)))
	for column in columns {
		pg_put_cstring(&body, column)
		pg_put_i32(&body, 0) // table oid
		pg_put_i16(&body, 0) // column attribute
		pg_put_i32(&body, 25) // type oid: text
		pg_put_i16(&body, -1) // type length: variable
		pg_put_i32(&body, -1) // type modifier
		pg_put_i16(&body, 0) // text format
	}
	return pg_message('T', body[:])
}

// pg_text_value is a value in PostgreSQL's text format. It differs from the
// engine's own formatting for a boolean, which PostgreSQL spells `t` and `f`
// (psycopg reads anything else as false).
pg_text_value :: proc(value: Value, alloc: mem.Allocator) -> string {
	if value.kind == .Bool do return value.b ? "t" : "f"
	// A timestamp and an interval print as PostgreSQL prints them; the engine
	// holds microseconds.
	if value.kind == .Timestamp {
		// With a zone, the session's, which is UTC.
		if value.scale == 1 do return strings.concatenate({pg_timestamp_text(value.i, context.temp_allocator), "+00"}, alloc)
		return pg_timestamp_text(value.i, alloc)
	}
	if value.kind == .Duration do return pg_interval_text(value.i, alloc)
	// bytea's text form is hex after `\x`.
	if value.kind == .Bytes {
		HEX := "0123456789abcdef"
		out := make([]u8, 2 + 2 * len(value.bytes), alloc)
		out[0], out[1] = '\\', 'x'
		for byte, i in value.bytes {
			out[2 + i * 2] = HEX[byte >> 4]
			out[3 + i * 2] = HEX[byte & 15]
		}
		return string(out)
	}
	// PostgreSQL writes an array between braces, quoting an element that holds a
	// separator, a brace, a quote or a space, or that would read as NULL.
	if value.kind == .Array {
		builder := strings.builder_make(alloc)
		strings.write_byte(&builder, '{')
		for item, i in value.list {
			if i > 0 do strings.write_byte(&builder, ',')
			if item.kind == .Null {
				strings.write_string(&builder, "NULL")
				continue
			}
			// The text lives in `alloc`, which is the caller's arena and is
			// released as a whole: freeing an element here would hand the arena
			// memory it does not own back, which corrupted the heap.
			text := pg_text_value(item, alloc)
			quote := len(text) == 0 || strings.equal_fold(text, "null")
			for c in text {
				if c == ',' || c == '{' || c == '}' || c == '"' || c == ' ' || c == '\n' || c == '\t' {
					quote = true
					break
				}
			}
			if quote {
				strings.write_byte(&builder, '"')
				for c in text {
					if c == '"' || c == '\\' do strings.write_byte(&builder, '\\')
					strings.write_byte(&builder, u8(c))
				}
				strings.write_byte(&builder, '"')
			} else {
				strings.write_string(&builder, text)
			}
		}
		strings.write_byte(&builder, '}')
		return strings.to_string(builder)
	}
	return value_format(value, alloc)
}

pg_data_row :: proc(row: []Value, alloc: mem.Allocator) -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	pg_put_i16(&body, i16(len(row)))
	for value in row {
		if value.kind == .Null {
			pg_put_i32(&body, -1)
			continue
		}
		text := pg_text_value(value, alloc)
		pg_put_i32(&body, i32(len(text)))
		append(&body, ..transmute([]u8)text)
	}
	return pg_message('D', body[:])
}

// --- Dispatch --------------------------------------------------------------

// pg_handle_message processes one frontend message. `close` asks the transport
// to drop the connection after sending `response`.
pg_handle_message :: proc(host: ^Host, data: []u8) -> (response: []u8, close: bool) {
	if len(data) < 5 do return pg_error_response("short message"), true
	switch data[0] {
	case 'X':
		return nil, true
	case 'Q':
		length := int(pg_get_i32(data, 1))
		if length < 4 || 1 + length > len(data) {
			return pg_error_response("bad Query length"), true
		}
		sql, _ := pg_read_cstring(data[5:1 + length])
		return pg_simple_query(host, sql), false
	case:
		return pg_error_response(fmt.tprintf("unsupported message %c", data[0])), true
	}
}

// pg_simple_query runs one statement and returns the complete response: the
// result messages followed by ReadyForQuery.
pg_simple_query :: proc(host: ^Host, sql: string) -> []u8 {
	out := make([dynamic]u8, 0, 256)
	result, exec_err := sql_execute_in(host_session(host), sql)
	if exec_err.kind != .None {
		pg_append(&out, pg_error_from(exec_err))
		error_free(&exec_err)
		pg_append(&out, pg_ready_for_query('I'))
		return out[:]
	}
	defer sql_result_destroy(&result)
	if len(result.columns) > 0 {
		pg_append(&out, pg_row_description(result.columns))
		for row in result.rows {
			pg_append(&out, pg_data_row(row, context.temp_allocator))
		}
		pg_append(&out, pg_command_complete(fmt.tprintf("SELECT %d", len(result.rows))))
	} else {
		pg_append(&out, pg_command_complete("OK"))
	}
	pg_append(&out, pg_ready_for_query('I'))
	return out[:]
}

// pg_is_startup recognizes the untyped startup packet (no type byte, protocol
// code in the second word), so a transport can route HTTP and PostgreSQL
// clients on the same port.
pg_is_startup :: proc(data: []u8) -> bool {
	if len(data) < 8 do return false
	code := u32(pg_get_i32(data, 4))
	return code == PG_PROTOCOL_3 || code == PG_SSL_REQUEST
}

// --- Extended query --------------------------------------------------------

// Pg_Portal is one bound statement waiting for Execute. Parameters are decoded
// from the text format the client sent.
Pg_Portal :: struct {
	sql:    string,
	params: []Value,
	// formats lists one result format code per column (0 text, 1 binary); an
	// empty list means text.
	formats: []i16,
	// ran is set when a Describe of this portal ran the statement: `answer` holds
	// what Execute will send (the rows and the CommandComplete, or the error), so
	// the column types Describe announced are the ones the rows are encoded in,
	// and the statement runs once.
	ran:     bool,
	answer:  []u8,
}

// Pg_Statement is a parsed statement: its SQL and the parameter type OIDs the
// client declared (0 means unspecified).
Pg_Statement :: struct {
	sql:         string,
	param_types: []u32,
}

// Pg_Session keeps the prepared statements and portals of one connection, and
// the transaction a `BEGIN` opened. While `tx` is set the connection holds the
// store's write lock, so the transport must not let another statement in until
// it is closed (see pg_session_in_transaction).
Pg_Session :: struct {
	statements: map[string]Pg_Statement,
	portals:    map[string]Pg_Portal,
	tx:         ^Tx,
	// failed is PostgreSQL's aborted transaction: a statement failed after BEGIN,
	// and everything but ROLLBACK (or COMMIT, which rolls back) is refused.
	failed:     bool,
	// skip is the extended protocol's error rule: after an ErrorResponse every
	// message is discarded until the next Sync, which answers ReadyForQuery.
	skip:       bool,
	// owner is the identity the server gave this connection: LISTEN records it and
	// NOTIFY delivers to it.
	owner:      u64,
	// connection is the engine session the connection's statements run in (A5):
	// made on its first message, on the host's store.
	connection: Session,
	// copy is a COPY FROM STDIN waiting for its CopyDone. The parsed statement
	// keeps its own arena, because the rows arrive after the Query message is
	// gone.
	copy:       ^Pg_Copy,
}

// PG_MAX_COPY_BYTES caps the rows one COPY FROM STDIN may send: they are held
// until CopyDone. PG_MAX_PREPARED caps the statements, and the portals, a
// connection may keep, and PG_MAX_PREPARED_BYTES what they hold together: a
// client could Parse named statements without end (AUDIT-16 NET-11).
PG_MAX_COPY_BYTES :: 64 << 20
PG_MAX_PREPARED :: 1024
PG_MAX_PREPARED_BYTES :: 64 << 20

// pg_session_held is what a connection's statements and portals hold.
@(private)
pg_session_held :: proc(session: ^Pg_Session) -> int {
	total := 0
	for key, statement in session.statements do total += len(key) + len(statement.sql) + len(statement.param_types) * 4
	for key, portal in session.portals {
		total += len(key) + len(portal.sql) + len(portal.answer) + len(portal.formats) * 2
		for value in portal.params do total += int(value_wire_size(value))
	}
	return total
}

// pg_portal_free frees what a portal owns, not its key.
@(private)
pg_portal_free :: proc(portal: Pg_Portal) {
	for value in portal.params do value_deep_free(value, context.allocator)
	delete(portal.params)
	delete(portal.formats)
	delete(portal.answer)
	delete(portal.sql)
}

// Pg_Copy is a COPY ... FROM STDIN in progress: the statement that started it and
// the bytes the client has sent so far.
Pg_Copy :: struct {
	query:  Query,
	stmt:   Copy_Stmt,
	buffer: [dynamic]u8,
	// extended is a COPY an Execute started: its client already sent the Sync
	// that ends the exchange and sends another after CopyDone, so the copy
	// ends without a ReadyForQuery of its own (libpq, and psycopg on it).
	extended: bool,
}

// pg_copy_ready ends a COPY FROM STDIN. A simple Query's copy owns its
// ReadyForQuery; an Execute's leaves it to the client's next Sync and, after an
// error, skips what the client sends until then.
@(private)
pg_copy_ready :: proc(out: ^[dynamic]u8, session: ^Pg_Session, extended: bool) {
	if extended {
		if pg_has_error(out[:]) do session.skip = true
		return
	}
	pg_append(out, pg_ready_for_query(pg_session_status(session)))
}

@(private)
pg_copy_destroy :: proc(copy: ^Pg_Copy) {
	if copy == nil do return
	query_destroy(&copy.query)
	delete(copy.buffer)
	free(copy)
}

// pg_copy_message answers the messages that belong to a COPY FROM STDIN: the
// client sends CopyData until CopyDone, and CopyFail to give up.
@(private)
pg_copy_message :: proc(host: ^Host, session: ^Pg_Session, data: []u8) -> []u8 {
	kind := data[0]
	length := int(pg_get_i32(data, 1))
	if length < 4 || 1 + length > len(data) do return pg_error_response("bad COPY message")
	body := data[5:1 + length]
	extended := session.copy.extended
	switch kind {
	case 'S', 'H':
		// PostgreSQL ignores Sync and Flush in copy-in mode: an Execute's client
		// sent its Sync before the rows.
		return nil
	case 'd':
		// The rows are held until CopyDone, so what one COPY may send is capped:
		// without it a client grew the server by every byte it streamed (AUDIT-16
		// NET-9). Past the cap the COPY fails as a CopyFail does, and the rest of
		// its CopyData is ignored, as PostgreSQL ignores it after an error.
		if len(session.copy.buffer) + len(body) > PG_MAX_COPY_BYTES {
			pg_copy_destroy(session.copy)
			session.copy = nil
			if session.tx != nil do session.failed = true
			out := make([dynamic]u8, 0, 128)
			pg_append(&out, pg_error_response(fmt.tprintf("COPY data is more than the %d MiB one COPY may send: split it into several", PG_MAX_COPY_BYTES >> 20), "54000"))
			pg_copy_ready(&out, session, extended)
			return out[:]
		}
		append(&session.copy.buffer, ..body)
		return nil
	case 'f':
		// CopyFail carries a reason, and the statement is over: the transaction
		// it ran in is aborted, as PostgreSQL aborts it.
		reason, _ := pg_read_cstring(body)
		pg_copy_destroy(session.copy)
		session.copy = nil
		if session.tx != nil do session.failed = true
		out := make([dynamic]u8, 0, 128)
		pg_append(&out, pg_error_response(fmt.tprintf("COPY from stdin failed: %s", reason), "57014"))
		pg_copy_ready(&out, session, extended)
		return out[:]
	case 'c':
		out := make([dynamic]u8, 0, 128)
		tx, own, locked := pg_copy_tx(host, session)
		if locked.kind != .None {
			pg_copy_destroy(session.copy)
			session.copy = nil
			pg_append(&out, pg_error_from(locked))
			error_free(&locked)
			pg_copy_ready(&out, session, extended)
			return out[:]
		}
		count, insert_err := copy_insert(tx, session.copy.stmt, string(session.copy.buffer[:]))
		pg_copy_destroy(session.copy)
		session.copy = nil
		if insert_err.kind != .None {
			if session.tx != nil do session.failed = true
			if own do tx_rollback(tx)
			pg_append(&out, pg_error_from(insert_err))
			error_free(&insert_err)
			pg_copy_ready(&out, session, extended)
			return out[:]
		}
		if own {
			if commit_err := tx_commit(tx); commit_err.kind != .None {
				pg_append(&out, pg_error_from(commit_err))
				error_free(&commit_err)
				pg_copy_ready(&out, session, extended)
				return out[:]
			}
		}
		pg_append(&out, pg_command_complete(fmt.tprintf("COPY %d", count)))
		pg_copy_ready(&out, session, extended)
		return out[:]
	}
	return pg_error_response("unexpected message during COPY FROM STDIN")
}

// pg_copy_tx is the transaction a COPY runs in: the session's own, or one opened
// for the statement (the second answer says it belongs to COPY and must commit).
@(private)
pg_copy_tx :: proc(host: ^Host, session: ^Pg_Session) -> (^Tx, bool, Error) {
	if session != nil && session.tx != nil do return session.tx, false, ERROR_NONE
	// Another connection's transaction may hold the writer: the wait is the
	// session's, and giving up is an error the client reads (AUDIT-14 C-4).
	tx, locked := tx_begin_write_checked(host_session(host))
	return tx, true, locked
}

// pg_copy_parse parses a statement and keeps its query alive when it is a COPY:
// the statement's names live in the query's own arena.
@(private)
pg_copy_parse :: proc(sql: string) -> (Copy_Stmt, Query, bool) {
	query, parse_err := sql_parse(sql)
	if parse_err.kind != .None {
		error_free(&parse_err)
		return {}, {}, false
	}
	if stmt, is_copy := query.statement.(Copy_Stmt); is_copy do return stmt, query, true
	query_destroy(&query)
	return {}, {}, false
}

// pg_is_copy says a statement starts with COPY: the cheap test before a parse.
@(private)
pg_is_copy :: proc(sql: string) -> bool {
	trimmed := strings.trim_left_space(sql)
	return len(trimmed) >= 4 && strings.equal_fold(trimmed[:4], "copy")
}

// pg_copy_start answers a COPY that a client drives: CopyInResponse for FROM
// STDIN (the rows follow as CopyData) and the whole copy for TO STDOUT. It
// answers false for any other statement, which runs the usual way.
@(private)
pg_copy_start :: proc(host: ^Host, session: ^Pg_Session, out: ^[dynamic]u8, sql: string) -> bool {
	// Only a COPY statement can be one: the check is a prefix so a SELECT never
	// pays for a second parse.
	trimmed := strings.trim_left_space(sql)
	if len(trimmed) < 4 || !strings.equal_fold(trimmed[:4], "copy") do return false
	stmt, query, is_copy := pg_copy_parse(sql)
	if !is_copy do return false
	if stmt.target == .File {
		// A file is the server's business: the statement runs as any other.
		query_destroy(&query)
		return false
	}
	if stmt.from {
		if session.tx != nil && session.failed {
			query_destroy(&query)
			pg_append(out, pg_error_response(PG_ABORTED, "25P02"))
			return true
		}
		tx, own, locked := pg_copy_tx(host, session)
		if locked.kind != .None {
			query_destroy(&query)
			pg_append(out, pg_error_from(locked))
			error_free(&locked)
			return true
		}
		columns := copy_column_count(tx, stmt)
		if own do tx_end(tx)
		pg_append(out, pg_copy_response('G', columns))
		session.copy = new(Pg_Copy)
		session.copy.query = query
		session.copy.stmt = stmt
		return true
	}
	// COPY ... TO STDOUT: the rows go out as CopyData.
	tx, own, locked := pg_copy_tx(host, session)
	if locked.kind != .None {
		query_destroy(&query)
		pg_append(out, pg_error_from(locked))
		error_free(&locked)
		return true
	}
	row_ends := make([dynamic]int, 0, 64, context.temp_allocator)
	query_columns := 0
	text, count, copy_err := copy_rows_to_text(tx, stmt, context.temp_allocator, &row_ends, &query_columns)
	columns := stmt.query != nil ? query_columns : copy_column_count(tx, stmt)
	if own do tx_end(tx)
	query_destroy(&query)
	if copy_err.kind != .None {
		pg_append(out, pg_error_from(copy_err))
		error_free(&copy_err)
		return true
	}
	pg_append(out, pg_copy_response('H', columns))
	start := 0
	for end in row_ends {
		pg_append(out, pg_message('d', transmute([]u8)text[start:end]))
		start = end
	}
	pg_append(out, pg_message('c', nil))
	pg_append(out, pg_command_complete(fmt.tprintf("COPY %d", count)))
	return true
}

@(private)
pg_copy_response :: proc(kind: u8, columns: int) -> []u8 {
	body := make([dynamic]u8, 0, 1 + 2 + 2 * columns)
	// The overall format is one byte (Int8), then the column count and a
	// format per column. Two bytes here made libpq read the count as 0 and
	// wait forever: a socket client that read the same layout never noticed.
	append(&body, 0) // every column is text
	pg_put_i16(&body, i16(columns))
	for _ in 0 ..< columns do pg_put_i16(&body, 0)
	out := pg_message(kind, body[:])
	delete(body)
	return out
}

// pg_session_in_transaction reports whether a BEGIN is open on this connection.
pg_session_in_transaction :: proc(session: ^Pg_Session) -> bool {
	return session != nil && session.tx != nil
}

// pg_session_status is the ReadyForQuery status byte: idle, in a transaction, or
// in a failed one.
@(private)
pg_session_status :: proc(session: ^Pg_Session) -> u8 {
	if session == nil || session.tx == nil do return 'I'
	return session.failed ? 'E' : 'T'
}

pg_session_init :: proc() -> ^Pg_Session {
	session := new(Pg_Session)
	session.statements = make(map[string]Pg_Statement)
	session.portals = make(map[string]Pg_Portal)
	return session
}

pg_session_destroy :: proc(session: ^Pg_Session) {
	if session == nil do return
	// A connection that goes away inside a transaction loses it, as in PostgreSQL.
	if session.copy != nil {
		pg_copy_destroy(session.copy)
		session.copy = nil
	}
	if session.tx != nil {
		tx_rollback(session.tx)
		session.tx = nil
	}
	for key, statement in session.statements {
		delete(statement.sql)
		delete(statement.param_types)
		delete(key)
	}
	delete(session.statements)
	for name, portal in session.portals {
		for value in portal.params do value_deep_free(value, context.allocator)
		delete(portal.params)
		delete(portal.formats)
		delete(portal.answer)
		delete(portal.sql)
		delete(name)
	}
	delete(session.portals)
	session_destroy(&session.connection)
	free(session)
}

@(private)
pg_parse_complete :: proc() -> []u8 {
	return pg_message('1', nil)
}

@(private)
pg_bind_complete :: proc() -> []u8 {
	return pg_message('2', nil)
}

@(private)
pg_close_complete :: proc() -> []u8 {
	return pg_message('3', nil)
}

@(private)
pg_no_data :: proc() -> []u8 {
	return pg_message('n', nil)
}

// pg_value_from_text turns one text-format parameter whose type the client left
// open into a value. Only a number is guessed: PostgreSQL types such a parameter
// by where it lands, and a column coerces a number written as text back; 'null',
// 'true' and 'false' are text the client sent, never NULL or a boolean.
pg_value_from_text :: proc(text: string) -> Value {
	// Only a number written the one way it would be printed back is read as
	// one: '00123', '0x10' and '1_000' stay text, and an integer past 64 bits
	// is not wrapped (strconv takes prefixes and separators, and wraps).
	if pg_text_is_decimal(text) {
		if number, ok := parse_i64_decimal(text); ok do return value_int(number)
		if text[0] != '-' && pg_u64_fits(text) {
			number: u64
			for c in text do number = number * 10 + u64(c - '0')
			return value_uint(number)
		}
		return value_string(strings.clone(text))
	}
	if pg_text_is_real(text) {
		if number, ok := strconv.parse_f64(text); ok do return value_float(number)
	}
	return value_string(strings.clone(text))
}

// pg_bool_text reads PostgreSQL's spellings of a boolean: t, true, y, yes, on
// and 1, and their opposites, in any case and with blanks around.
pg_bool_text :: proc(input: string) -> (value: bool, ok: bool) {
	text := strings.trim_space(input)
	switch {
	case strings.equal_fold(text, "t"), strings.equal_fold(text, "true"), strings.equal_fold(text, "y"),
	     strings.equal_fold(text, "yes"), strings.equal_fold(text, "on"), text == "1":
		return true, true
	case strings.equal_fold(text, "f"), strings.equal_fold(text, "false"), strings.equal_fold(text, "n"),
	     strings.equal_fold(text, "no"), strings.equal_fold(text, "off"), text == "0":
		return false, true
	}
	return false, false
}

// pg_decode_text_param reads a text parameter as the type the client declared
// for it. A type the engine keeps as text (date, time, json, uuid) stays text;
// an open one (OID 0) is guessed by pg_value_from_text.
@(private)
pg_decode_text_param :: proc(text: string, oid: u32) -> (Value, bool) {
	switch oid {
	case 25, 1043, 1042, 18, 19, 114, 3802, 1082, 1083, 1266, 2950:
		return value_string(strings.clone(text)), true
	case 16:
		flag, ok := pg_bool_text(text)
		return value_bool(flag), ok
	case 20, 21, 23, 26:
		number, ok := parse_i64_decimal(strings.trim_space(text))
		return value_int(number), ok
	case 1700:
		// A numeric parameter is exact, as the column it is compared with or
		// stored in; past 38 digits it is the nearest real.
		trimmed := strings.trim_space(text)
		if exact, ok := decimal_parse_value(trimmed); ok do return exact, true
		number, ok := strconv.parse_f64(trimmed)
		return value_float(number), ok
	case 700, 701:
		trimmed := strings.trim_space(text)
		if number, ok := parse_i64_decimal(trimmed); ok && pg_text_is_decimal(trimmed) do return value_int(number), true
		number, ok := strconv.parse_f64(trimmed)
		return value_float(number), ok
	case 1114, 1184:
		us, ok := pg_timestamp_parse(text)
		return value_timestamp(Timestamp(us)), ok
	case 1186:
		us, ok := pg_interval_parse(text)
		return value_duration(Duration(us)), ok
	case 1000, 1005, 1007, 1016, 1021, 1022, 1231, 1009, 1015, 1014, 1115:
		// An array literal, `{1,2}`: psycopg sends a list this way, typed by
		// its elements, for `x = ANY(%s)`.
		inner: Column_Type
		switch oid {
		case 1000:
			inner = Column_Type{kind = .Bool}
		case 1005, 1007, 1016:
			inner = Column_Type{kind = .Int, width = 8}
		case 1021, 1022, 1231:
			inner = Column_Type{kind = .Float, width = 8}
		case 1115:
			inner = Column_Type{kind = .Timestamp}
		case:
			inner = Column_Type{kind = .String}
		}
		parsed, parse_err := array_parse_text(text, inner)
		if parse_err.kind != .None {
			error_free(&parse_err)
			return value_string(strings.clone(text)), true
		}
		return value_clone(parsed, context.allocator), true
	case 17:
		// bytea in its hex form; anything else is the bytes as sent.
		if strings.has_prefix(text, "\\x") {
			hex := text[2:]
			if len(hex) % 2 != 0 do return {}, false
			raw := make([]u8, len(hex) / 2)
			for i in 0 ..< len(raw) {
				high, high_ok := pg_hex_digit(hex[i * 2])
				low, low_ok := pg_hex_digit(hex[i * 2 + 1])
				if !high_ok || !low_ok {
					delete(raw)
					return {}, false
				}
				raw[i] = high << 4 | low
			}
			return value_bytes(raw), true
		}
		raw := make([]u8, len(text))
		copy(raw, text)
		return value_bytes(raw), true
	}
	return pg_value_from_text(text), true
}

@(private)
pg_hex_digit :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9':
		return c - '0', true
	case 'a' ..= 'f':
		return c - 'a' + 10, true
	case 'A' ..= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}

@(private)
pg_get_i64 :: proc(data: []u8, at: int) -> i64 {
	big := u64(0)
	for byte in data[at:at + 8] do big = big << 8 | u64(byte)
	return i64(big)
}

// PG_EPOCH_US is 2000-01-01 in microseconds since 1970: PostgreSQL's binary
// dates and timestamps count from it.
PG_EPOCH_US :: i64(946_684_800_000_000)

// pg_decode_binary_numeric reads numeric's binary form (digit count, weight,
// sign, scale, then base-10000 digits) into its text, then into a number.
@(private)
pg_decode_binary_numeric :: proc(data: []u8) -> (Value, bool) {
	if len(data) < 8 do return {}, false
	count := int(u16(data[0]) << 8 | u16(data[1]))
	weight := int(i16(u16(data[2]) << 8 | u16(data[3])))
	sign := u16(data[4]) << 8 | u16(data[5])
	scale := int(u16(data[6]) << 8 | u16(data[7]))
	if len(data) != 8 + count * 2 || scale > 1000 do return {}, false
	if sign == 0xC000 do return value_float(math.nan_f64()), true
	if sign != 0 && sign != 0x4000 do return {}, false
	builder := strings.builder_make(context.temp_allocator)
	if sign == 0x4000 do strings.write_byte(&builder, '-')
	digit :: proc(data: []u8, i, count: int) -> int {
		if i < 0 || i >= count do return 0
		return int(u16(data[8 + i * 2]) << 8 | u16(data[9 + i * 2]))
	}
	if weight < 0 {
		strings.write_byte(&builder, '0')
	} else {
		for i in 0 ..= weight {
			if i == 0 do fmt.sbprintf(&builder, "%d", digit(data, i, count))
			else do fmt.sbprintf(&builder, "%04d", digit(data, i, count))
		}
	}
	if scale > 0 {
		strings.write_byte(&builder, '.')
		fraction := strings.builder_make(context.temp_allocator)
		for i := weight + 1; len(strings.to_string(fraction)) < scale; i += 1 {
			fmt.sbprintf(&fraction, "%04d", digit(data, i, count))
		}
		strings.write_string(&builder, strings.to_string(fraction)[:scale])
	}
	text := strings.to_string(builder)
	if exact, ok := decimal_parse_value(text); ok do return exact, true
	number, ok := strconv.parse_f64(text)
	return value_float(number), ok
}

// pg_decode_binary_array reads a one-dimensional array in binary form, each
// element decoded as its declared element type.
@(private)
pg_decode_binary_array :: proc(data: []u8) -> (Value, bool) {
	if len(data) < 12 do return {}, false
	dims := int(pg_get_i32(data, 0))
	element_oid := u32(pg_get_i32(data, 8))
	if dims == 0 do return Value{kind = .Array, list = make([]Value, 0)}, true
	if dims != 1 || len(data) < 20 do return {}, false
	count := int(pg_get_i32(data, 12))
	if count < 0 || count > (len(data) - 20) / 4 do return {}, false
	items := make([]Value, count)
	at := 20
	for i in 0 ..< count {
		if at + 4 > len(data) {
			for item in items[:i] do value_deep_free(item, context.allocator)
			delete(items)
			return {}, false
		}
		length := int(pg_get_i32(data, at))
		at += 4
		if length < 0 {
			items[i] = value_null()
			continue
		}
		item: Value
		ok := false
		if length <= len(data) - at do item, ok = pg_decode_param(data[at:at + length], true, element_oid)
		if !ok {
			for decoded in items[:i] do value_deep_free(decoded, context.allocator)
			delete(items)
			return {}, false
		}
		items[i] = item
		at += length
	}
	return Value{kind = .Array, list = items}, true
}

// pg_text_is_decimal says a text is an integer in its canonical form: an
// optional minus and digits without a leading zero.
@(private)
pg_text_is_decimal :: proc(text: string) -> bool {
	digits := len(text) > 0 && text[0] == '-' ? text[1:] : text
	if len(digits) == 0 || (digits[0] == '0' && len(digits) > 1) do return false
	for c in digits {
		if c < '0' || c > '9' do return false
	}
	return true
}

// pg_u64_fits says a canonical decimal text is at most 18446744073709551615.
@(private)
pg_u64_fits :: proc(text: string) -> bool {
	limit :: "18446744073709551615"
	return len(text) < len(limit) || (len(text) == len(limit) && text <= limit)
}

// pg_text_is_real says a text is a decimal real: digits with a fraction or an
// exponent, and no leading zero before other digits.
@(private)
pg_text_is_real :: proc(text: string) -> bool {
	number, integer := sqlite_numeric_prefix(text)
	if len(number) != len(text) || integer do return false
	digits := number[0] == '-' || number[0] == '+' ? number[1:] : number
	if number[0] == '+' do return false
	return !(len(digits) > 1 && digits[0] == '0' && digits[1] >= '0' && digits[1] <= '9')
}

// pg_decode_param turns one Bind parameter into a value. A text parameter is
// read as the type the client declared, or guessed by shape when it declared
// none; a binary one needs the declared type. A driver sends dates, timestamps,
// numerics and arrays in binary (psycopg does).
pg_decode_param :: proc(data: []u8, binary: bool, oid: u32) -> (Value, bool) {
	if !binary do return pg_decode_text_param(string(data), oid)
	switch oid {
	case 26: // oid
		if len(data) != 4 do return {}, false
		return value_int(i64(u32(pg_get_i32(data, 0)))), true
	case 1114, 1184: // timestamp, timestamptz: microseconds from 2000-01-01
		if len(data) != 8 do return {}, false
		return value_timestamp(Timestamp(pg_get_i64(data, 0) + PG_EPOCH_US)), true
	case 1082: // date: days from 2000-01-01, kept as its text
		if len(data) != 4 do return {}, false
		year, month, day := db_civil_from_days(i64(i32(pg_get_i32(data, 0))) + PG_EPOCH_US / US_PER_DAY)
		return value_string(fmt.aprintf("%04d-%02d-%02d", year, month, day)), true
	case 1083: // time: microseconds since midnight, kept as its text
		if len(data) != 8 do return {}, false
		us := pg_get_i64(data, 0)
		if us < 0 || us > US_PER_DAY do return {}, false
		seconds, micros := us / 1_000_000, us % 1_000_000
		if micros == 0 do return value_string(fmt.aprintf("%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)), true
		return value_string(fmt.aprintf("%02d:%02d:%02d.%06d", seconds / 3600, seconds / 60 % 60, seconds % 60, micros)), true
	case 1186: // interval: microseconds, days, months (a month is thirty days)
		if len(data) != 16 do return {}, false
		days := i64(i32(pg_get_i32(data, 8)))
		months := i64(i32(pg_get_i32(data, 12)))
		return value_duration(Duration(pg_get_i64(data, 0) + (days + months * 30) * US_PER_DAY)), true
	case 1700:
		return pg_decode_binary_numeric(data)
	case 114: // json is its text
		return value_string(strings.clone(string(data))), true
	case 3802: // jsonb: a version byte, then the text
		if len(data) < 1 || data[0] != 1 do return {}, false
		return value_string(strings.clone(string(data[1:]))), true
	case 1000, 1001, 1005, 1007, 1016, 1021, 1022, 1009, 1015, 1014, 2951, 1115, 1182, 1231:
		return pg_decode_binary_array(data)
	case 21: // int2
		if len(data) != 2 do return {}, false
		return value_int(i64(i16(u16(data[0]) << 8 | u16(data[1])))), true
	case 23: // int4
		if len(data) != 4 do return {}, false
		return value_int(i64(i32(pg_get_i32(data, 0)))), true
	case 20: // int8
		if len(data) != 8 do return {}, false
		big := u64(0)
		for byte in data do big = big << 8 | u64(byte)
		return value_int(i64(big)), true
	case 700: // float4
		if len(data) != 4 do return {}, false
		bits := u32(data[0]) << 24 | u32(data[1]) << 16 | u32(data[2]) << 8 | u32(data[3])
		return value_float(f64(transmute(f32)bits)), true
	case 701: // float8
		if len(data) != 8 do return {}, false
		big := u64(0)
		for byte in data do big = big << 8 | u64(byte)
		return value_float(transmute(f64)big), true
	case 16: // bool
		if len(data) != 1 do return {}, false
		return value_bool(data[0] != 0), true
	case 25, 1043, 1042: // text, varchar, bpchar
		return value_string(strings.clone(string(data))), true
	case 17: // bytea
		raw := make([]u8, len(data))
		copy(raw, data)
		return value_bytes(raw), true
	case 2950: // uuid
		if len(data) != 16 do return {}, false
		uuid: Uuid
		copy(uuid[:], data)
		return value_uuid(uuid), true
	}
	return {}, false
}

// pg_type_oid is the PostgreSQL type OID advertised for a value kind.
// pg_array_oid is the array type of an element type, as PostgreSQL numbers them
// (`_int4` is 1007). A driver uses it to decide how to read the column.
pg_array_oid :: proc(element: u32) -> u32 {
	switch element {
	case 16:
		return 1000 // _bool
	case 17:
		return 1001 // _bytea
	case 21:
		return 1005 // _int2
	case 23:
		return 1007 // _int4
	case 20:
		return 1016 // _int8
	case 700:
		return 1021 // _float4
	case 701:
		return 1022 // _float8
	case 25:
		return 1009 // _text
	case 1043:
		return 1015 // _varchar
	case 1042:
		return 1014 // _bpchar
	case 1231:
		return 1231 // _numeric
	case 2950:
		return 2951 // _uuid
	case 1114:
		return 1115 // _timestamp
	case 1184:
		return 1185 // _timestamptz
	case 1082:
		return 1182 // _date
	case 1083:
		return 1183 // _time
	case 1186:
		return 1187 // _interval
	}
	return 1009
}

pg_type_oid :: proc(v: Value) -> u32 {
	if v.kind == .Timestamp && v.scale == 1 do return 1184
	if v.kind == .Array {
		// The array's own type: PostgreSQL numbers one per element type, and a
		// driver reads the elements according to it. An empty array is text[].
		for item in v.list {
			oid := pg_type_oid(item)
			if oid != 25 do return pg_array_oid(oid)
		}
		return 1009
	}
	return type_info(v.kind).pg_oid
}

pg_parameter_description :: proc(types: []u32) -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	pg_put_i16(&body, i16(len(types)))
	for oid in types do pg_put_i32(&body, i32(oid))
	return pg_message('t', body[:])
}

// pg_describe_select answers Describe with a RowDescription. It plans the
// statement instead of running it: the columns come from the AST and the
// catalog, so Describe has no side effects and cannot fail on bad data.
pg_describe_select :: proc(host: ^Host, sql: string) -> []u8 {
	columns, plan_ok := pg_describe_plan(host, sql)
	if plan_ok {
		defer {
			for column in columns do delete(column)
			delete(columns)
		}
		if len(columns) == 0 do return pg_no_data()
		return pg_row_description(columns)
	}
	// Unknown shape: fall back to evaluating a SELECT with neutralized
	// placeholders, which still yields the column set.
	upper := strings.to_upper(strings.trim_space(sql), context.temp_allocator)
	if !strings.has_prefix(upper, "SELECT") && !strings.has_prefix(upper, "WITH") {
		return pg_no_data()
	}
	describe_sql := pg_neutralize_params(sql)
	defer delete(describe_sql)
	result, exec_err := sql_execute_in(host_session(host), describe_sql)
	if exec_err.kind != .None {
		error_free(&exec_err)
		return pg_no_data()
	}
	defer sql_result_destroy(&result)
	if len(result.columns) == 0 do return pg_no_data()
	oids := pg_column_oids(result.columns, result.rows)
	defer delete(oids)
	return pg_row_description_typed(result.columns, oids)
}

// pg_describe_plan expands the projections of a single SELECT against the
// catalog schemas. It returns false when the statement is not a SELECT or a
// referenced table is missing.
pg_describe_plan :: proc(host: ^Host, sql: string) -> (columns: []string, ok: bool) {
	query, parse_err := sql_parse(sql)
	if parse_err.kind != .None {
		error_free(&parse_err)
		return nil, false
	}
	defer query_destroy(&query)
	stmt, is_select := query.statement.(Select_Stmt)
	if !is_select do return nil, false

	sync.shared_lock(&host.store.mutex)
	sources := make([dynamic]Source, 0, 1 + len(stmt.joins), context.temp_allocator)
	if len(stmt.from.name) > 0 {
		table, table_err := store_table(host.store, stmt.from.name)
		if table_err.kind != .None {
			sync.shared_unlock(&host.store.mutex)
			return nil, false
		}
		append(&sources, Source{table = table, alias = stmt.from.alias})
		for join in stmt.joins {
			join_table, join_err := store_table(host.store, join.table.name)
			if join_err.kind != .None {
				sync.shared_unlock(&host.store.mutex)
				return nil, false
			}
			append(&sources, Source{table = join_table, alias = join.table.alias})
		}
	}
	names := make([dynamic]string, 0, len(stmt.projections))
	// The expanded expressions are only a by-product here: they go into a
	// scratch arena, and the names (cloned into the heap) are what is kept.
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != .None {
		sync.shared_unlock(&host.store.mutex)
		return nil, false
	}
	defer virtual.arena_destroy(&scratch)
	_ = expand_projections(sources[:], stmt.joins, stmt.projections, &names, arena_allocator_guarded(&scratch))
	sync.shared_unlock(&host.store.mutex)
	return names[:], true
}

// pg_neutralize_params replaces every `?` outside quotes with NULL so a
// statement can be evaluated without bound parameters.
pg_neutralize_params :: proc(sql: string) -> string {
	builder := strings.builder_make()
	in_string := false
	for ch in sql {
		if ch == '\'' do in_string = !in_string
		if ch == '?' && !in_string {
			strings.write_string(&builder, "NULL")
			continue
		}
		strings.write_rune(&builder, ch)
	}
	return strings.to_string(builder)
}

// pg_column_oids picks one OID per column from the first non-null value; text is
// the fallback for unknown or empty columns.
pg_column_oids :: proc(columns: []string, rows: [][]Value) -> []u32 {
	oids := make([]u32, len(columns))
	for i in 0 ..< len(columns) do oids[i] = 25
	for row in rows {
		for value, i in row {
			if i >= len(oids) do break
			if value.kind == .Null || oids[i] != 25 do continue
			oids[i] = pg_type_oid(value)
		}
	}
	return oids
}

pg_row_description_typed :: proc(columns: []string, oids: []u32) -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	pg_put_i16(&body, i16(len(columns)))
	for column, i in columns {
		oid := i < len(oids) ? oids[i] : u32(25)
		pg_put_cstring(&body, column)
		pg_put_i32(&body, 0)
		pg_put_i16(&body, 0)
		pg_put_i32(&body, i32(oid))
		pg_put_i16(&body, i16(pg_oid_width(oid)))
		pg_put_i32(&body, -1)
		pg_put_i16(&body, 0)
	}
	return pg_message('T', body[:])
}

@(private)
pg_oid_width :: proc(oid: u32) -> i32 {
	switch oid {
	case 16:
		return 1
	case 21:
		return 2
	case 23:
		return 4
	case 20, 701, 1114, 1186:
		return 8
	case 2950:
		return 16
	}
	return -1
}

// pg_data_row_binary writes values in binary format; a column whose OID has no
// binary encoder falls back to text.
pg_data_row_binary :: proc(row: []Value, oids: []u32, formats: []i16) -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	pg_put_i16(&body, i16(len(row)))
	for value, i in row {
		if value.kind == .Null {
			pg_put_i32(&body, -1)
			continue
		}
		binary := len(formats) == 1 ? formats[0] == 1 : i < len(formats) && formats[i] == 1
		oid := i < len(oids) ? oids[i] : u32(25)
		if binary && oid == 20 && value.kind == .Int {
			pg_put_i32(&body, 8)
			big := u64(value.i)
			for shift := 56; shift >= 0; shift -= 8 do append(&body, u8(big >> u64(shift)))
			continue
		}
		if binary && oid == 1114 && value.kind == .Timestamp {
			// PostgreSQL's binary timestamp counts microseconds from 2000-01-01.
			pg_put_i32(&body, 8)
			big := u64(value.i - 946_684_800_000_000)
			for shift := 56; shift >= 0; shift -= 8 do append(&body, u8(big >> u64(shift)))
			continue
		}
		if binary && oid == 701 && value.kind == .Float {
			pg_put_i32(&body, 8)
			big := transmute(u64)value.f
			for shift := 56; shift >= 0; shift -= 8 do append(&body, u8(big >> u64(shift)))
			continue
		}
		if binary && oid == 16 && value.kind == .Bool {
			pg_put_i32(&body, 1)
			append(&body, value.b ? u8(1) : u8(0))
			continue
		}
		if binary && oid == 2950 && value.kind == .Uuid {
			pg_put_i32(&body, 16)
			uuid := value.uuid
			raw: []u8 = uuid[:]
			append(&body, ..raw)
			continue
		}
		if binary && oid == 17 && value.kind == .Bytes {
			pg_put_i32(&body, i32(len(value.bytes)))
			append(&body, ..value.bytes)
			continue
		}
		text := pg_text_value(value, context.temp_allocator)
		pg_put_i32(&body, i32(len(text)))
		append(&body, ..transmute([]u8)text)
	}
	return pg_message('D', body[:])
}

// pg_handle_session_message is pg_handle_message plus the extended-query
// protocol. Extended statements are executed in text format; a binary format
// request is refused with an error instead of returning corrupt bytes.
pg_handle_session_message :: proc(
	host: ^Host,
	session: ^Pg_Session,
	data: []u8,
) -> (response: []u8, close: bool) {
	// The message runs in the connection's session: a PostgreSQL connection
	// proves the server's password, not an identity, so it starts as nobody,
	// and what a SET inside it changes is its own (A5).
	if session.connection.store != host.store {
		session_init(&session.connection, host.store)
		session.connection.owner = session.owner
		session.connection.postgres = true
		session.connection.writer_wait, session.connection.writer_wait_ctx = host.writer_wait, host.writer_wait_ctx
	}
	outer := host.session
	host.session = &session.connection
	defer host.session = outer
	return pg_handle_session_message_in(host, session, data)
}

@(private)
pg_handle_session_message_in :: proc(
	host: ^Host,
	session: ^Pg_Session,
	data: []u8,
) -> (response: []u8, close: bool) {
	if len(data) < 5 do return pg_error_response("short message"), true
	if session.copy != nil do return pg_copy_message(host, session, data), false
	// CopyData, CopyDone and CopyFail after a COPY failed are ignored, as
	// PostgreSQL ignores them: a client streams on until it sees the error.
	if data[0] == 'd' || data[0] == 'c' || data[0] == 'f' do return nil, false
	if data[0] == 'Q' {
		length := int(pg_get_i32(data, 1))
		if length < 4 || 1 + length > len(data) {
			return pg_error_response("bad Query length"), true
		}
		sql, _ := pg_read_cstring(data[5:1 + length])
		return pg_session_simple_query(host, session, sql), false
	}
	if data[0] != 'P' && data[0] != 'B' && data[0] != 'D' && data[0] != 'E' && data[0] != 'S' && data[0] != 'H' && data[0] != 'C' {
		return pg_handle_message(host, data)
	}
	length := int(pg_get_i32(data, 1))
	if length < 4 || 1 + length > len(data) {
		return pg_error_response("bad message length"), true
	}
	body := data[5:1 + length]
	if session.skip && data[0] != 'S' do return nil, false
	out := make([dynamic]u8, 0, 128)
	defer if pg_has_error(out[:]) do session.skip = true
	switch data[0] {
	case 'P':
		name, consumed := pg_read_cstring(body)
		if consumed == 0 do return pg_out_fail(&out, pg_error_response("bad Parse")), true
		rest := body[consumed:]
		sql, sql_consumed := pg_read_cstring(rest)
		if sql_consumed == 0 do return pg_out_fail(&out, pg_error_response("bad Parse")), true
		if existing, found := session.statements[name]; found {
			delete(existing.sql)
			delete(existing.param_types)
			// Free the key the map owns. `name` points into the network buffer:
			// freeing it crashed the server on the second unnamed Parse, which is
			// what every driver sends.
			stored_key, _ := delete_key(&session.statements, name)
			delete(stored_key)
		}
		types_rest := rest[sql_consumed:]
		// Every count a client sends is checked against the bytes after it,
		// as PostgreSQL checks them: a negative or too large one sliced past
		// the message and stopped the server (AUDIT-14 R-7).
		param_count := int(pg_get_i16(types_rest, 0))
		if len(types_rest) < 2 || param_count < 0 || 2 + param_count * 4 > len(types_rest) {
			return pg_out_fail(&out, pg_error_response("bad Parse: parameter types")), true
		}
		if len(session.statements) >= PG_MAX_PREPARED || pg_session_held(session) + len(name) + len(sql) + param_count * 4 > PG_MAX_PREPARED_BYTES {
			pg_append(&out, pg_error_response(fmt.tprintf("a connection keeps at most %d prepared statements and portals, holding %d MiB: close some", PG_MAX_PREPARED, PG_MAX_PREPARED_BYTES >> 20), "54000"))
			return out[:], false
		}
		param_types := make([]u32, param_count)
		for i in 0 ..< param_count {
			param_types[i] = u32(pg_get_i32(types_rest, 2 + i * 4))
		}
		session.statements[strings.clone(name)] = Pg_Statement {
			sql         = strings.clone(sql),
			param_types = param_types,
		}
		pg_append(&out, pg_parse_complete())
	case 'B':
		portal_name, consumed := pg_read_cstring(body)
		if consumed == 0 do return pg_out_fail(&out, pg_error_response("bad Bind")), true
		rest := body[consumed:]
		statement_name, statement_consumed := pg_read_cstring(rest)
		if statement_consumed == 0 do return pg_out_fail(&out, pg_error_response("bad Bind")), true
		statement, found := session.statements[statement_name]
		if !found {
			pg_append(&out, pg_error_response(fmt.tprintf("unknown statement %s", statement_name)))
			return out[:], false
		}
		cursor := rest[statement_consumed:]
		format_count := int(pg_get_i16(cursor, 0))
		if len(cursor) < 2 || format_count < 0 || 2 + format_count * 2 + 2 > len(cursor) {
			return pg_out_fail(&out, pg_error_response("bad Bind: parameter formats")), true
		}
		param_formats := cursor[2:2 + format_count * 2]
		cursor = cursor[2 + format_count * 2:]
		param_count := int(pg_get_i16(cursor, 0))
		cursor = cursor[2:]
		if param_count < 0 || param_count * 4 > len(cursor) {
			return pg_out_fail(&out, pg_error_response("bad Bind: parameter count")), true
		}
		params := make([dynamic]Value, 0, param_count)
		bind_fail :: proc(params: ^[dynamic]Value, message: string, code := "XX000") -> []u8 {
			for value in params do value_deep_free(value, context.allocator)
			delete(params^)
			return pg_error_response(message, code)
		}
		for param_index in 0 ..< param_count {
			if len(cursor) < 4 do return pg_out_fail(&out, bind_fail(&params, "bad Bind parameter")), true
			param_length := int(pg_get_i32(cursor, 0))
			cursor = cursor[4:]
			if param_length < 0 {
				append(&params, value_null())
				continue
			}
			if param_length > len(cursor) do return pg_out_fail(&out, bind_fail(&params, "bad Bind parameter")), true
			binary := format_count == 1 ? pg_get_i16(param_formats, 0) == 1 : param_index < format_count && pg_get_i16(param_formats, param_index * 2) == 1
			var_oid: u32 = 0
			if param_index < len(statement.param_types) do var_oid = statement.param_types[param_index]
			decoded, decode_ok := pg_decode_param(cursor[:param_length], binary, var_oid)
			if !decode_ok {
				// A value that does not read as its type is the client's mistake,
				// not a broken stream: PostgreSQL answers 22P02 and the session
				// goes on after the next Sync.
				pg_append(&out, bind_fail(&params, fmt.tprintf("invalid input for parameter %d (oid %d)", param_index + 1, var_oid), "22P02"))
				return out[:], false
			}
			append(&params, decoded)
			cursor = cursor[param_length:]
		}
		result_format_count := int(pg_get_i16(cursor, 0))
		if len(cursor) < 2 || result_format_count < 0 || 2 + result_format_count * 2 > len(cursor) {
			return pg_out_fail(&out, bind_fail(&params, "bad Bind: result formats")), true
		}
		cursor = cursor[2:]
		formats := make([]i16, result_format_count)
		for i in 0 ..< result_format_count do formats[i] = pg_get_i16(cursor, i * 2)
		if portal, existing := session.portals[portal_name]; existing {
			for value in portal.params do value_deep_free(value, context.allocator)
			delete(portal.params)
			delete(portal.formats)
			delete(portal.answer)
			delete(portal.sql)
			stored_key, _ := delete_key(&session.portals, portal_name)
			delete(stored_key)
		}
		held := len(portal_name) + len(statement.sql) + len(formats) * 2
		for value in params do held += int(value_wire_size(value))
		if len(session.portals) >= PG_MAX_PREPARED || pg_session_held(session) + held > PG_MAX_PREPARED_BYTES {
			delete(formats)
			pg_append(&out, bind_fail(&params, fmt.tprintf("a connection keeps at most %d prepared statements and portals, holding %d MiB: close some", PG_MAX_PREPARED, PG_MAX_PREPARED_BYTES >> 20)))
			return out[:], false
		}
		bound := make([]Value, len(params))
		copy(bound, params[:])
		delete(params)
		session.portals[strings.clone(portal_name)] = Pg_Portal {
			sql     = strings.clone(statement.sql),
			params  = bound,
			formats = formats,
		}
		pg_append(&out, pg_bind_complete())
	case 'D':
		if len(body) < 2 do return pg_out_fail(&out, pg_error_response("bad Describe")), true
		target := body[0]
		name, name_consumed := pg_read_cstring(body[1:])
		if name_consumed == 0 do return pg_out_fail(&out, pg_error_response("bad Describe")), true
		if target == 'S' {
			statement, known := session.statements[name]
			if !known {
				pg_append(&out, pg_error_response(fmt.tprintf("unknown statement %s", name)))
				return out[:], false
			}
			pg_append(&out, pg_parameter_description(pg_statement_param_types(statement)))
			pg_append(&out, pg_describe_select(host, statement.sql))
		} else if portal, known := session.portals[name]; known {
			// A portal has its values, so it can answer exactly: run it now and
			// keep what Execute will send. A COPY has no rows to describe: it
			// runs at Execute, where its data exchange starts.
			if pg_is_copy(portal.sql) {
				pg_append(&out, pg_no_data())
			} else if !portal.ran {
				description, answer := pg_portal_run(host, session, portal)
				portal.ran = true
				portal.answer = answer
				session.portals[name] = portal
				append(&out, ..description)
				delete(description)
				if pg_has_error(answer) {
					// The error belongs to this Describe; Execute has nothing left.
					append(&out, ..answer)
					delete(portal.answer)
					portal.answer = nil
					session.portals[name] = portal
				}
			} else {
				pg_append(&out, pg_no_data())
			}
		} else {
			pg_append(&out, pg_error_response(fmt.tprintf("unknown portal %s", name)))
		}
	case 'E':
		portal_name, consumed := pg_read_cstring(body)
		if consumed == 0 do return pg_out_fail(&out, pg_error_response("bad Execute")), true
		portal, found := session.portals[portal_name]
		if !found {
			pg_append(&out, pg_error_response(fmt.tprintf("unknown portal %s", portal_name)))
			return out[:], false
		}
		// No ReadyForQuery here: Sync owns it, and a client that pipelines
		// Execute messages reads one per Sync.
		if !portal.ran && pg_is_copy(portal.sql) && pg_copy_start(host, session, &out, portal.sql) {
			if session.copy != nil do session.copy.extended = true
		} else if portal.ran {
			append(&out, ..portal.answer)
			delete(portal.answer)
			portal.answer = nil
			// Executing a portal again runs it again, as PostgreSQL does for a
			// portal that has run to completion.
			portal.ran = false
			session.portals[portal_name] = portal
		} else {
			description, answer := pg_portal_run(host, session, portal)
			delete(description)
			append(&out, ..answer)
			delete(answer)
		}
	case 'S':
		session.skip = false
		// Sync ends the implicit transaction, and its portals with it, as in
		// PostgreSQL: named portals outside a BEGIN were kept for good (AUDIT-16
		// NET-11). Inside a BEGIN they last until it ends, under the cap.
		if session.tx == nil {
			for name, portal in session.portals {
				pg_portal_free(portal)
				delete(name)
			}
			clear(&session.portals)
		}
		pg_append(&out, pg_ready_for_query(pg_session_status(session)))
	case 'H':
		// Flush: the response is already buffered here.
	case 'C':
		if len(body) < 2 do return pg_out_fail(&out, pg_error_response("bad Close")), true
		name, name_consumed := pg_read_cstring(body[1:])
		if name_consumed == 0 do return pg_out_fail(&out, pg_error_response("bad Close")), true
		if body[0] == 'S' {
			if existing, found := session.statements[name]; found {
				delete(existing.sql)
				delete(existing.param_types)
				stored_key, _ := delete_key(&session.statements, name)
				delete(stored_key)
			}
		} else if body[0] == 'P' {
			if portal, found := session.portals[name]; found {
				for value in portal.params do value_deep_free(value, context.allocator)
				delete(portal.params)
				delete(portal.formats)
				delete(portal.answer)
				delete(portal.sql)
				stored_key, _ := delete_key(&session.portals, name)
				delete(stored_key)
			}
		}
		pg_append(&out, pg_close_complete())
	}
	return out[:], false
}

// pg_portal_run runs one bound portal and returns its two halves: the
// description (RowDescription, or NoData) and the answer Execute sends (the
// DataRows and CommandComplete, or an ErrorResponse). Both are built from the
// same result, so the type a column is announced with is the type its values are
// encoded in.
pg_portal_run :: proc(host: ^Host, session: ^Pg_Session, portal: Pg_Portal) -> (description: []u8, answer: []u8) {
	describe := make([dynamic]u8, 0, 64)
	out := make([dynamic]u8, 0, 128)
	if handled := pg_transaction_control(host, session, portal.sql, &out); handled {
		pg_append(&describe, pg_no_data())
		return describe[:], out[:]
	}
	if session != nil && session.failed {
		pg_append(&describe, pg_no_data())
		pg_append(&out, pg_error_response(PG_ABORTED, "25P02"))
		return describe[:], out[:]
	}
	result, exec_err := pg_run(host, session, portal.sql, portal.params)
	if exec_err.kind != .None {
		if session != nil && session.tx != nil do session.failed = true
		pg_append(&describe, pg_no_data())
		pg_append(&out, pg_error_from(exec_err))
		error_free(&exec_err)
		return describe[:], out[:]
	}
	defer sql_result_destroy(&result)
	if len(result.columns) > 0 {
		oids := pg_column_oids(result.columns, result.rows)
		defer delete(oids)
		pg_result_declared_oids(host, session, portal.sql, result.columns, oids)
		pg_rows_vectorize(result.rows, oids)
		pg_append(&describe, pg_row_description_formats(result.columns, oids, portal.formats))
		for row in result.rows {
			pg_append(&out, pg_data_row_binary(row, oids, portal.formats))
		}
	} else {
		pg_append(&describe, pg_no_data())
	}
	pg_append(&out, pg_command_complete(pg_command_tag(portal.sql, &result)))
	return describe[:], out[:]
}

// pg_has_error reports whether a response holds an ErrorResponse message.
@(private)
pg_has_error :: proc(bytes: []u8) -> bool {
	i := 0
	for i + 5 <= len(bytes) {
		if bytes[i] == 'E' do return true
		length := int(u32(bytes[i + 1]) << 24 | u32(bytes[i + 2]) << 16 | u32(bytes[i + 3]) << 8 | u32(bytes[i + 4]))
		if length < 4 do return false
		i += 1 + length
	}
	return false
}

// pg_statement_param_types is the ParameterDescription of a statement: the types
// the client declared, and text for every parameter it left unspecified or did
// not declare at all, so a driver learns how many values to bind.
@(private)
pg_statement_param_types :: proc(statement: Pg_Statement) -> []u32 {
	count := len(statement.param_types)
	if query, parse_err := sql_parse(statement.sql); parse_err.kind == .None {
		count = max(count, query.param_count)
		query_destroy(&query)
	} else {
		error_free(&parse_err)
	}
	types := make([]u32, count, context.temp_allocator)
	for i in 0 ..< count {
		types[i] = 25
		if i < len(statement.param_types) && statement.param_types[i] != 0 do types[i] = statement.param_types[i]
	}
	return types
}

// pg_row_description_formats is a typed RowDescription that also states the
// format each column will arrive in, which a binary-reading driver checks.
@(private)
pg_row_description_formats :: proc(columns: []string, oids: []u32, formats: []i16) -> []u8 {
	body: [dynamic]u8
	defer delete(body)
	pg_put_i16(&body, i16(len(columns)))
	for column, i in columns {
		oid := i < len(oids) ? oids[i] : u32(25)
		binary := len(formats) == 1 ? formats[0] == 1 : i < len(formats) && formats[i] == 1
		// A column whose type has no binary encoder is sent as text; say so.
		if binary && !pg_binary_supported(oid) do binary = false
		pg_put_cstring(&body, column)
		pg_put_i32(&body, 0)
		pg_put_i16(&body, 0)
		pg_put_i32(&body, i32(oid))
		pg_put_i16(&body, i16(pg_oid_width(oid)))
		pg_put_i32(&body, -1)
		pg_put_i16(&body, binary ? 1 : 0)
	}
	return pg_message('T', body[:])
}

// pg_binary_supported names the types pg_data_row_binary can encode.
@(private)
pg_binary_supported :: proc(oid: u32) -> bool {
	switch oid {
	case 20, 701, 16, 2950, 17, 1114:
		return true
	}
	return false
}

PG_ABORTED :: "current transaction is aborted, commands ignored until end of transaction block"

// pg_run executes one statement in the session's open transaction, or in one of
// its own when there is none.
@(private)
pg_run :: proc(host: ^Host, session: ^Pg_Session, sql: string, params: []Value) -> (Sql_Result, Error) {
	if session != nil && session.tx != nil do return sql_execute_in_tx_params(session.tx, sql, params)
	return sql_execute_params_in(host_session(host), sql, params)
}

// pg_session_simple_query runs a Query message: one or more statements separated
// by `;`, each answered in turn, then one ReadyForQuery. As in PostgreSQL, the
// first error ends the message and the statements after it are not run.
pg_session_simple_query :: proc(host: ^Host, session: ^Pg_Session, sql: string) -> []u8 {
	out := make([dynamic]u8, 0, 256)
	statements := sql_split_statements(sql, context.temp_allocator)
	defer delete(statements)
	if len(statements) == 0 {
		// An empty query has its own answer.
		pg_append(&out, pg_message('I', nil))
	}
	for statement in statements {
		if handled := pg_transaction_control(host, session, statement, &out); handled {
			continue
		}
		if session.failed {
			pg_append(&out, pg_error_response(PG_ABORTED, "25P02"))
			break
		}
		if pg_copy_start(host, session, &out, statement) {
			// A COPY FROM STDIN leaves the exchange open: the client sends the
			// rows next and gets its ReadyForQuery with the CopyDone.
			if session.copy != nil do return out[:]
			continue
		}
		result, exec_err := pg_run(host, session, statement, nil)
		if exec_err.kind != .None {
			if session.tx != nil do session.failed = true
			pg_append(&out, pg_error_from(exec_err))
			error_free(&exec_err)
			break
		}
		if len(result.columns) > 0 {
			// Text values, typed columns: a driver parses `3` as an integer only
			// when the description says int8.
			oids := pg_column_oids(result.columns, result.rows)
			pg_result_declared_oids(host, session, statement, result.columns, oids)
			pg_rows_vectorize(result.rows, oids)
			pg_append(&out, pg_row_description_typed(result.columns, oids))
			delete(oids)
			for row in result.rows {
				pg_append(&out, pg_data_row(row, context.temp_allocator))
			}
		}
		pg_append(&out, pg_command_complete(pg_command_tag(statement, &result)))
		sql_result_destroy(&result)
	}
	if session.copy == nil do pg_append(&out, pg_ready_for_query(pg_session_status(session)))
	return out[:]
}

// pg_transaction_control answers BEGIN, COMMIT and ROLLBACK against the session.
// It returns false for any other statement, including `ROLLBACK TO <savepoint>`,
// which runs inside the open transaction like any statement.
@(private)
pg_transaction_control :: proc(host: ^Host, session: ^Pg_Session, sql: string, out: ^[dynamic]u8) -> bool {
	if session == nil do return false
	words := strings.fields(sql, context.temp_allocator)
	if len(words) == 0 do return false
	first := strings.to_upper(strings.trim_right(words[0], ";"), context.temp_allocator)
	second := ""
	if len(words) > 1 do second = strings.to_upper(strings.trim_right(words[1], ";"), context.temp_allocator)
	switch first {
	case "BEGIN", "START":
		if first == "START" && second != "TRANSACTION" do return false
		if session.tx == nil {
			tx, locked := tx_begin_write_checked(host_session(host))
			if locked.kind != .None {
				pg_append(out, pg_error_from(locked))
				error_free(&locked)
				return true
			}
			session.tx = tx
			session.failed = false
		}
		// PostgreSQL warns about a nested BEGIN and keeps the open transaction.
		pg_append(out, pg_command_complete("BEGIN"))
		return true
	case "COMMIT", "END":
		if session.tx == nil {
			pg_append(out, pg_command_complete("COMMIT"))
			return true
		}
		tx := session.tx
		session.tx = nil
		if session.failed {
			// COMMIT of an aborted transaction rolls it back and says so.
			session.failed = false
			tx_rollback(tx)
			pg_append(out, pg_command_complete("ROLLBACK"))
			return true
		}
		if err := tx_commit(tx); err.kind != .None {
			pg_append(out, pg_error_from(err))
			error_free(&err)
			return true
		}
		pg_append(out, pg_command_complete("COMMIT"))
		return true
	case "DEALLOCATE", "DISCARD":
		// Prepared statements are session state, so these never reach the
		// engine: the protocol's (Parse) and the ones SQL's PREPARE kept in
		// the engine session alike. psycopg sends `DEALLOCATE ALL` after a
		// rollback.
		target := second
		if target == "PREPARE" && len(words) > 2 {
			target = strings.to_upper(strings.trim_right(words[2], ";"), context.temp_allocator)
		}
		if first == "DISCARD" || target == "ALL" {
			for key, statement in session.statements {
				delete(statement.sql)
				delete(statement.param_types)
				delete(key)
			}
			clear(&session.statements)
			pg_prepared_forget(&session.connection, "")
			pg_append(out, pg_command_complete(first == "DISCARD" ? "DISCARD ALL" : "DEALLOCATE ALL"))
			return true
		}
		name := strings.trim_right(words[len(words) - 1], ";")
		found_protocol := false
		if existing, found := session.statements[name]; found {
			delete(existing.sql)
			delete(existing.param_types)
			stored_key, _ := delete_key(&session.statements, name)
			delete(stored_key)
			found_protocol = true
		}
		// A name neither kept is PostgreSQL's error.
		if !pg_prepared_forget(&session.connection, name) && !found_protocol {
			pg_append(out, pg_error_response(fmt.tprintf("prepared statement \"%s\" does not exist", name), "26000"))
			return true
		}
		pg_append(out, pg_command_complete("DEALLOCATE"))
		return true
	case "SAVEPOINT", "RELEASE":
		// A savepoint lives in the session's open transaction. A ROLLBACK TO
		// it also lifts the abort a failed statement left, as PostgreSQL does.
		name := strings.trim_right(words[len(words) - 1], ";")
		if len(words) < 2 || (first == "RELEASE" && second == "SAVEPOINT" && len(words) < 3) do return false
		if session.tx == nil {
			pg_append(out, pg_error_response(strings.concatenate({first, " can only be used in transaction blocks"}, context.temp_allocator), "25P01"))
			return true
		}
		if session.failed {
			pg_append(out, pg_error_response("current transaction is aborted, commands ignored until end of transaction block", "25P02"))
			return true
		}
		err := first == "SAVEPOINT" ? tx_savepoint(session.tx, name) : tx_release_savepoint(session.tx, name)
		if err.kind != .None {
			pg_append(out, pg_error_from(err))
			error_free(&err)
			return true
		}
		pg_append(out, pg_command_complete(first))
		return true
	case "ROLLBACK", "ABORT":
		if second == "TO" {
			name := strings.trim_right(words[len(words) - 1], ";")
			if session.tx == nil {
				pg_append(out, pg_error_response("ROLLBACK TO SAVEPOINT can only be used in transaction blocks", "25P01"))
				return true
			}
			if err := tx_rollback_to_savepoint(session.tx, name); err.kind != .None {
				pg_append(out, pg_error_from(err))
				error_free(&err)
				return true
			}
			session.failed = false
			pg_append(out, pg_command_complete("ROLLBACK"))
			return true
		}
		if session.tx != nil {
			tx_rollback(session.tx)
			session.tx = nil
		}
		session.failed = false
		pg_append(out, pg_command_complete("ROLLBACK"))
		return true
	}
	return false
}

// pg_command_tag is the CommandComplete text PostgreSQL sends for a statement:
// `SELECT 3`, `INSERT 0 2`, `UPDATE 1`, `CREATE TABLE`. Drivers read the count
// from it (psycopg's `rowcount`, JDBC's update count), so it has to be exact.
pg_command_tag :: proc(sql: string, result: ^Sql_Result) -> string {
	words := strings.fields(sql, context.temp_allocator)
	if len(words) == 0 do return "EMPTY"
	verb := strings.to_upper(strings.trim_right(words[0], ";("), context.temp_allocator)
	count := result.affected
	if len(result.columns) > 0 && (verb == "INSERT" || verb == "UPDATE" || verb == "DELETE") {
		count = max(count, len(result.rows))
	}
	switch verb {
	case "SELECT", "WITH", "VALUES", "TABLE", "SHOW", "EXPLAIN", "DESCRIBE", "PRAGMA":
		return fmt.tprintf("SELECT %d", len(result.rows))
	case "INSERT", "REPLACE":
		return fmt.tprintf("INSERT 0 %d", count)
	case "UPDATE", "DELETE":
		return fmt.tprintf("%s %d", verb, count)
	case "CREATE", "DROP", "ALTER":
		// The object is the first word that is not a modifier.
		for word in words[1:] {
			object := strings.to_upper(strings.trim_right(word, ";("), context.temp_allocator)
			switch object {
			case "OR", "REPLACE", "UNIQUE", "TEMP", "TEMPORARY", "VIRTUAL", "IF", "NOT", "EXISTS":
				continue
			}
			return fmt.tprintf("%s %s", verb, object)
		}
		return verb
	case "TRUNCATE":
		return "TRUNCATE TABLE"
	case "COPY":
		return fmt.tprintf("COPY %d", count)
	}
	return verb
}

// sql_split_statements cuts a script into statements at the `;` that end them
// (sql_statement_end). Empty statements are dropped; the slices point into
// `sql`.
sql_split_statements :: proc(sql: string, alloc := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, 2, alloc)
	rest := sql
	for len(rest) > 0 {
		end := sql_statement_end(rest)
		piece := rest[:end]
		if end > 0 && rest[end - 1] == ';' do piece = rest[:end - 1]
		piece = strings.trim_space(piece)
		if len(piece) > 0 do append(&out, piece)
		rest = rest[end:]
	}
	return out
}

// sql_statement_end returns the index just past the first statement of `sql`:
// past the `;` that ends it, or the end of the text. A `;` inside a quoted
// string, a quoted name (`"…"`, `` `…` ``, `[…]`), a comment or a trigger body
// (`CREATE TRIGGER … BEGIN …; …; END`) does not end anything. SQLite reports
// the same boundary through pzTail.
sql_statement_end :: proc(sql: string) -> int {
	text := transmute([]u8)sql
	depth := 0 // BEGIN/CASE … END nesting inside a trigger body
	trigger := false
	word_start := -1
	i := 0
	flush_word :: proc(sql: string, word_start: int, end: int, trigger: ^bool, depth: ^int) {
		if word_start < 0 do return
		word := sql[word_start:end]
		if !trigger^ && strings.equal_fold(word, "trigger") {
			// Only a trigger that this statement creates has a body.
			head := strings.to_upper(strings.trim_space(sql[:word_start]), context.temp_allocator)
			if strings.has_prefix(head, "CREATE") do trigger^ = true
			return
		}
		if !trigger^ do return
		if strings.equal_fold(word, "begin") || strings.equal_fold(word, "case") {
			depth^ += 1
		} else if strings.equal_fold(word, "end") && depth^ > 0 {
			depth^ -= 1
		}
	}
	for i < len(text) {
		c := text[i]
		is_word := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
		if is_word {
			if word_start < 0 do word_start = i
			i += 1
			continue
		}
		flush_word(sql, word_start, i, &trigger, &depth)
		word_start = -1
		switch {
		case c == '\'' || c == '"' || c == '`':
			i += 1
			for i < len(text) {
				if text[i] == c {
					// A doubled quote is the quote character itself.
					if i + 1 < len(text) && text[i + 1] == c {
						i += 2
						continue
					}
					break
				}
				i += 1
			}
			i += 1
		case c == '[':
			for i < len(text) && text[i] != ']' do i += 1
			i += 1
		case c == '$':
			// PostgreSQL's dollar quoting, `$$ … $$` or `$tag$ … $tag$`: a
			// function's body, whose `;` end nothing.
			tag_end := i + 1
			for tag_end < len(text) && text[tag_end] != '$' && (text[tag_end] == '_' || (text[tag_end] >= 'a' && text[tag_end] <= 'z') || (text[tag_end] >= 'A' && text[tag_end] <= 'Z') || (tag_end > i + 1 && text[tag_end] >= '0' && text[tag_end] <= '9')) do tag_end += 1
			if tag_end < len(text) && text[tag_end] == '$' {
				tag := sql[i:tag_end + 1]
				if close := strings.index(sql[tag_end + 1:], tag); close >= 0 {
					i = tag_end + 1 + close + len(tag)
					continue
				}
			}
			i += 1
		case c == '-' && i + 1 < len(text) && text[i + 1] == '-':
			for i < len(text) && text[i] != '\n' do i += 1
		case c == '/' && i + 1 < len(text) && text[i + 1] == '*':
			i += 2
			for i + 1 < len(text) && !(text[i] == '*' && text[i + 1] == '/') do i += 1
			i += 2
		case c == ';' && depth == 0:
			return i + 1
		case:
			i += 1
		}
	}
	return len(text)
}

// --- SCRAM-SHA-256 ---------------------------------------------------------
//
// PostgreSQL authenticates a password with SCRAM-SHA-256 (RFC 5802, RFC 7677):
// the client proves it knows the password without sending it, and the server
// proves it knows it too. Three messages carry it:
//
//	server  AuthenticationSASL          the mechanisms it accepts
//	client  SASLInitialResponse         "n,,n=user,r=<client nonce>"
//	server  AuthenticationSASLContinue  "r=<client+server nonce>,s=<salt>,i=4096"
//	client  SASLResponse                "c=biws,r=<nonce>,p=<client proof>"
//	server  AuthenticationSASLFinal     "v=<server signature>", then AuthenticationOk
//
// What travels is HMAC proofs over the transcript, so an observer on a
// connection without TLS learns nothing that lets it authenticate or replay:
// the proof is bound to the server's salt and nonces.

PG_SCRAM_MECHANISM :: "SCRAM-SHA-256"
PG_SCRAM_ITERATIONS :: u32(4096)
PG_SCRAM_NONCE_BYTES :: 18
PG_SCRAM_SALT_BYTES :: 16
PG_SCRAM_KEY_BYTES :: 32

// Pg_Scram is one authentication exchange. It holds the password, the salt it
// issued and the transcript the proof is checked against.
Pg_Scram :: struct {
	password:     string,
	salt:         []u8,
	nonce:        string,
	client_first: string, // client-first-message-bare, owned
	server_first: string, // owned, kept for the transcript
}

// pg_scram_start begins an exchange with a fresh salt and nonce.
pg_scram_start :: proc(password: string) -> Pg_Scram {
	scram := Pg_Scram{password = password}
	scram.salt = make([]u8, PG_SCRAM_SALT_BYTES)
	crypto.rand_bytes(scram.salt)
	raw_nonce := make([]u8, PG_SCRAM_NONCE_BYTES)
	defer delete(raw_nonce)
	crypto.rand_bytes(raw_nonce)
	scram.nonce, _ = base64.encode(raw_nonce, allocator = context.allocator, options = {.No_Padding})
	return scram
}

pg_scram_destroy :: proc(scram: ^Pg_Scram) {
	if scram == nil do return
	delete(scram.salt)
	delete(scram.nonce)
	delete(scram.client_first)
	delete(scram.server_first)
	scram^ = {}
}

// pg_scram_client_first parses "n,,n=user,r=<nonce>" and keeps the bare part,
// which is what both sides sign. A mandatory extension is refused: this server
// implements none, and accepting one silently would weaken the proof.
pg_scram_client_first :: proc(scram: ^Pg_Scram, message: string) -> Error {
	bare_start := -1
	commas := 0
	for i in 0 ..< len(message) {
		if message[i] == ',' {
			commas += 1
			if commas == 2 {
				bare_start = i + 1
				break
			}
		}
	}
	if bare_start < 0 do return errf(.Invalid_Argument, "malformed SCRAM client-first message")
	bare := message[bare_start:]
	client_nonce := ""
	for attribute in strings.split(bare, ",", context.temp_allocator) {
		if strings.has_prefix(attribute, "m=") {
			return errf(.Invalid_Argument, "SCRAM extensions are not supported")
		}
		if strings.has_prefix(attribute, "r=") do client_nonce = attribute[2:]
	}
	if len(client_nonce) == 0 {
		return errf(.Invalid_Argument, "the SCRAM client-first message carries no nonce")
	}
	scram.client_first = strings.clone(bare)
	combined, _ := strings.concatenate({client_nonce, scram.nonce}, context.allocator)
	delete(scram.nonce)
	scram.nonce = combined
	return ERROR_NONE
}

// pg_scram_server_first answers the challenge: the combined nonce, the salt and
// the iteration count. The answer is owned by the caller.
pg_scram_server_first :: proc(scram: ^Pg_Scram) -> string {
	salt, _ := base64.encode(scram.salt)
	defer delete(salt)
	scram.server_first = fmt.aprintf(
		"r=%s,s=%s,i=%d",
		scram.nonce,
		salt,
		PG_SCRAM_ITERATIONS,
	)
	return strings.clone(scram.server_first)
}

@(private)
scram_keys :: proc(scram: ^Pg_Scram, auth_message: string) -> (salted: []u8, err: Error) {
	salted = make([]u8, PG_SCRAM_KEY_BYTES)
	pbkdf2.derive(
		.SHA256,
		transmute([]u8)scram.password,
		scram.salt,
		PG_SCRAM_ITERATIONS,
		salted,
	)
	return salted, ERROR_NONE
}

@(private)
scram_hmac :: proc(key: []u8, message: string) -> []u8 {
	out := make([]u8, PG_SCRAM_KEY_BYTES)
	hmac.sum(.SHA256, out, transmute([]u8)message, key)
	return out
}

@(private)
scram_sha256 :: proc(data: []u8) -> []u8 {
	out := make([]u8, PG_SCRAM_KEY_BYTES)
	hash.hash_bytes_to_buffer(.SHA256, data, out)
	return out
}

// pg_scram_finish checks the client's proof and answers the server signature,
// which the client verifies. The answer is owned by the caller.
pg_scram_finish :: proc(scram: ^Pg_Scram, message: string) -> (server_final: string, err: Error) {
	proof_at := -1
	for i := 0; i + 2 < len(message); i += 1 {
		if message[i] == ',' && message[i + 1] == 'p' && message[i + 2] == '=' {
			proof_at = i + 1
			break
		}
	}
	if proof_at < 0 {
		return "", errf(.Invalid_Argument, "the SCRAM client-final message carries no proof")
	}
	without_proof := message[:proof_at - 1]
	proof_text := message[proof_at + 2:]
	// The channel binding is base64("n,,") because this server offers no TLS: a
	// client that asked for it was answered N, so it must say so there.
	if !strings.contains(without_proof, "c=biws") {
		return "", errf(.Permission_Denied, "SCRAM channel binding is not what this server offered")
	}
	// The nonce must be the one this exchange issued, or the transcript is not
	// the one the server signed.
	client_nonce := ""
	for attribute in strings.split(without_proof, ",", context.temp_allocator) {
		if strings.has_prefix(attribute, "r=") do client_nonce = attribute[2:]
	}
	if client_nonce != scram.nonce {
		return "", errf(.Permission_Denied, "SCRAM nonce does not match the exchange")
	}

	auth_message, _ := strings.concatenate(
		{scram.client_first, ",", scram.server_first, ",", without_proof},
		context.allocator,
	)
	defer delete(auth_message)
	salted, _ := scram_keys(scram, auth_message)
	defer delete(salted)
	client_key := scram_hmac(salted, "Client Key")
	defer delete(client_key)
	stored_key := scram_sha256(client_key)
	defer delete(stored_key)
	client_signature := scram_hmac(stored_key, auth_message)
	defer delete(client_signature)

	// The client sent ClientKey XOR ClientSignature. Undo the signature, hash
	// what comes out, and check that it signs the transcript: only the password
	// produces such a key.
	decoded, decode_err := base64.decode(proof_text)
	if decode_err != base64.Decode_Error.None || len(decoded) != PG_SCRAM_KEY_BYTES {
		delete(decoded)
		return "", errf(.Permission_Denied, "the SCRAM proof is not a base64 SHA-256 value")
	}
	defer delete(decoded)
	recovered := make([]u8, PG_SCRAM_KEY_BYTES)
	defer delete(recovered)
	for i in 0 ..< PG_SCRAM_KEY_BYTES do recovered[i] = decoded[i] ~ client_signature[i]
	recovered_stored := scram_sha256(recovered)
	defer delete(recovered_stored)
	check := scram_hmac(recovered_stored, auth_message)
	defer delete(check)
	difference := u8(0)
	for i in 0 ..< PG_SCRAM_KEY_BYTES do difference |= check[i] ~ client_signature[i]
	if difference != 0 {
		return "", errf(.Permission_Denied, "invalid username or password")
	}

	server_key := scram_hmac(salted, "Server Key")
	defer delete(server_key)
	signature := scram_hmac(server_key, auth_message)
	defer delete(signature)
	encoded, _ := base64.encode(signature)
	defer delete(encoded)
	return fmt.aprintf("v=%s", encoded), ERROR_NONE
}

// --- The wire messages the exchange uses -----------------------------------

// pg_authentication_sasl offers the mechanism list. An AuthenticationSASL body
// is the type (10), the mechanisms as C strings, and an empty one to end.
pg_authentication_sasl :: proc() -> []u8 {
	body := make([dynamic]u8, 0, 32)
	defer delete(body)
	pg_put_i32(&body, 10)
	pg_put_cstring(&body, PG_SCRAM_MECHANISM)
	append(&body, 0)
	return pg_message('R', body[:])
}

pg_authentication_sasl_continue :: proc(challenge: string) -> []u8 {
	body := make([dynamic]u8, 0, len(challenge) + 8)
	defer delete(body)
	pg_put_i32(&body, 11)
	append(&body, ..transmute([]u8)challenge)
	return pg_message('R', body[:])
}

pg_authentication_sasl_final :: proc(answer: string) -> []u8 {
	body := make([dynamic]u8, 0, len(answer) + 8)
	defer delete(body)
	pg_put_i32(&body, 12)
	append(&body, ..transmute([]u8)answer)
	return pg_message('R', body[:])
}

// pg_sasl_initial reads SASLInitialResponse: the mechanism name, then the
// initial client message with its length.
pg_sasl_initial :: proc(data: []u8) -> (mechanism: string, initial: string, ok: bool) {
	if len(data) < 5 || data[0] != 'p' do return "", "", false
	offset := 5
	name, consumed := pg_read_cstring(data[offset:])
	if consumed <= 0 do return "", "", false
	offset += consumed
	if offset + 4 > len(data) do return "", "", false
	size := int(pg_get_i32(data, offset))
	offset += 4
	if size < 0 || offset + size > len(data) do return "", "", false
	return name, string(data[offset:offset + size]), true
}

// pg_sasl_response reads the bare SASLResponse the client sends for the final
// step: the message body is just its text.
pg_sasl_response :: proc(data: []u8) -> (text: string, ok: bool) {
	if len(data) < 5 || data[0] != 'p' do return "", false
	return string(data[5:]), true
}
