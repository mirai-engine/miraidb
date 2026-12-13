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
