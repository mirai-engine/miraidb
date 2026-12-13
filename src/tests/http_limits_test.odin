package tests

import "core:fmt"
import "core:strings"
import "core:testing"

import db "../engine"

// A compressed request body inflates within the cap a plain body has: 2 MiB of
// zeros compress to a few KB and used to inflate whole, inside the statement
// lock (AUDIT-16 NET-12).
@(test)
test_a_zlib_body_inflates_within_the_request_limit :: proc(t: ^testing.T) {
	zeros := make([]u8, 2 << 20)
	defer delete(zeros)
	bomb := db.zlib_compress(zeros, context.allocator)
	defer delete(bomb)
	testing.expect(t, len(bomb) < 64 * 1024)

	_, small_ok := db.zlib_decompress_within(bomb, context.allocator, 1 << 20)
	testing.expect(t, !small_ok)
	inflated, large_ok := db.zlib_decompress_within(bomb, context.allocator, 4 << 20)
	defer delete(inflated)
	testing.expect(t, large_ok)
	testing.expect_value(t, len(inflated), len(zeros))

	store, host := fresh_host(t, "zliblimit")
	if store == nil do return
	defer destroy_host(store, host, "zliblimit")
	head := fmt.aprintf("POST /wire HTTP/1.1\r\nContent-Encoding: zlib\r\nContent-Length: %d\r\n\r\n", len(bomb))
	defer delete(head)
	raw := strings.concatenate({head, transmute(string)bomb})
	defer delete(raw)
	request, _, parse_err := db.http_parse_request(transmute([]u8)raw)
	defer db.http_request_destroy(&request)
	defer db.error_free(&parse_err)
	testing.expect(t, db.error_ok(parse_err))
	response := db.http_handle(host, request)
	defer delete(response)
	testing.expectf(t, strings.has_prefix(string(response), "HTTP/1.1 413"), "response: %s", string(response[:min(len(response), 60)]))
}

// The parser refuses what it cannot frame: two Content-Length headers were
// added into one (AUDIT-16 NET-18), a chunked body was read as no body, and a
// header with no end was waited for without bound.
@(test)
test_http_requests_the_parser_cannot_frame_are_refused :: proc(t: ^testing.T) {
	refused :: proc(t: ^testing.T, text: string, kind: db.Error_Kind, location := #caller_location) {
		request, _, err := db.http_parse_request_within(transmute([]u8)text, 16 * 1024, 1 << 20)
		defer db.http_request_destroy(&request)
		defer db.error_free(&err)
		testing.expectf(t, err.kind == kind, "%q: got %v", text[:min(len(text), 50)], err.kind, loc = location)
	}
	refused(t, "POST /query HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nabc", .Invalid_Argument)
	refused(t, "POST /query HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n", .Invalid_Argument)
	endless := strings.concatenate({"GET /health HTTP/1.1\r\nX: ", strings.repeat("a", 20_000, context.temp_allocator)})
	defer delete(endless)
	refused(t, endless, .Quota_Exceeded)
	refused(t, "GET /health HTTP/1.1\r\nX: aaaa", .Incomplete)
	refused(t, "POST /query HTTP/1.1\r\nContent-Length: 3\r\n\r\nabc", .None)
}

// Who a request is and whether it asks for a WebSocket come from its header
// lines only: a body that carried "Upgrade: websocket" got a 101, and one that
// carried an Authorization line was taken for a token (AUDIT-16 NET-20).
@(test)
test_upgrade_and_bearer_come_from_the_header_lines :: proc(t: ^testing.T) {
	in_body := transmute([]u8)string("POST /query HTTP/1.1\r\nContent-Length: 60\r\n\r\nUpgrade: websocket\r\nAuthorization: Bearer stolen\r\nx")
	testing.expect(t, !db.ws_is_upgrade(in_body))
	_, has_token := db.http_bearer_token(in_body)
	testing.expect(t, !has_token)
	lookalike := transmute([]u8)string("GET / HTTP/1.1\r\nX-Authorization: Bearer nope\r\nX-Upgrade: websocket\r\n\r\n")
	testing.expect(t, !db.ws_is_upgrade(lookalike))
	_, has_lookalike := db.http_bearer_token(lookalike)
	testing.expect(t, !has_lookalike)
	real := transmute([]u8)string("GET /wire HTTP/1.1\r\nupgrade: WebSocket\r\nAUTHORIZATION: bearer tok\r\n\r\n")
	testing.expect(t, db.ws_is_upgrade(real))
	token, has_real := db.http_bearer_token(real)
	testing.expect(t, has_real)
	testing.expect_value(t, token, "tok")
}

// A server applies RFC 6455's rules to a client's frames: masked, no reserved
// bit or opcode, control frames whole and short (AUDIT-16 NET-19).
@(test)
test_client_websocket_frames_follow_the_rfc :: proc(t: ^testing.T) {
	build :: proc(first: u8, masked: bool, payload: []u8) -> []u8 {
		out := make([dynamic]u8, context.temp_allocator)
		append(&out, first, (masked ? 0x80 : 0) | u8(len(payload)))
		if masked do append(&out, 0, 0, 0, 0)
		append(&out, ..payload)
		return out[:]
	}
	verdict :: proc(t: ^testing.T, data: []u8, kind: db.Error_Kind, location := #caller_location) -> db.Ws_Frame {
		frame, err := db.ws_read_client_frame(data, 1 << 20)
		defer db.error_free(&err)
		testing.expectf(t, err.kind == kind, "first byte %x: got %v", data[0], err.kind, loc = location)
		return frame
	}
	short := []u8{'h', 'i'}
	good := verdict(t, build(0x82, true, short), .None)
	testing.expect(t, good.fin && good.opcode == 2 && string(good.payload) == "hi")
	delete(good.payload)
	part := verdict(t, build(0x02, true, short), .None)
	testing.expect(t, !part.fin)
	delete(part.payload)
	verdict(t, build(0x82, false, short), .Invalid_Argument)
	verdict(t, build(0xc2, true, short), .Invalid_Argument)
	verdict(t, build(0x83, true, short), .Invalid_Argument)
	verdict(t, build(0x09, true, short), .Invalid_Argument)
	verdict(t, []u8{0x89, 0x80 | 126, 0, 126}, .Invalid_Argument)
}
