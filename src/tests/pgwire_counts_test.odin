package tests

import "core:fmt"
import "core:testing"

import db "../engine"

// A Parse or Bind whose counts do not fit the message is answered with an
// error, as PostgreSQL answers it, and the server goes on (AUDIT-14 R-7).
// Each body below stopped the server before.

@(private = "file")
be16 :: proc(out: ^[dynamic]u8, value: i16) {
	append(out, u8(u16(value) >> 8), u8(u16(value)))
}

@(private = "file")
cstring_append :: proc(out: ^[dynamic]u8, text: string) {
	append(out, ..transmute([]u8)text)
	append(out, 0)
}

@(test)
test_pg_messages_with_bad_counts_are_refused :: proc(t: ^testing.T) {
	store, host := fresh_host(t, "pgcounts")
	if store == nil do return
	defer destroy_host(store, host, "pgcounts")
	session := db.pg_session_init()
	defer db.pg_session_destroy(session)

	// send returns the first byte of the answer, then sends a Sync: after an
	// error the session skips every message until one, as PostgreSQL does.
	send :: proc(t: ^testing.T, host: ^db.Host, session: ^db.Pg_Session, kind: u8, body: []u8) -> u8 {
		message := pg_build_frontend(kind, body)
		defer delete(message)
		response, _ := db.pg_handle_session_message(host, session, message)
		defer delete(response)
		sync := pg_build_frontend('S', nil)
		defer delete(sync)
		ready, _ := db.pg_handle_session_message(host, session, sync)
		delete(ready)
		if len(response) == 0 do return 0
		return response[0]
	}
	// A statement to bind to.
	valid := make([dynamic]u8)
	defer delete(valid)
	cstring_append(&valid, "s")
	cstring_append(&valid, "SELECT 1")
	be16(&valid, 0)
	testing.expect_value(t, send(t, host, session, 'P', valid[:]), u8('1'))

	bodies := make([dynamic][dynamic]u8)
	defer {
		for body in bodies do delete(body)
		delete(bodies)
	}
	add :: proc(bodies: ^[dynamic][dynamic]u8) -> ^[dynamic]u8 {
		append(bodies, make([dynamic]u8))
		return &bodies[len(bodies) - 1]
	}
	// Parse with a negative parameter-type count.
	parse_negative := add(&bodies)
	cstring_append(parse_negative, "n")
	cstring_append(parse_negative, "SELECT 1")
	be16(parse_negative, -1)
	testing.expect_value(t, send(t, host, session, 'P', parse_negative[:]), u8('E'))
	// Parse with more parameter types than the message holds.
	parse_long := add(&bodies)
	cstring_append(parse_long, "n")
	cstring_append(parse_long, "SELECT 1")
	be16(parse_long, 9)
	testing.expect_value(t, send(t, host, session, 'P', parse_long[:]), u8('E'))
	// Binds: negative format count; format count past the end; more
	// parameters than bytes; no result-format count; a negative one.
	cases := [][]i16{{-1}, {100}, {0, 5}, {0, 0}, {0, 0, -1}, {1, 0, 1}}
	for counts in cases {
		body := add(&bodies)
		cstring_append(body, "")
		cstring_append(body, "s")
		for count in counts do be16(body, count)
		testing.expectf(t, send(t, host, session, 'B', body[:]) == 'E', "Bind with counts %v", counts)
	}
	// A valid Bind still binds after them, cut at every byte before.
	whole := add(&bodies)
	cstring_append(whole, "")
	cstring_append(whole, "s")
	be16(whole, 0)
	be16(whole, 0)
	be16(whole, 0)
	for end in 0 ..< len(whole) do _ = send(t, host, session, 'B', whole[:end])
	testing.expect_value(t, send(t, host, session, 'B', whole[:]), u8('2'))
}

// A connection keeps at most PG_MAX_PREPARED named statements: the next Parse
// is refused and the connection goes on. A portal ends with the Sync of its
// implicit transaction, as in PostgreSQL, instead of being kept for good
// (AUDIT-16 NET-11).
@(test)
test_pg_prepared_statements_and_portals_are_capped :: proc(t: ^testing.T) {
	store, host := fresh_host(t, "pgcaps")
	if store == nil do return
	defer destroy_host(store, host, "pgcaps")
	session := db.pg_session_init()
	defer db.pg_session_destroy(session)
	answer :: proc(host: ^db.Host, session: ^db.Pg_Session, kind: u8, body: []u8) -> u8 {
		message := pg_build_frontend(kind, body)
		defer delete(message)
		response, _ := db.pg_handle_session_message(host, session, message)
		defer delete(response)
		if len(response) == 0 do return 0
		return response[0]
	}
	parse :: proc(host: ^db.Host, session: ^db.Pg_Session, name: string) -> u8 {
		body := make([dynamic]u8)
		defer delete(body)
		cstring_append(&body, name)
		cstring_append(&body, "SELECT 1")
		be16(&body, 0)
		return answer(host, session, 'P', body[:])
	}
	for i in 0 ..< db.PG_MAX_PREPARED {
		name := fmt.tprintf("s%d", i)
		if parse(host, session, name) != '1' {
			testing.expectf(t, false, "Parse %d was refused", i)
			return
		}
	}
	testing.expect_value(t, parse(host, session, "one_too_many"), u8('E'))
	testing.expect_value(t, answer(host, session, 'S', nil), u8('Z'))
	// Replacing one that exists is not a new one.
	testing.expect_value(t, parse(host, session, "s0"), u8('1'))

	bind := make([dynamic]u8)
	defer delete(bind)
	cstring_append(&bind, "p")
	cstring_append(&bind, "s0")
	be16(&bind, 0)
	be16(&bind, 0)
	be16(&bind, 0)
	testing.expect_value(t, answer(host, session, 'B', bind[:]), u8('2'))
	testing.expect_value(t, answer(host, session, 'S', nil), u8('Z'))
	execute := make([dynamic]u8)
	defer delete(execute)
	cstring_append(&execute, "p")
	append(&execute, 0, 0, 0, 0)
	testing.expect_value(t, answer(host, session, 'E', execute[:]), u8('E'))
}
