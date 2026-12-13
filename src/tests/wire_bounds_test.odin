package tests

import "core:testing"

import db "../engine"

// A wire message's counts are the sender's: a SUBSCRIBE that claims more SQL
// texts than its bytes can hold is refused. The count was read raw, so eight
// bytes asked for 64 GiB, and the allocation that failed was indexed anyway:
// one POST to /subscribe ended the server (AUDIT-16 NET-1). A snapshot the
// client decodes is bounded the same way.

@(test)
test_wire_counts_are_bounded_by_the_message :: proc(t: ^testing.T) {
	store, open_err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.store_close(store)
	host := db.host_init(store)
	defer db.host_destroy(host)

	for count in ([]u32{0xFFFF_FFFF, 50_000_000, 2}) {
		request := [8]u8{}
		db.put_u32_le(request[0:4], db.WIRE_SUBSCRIBE)
		db.put_u32_le(request[4:8], count)
		response := db.wire_request_owned(host, request[:], 1)
		testing.expectf(t, wire_kind(response) == db.WIRE_ERROR, "count %d: kind %d", count, wire_kind(response))
		delete(response)
	}

	snapshot := [24]u8{}
	db.put_u32_le(snapshot[0:4], 7)
	db.put_u32_le(snapshot[20:24], 0xFFFF_FFFF)
	_, _, _, decode_err := db.wire_decode_snapshot(snapshot[:], context.temp_allocator)
	testing.expect(t, decode_err.kind != .None, "a snapshot that claims more rows than it holds is refused")
	db.error_free(&decode_err)
}
