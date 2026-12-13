package tests

import "core:testing"

import db "../engine"

// A subscription is ended only by the connection that made it: any client
// ended another's by naming its id (AUDIT-16 NET-7).
@(test)
test_only_its_owner_ends_a_subscription :: proc(t: ^testing.T) {
	store, host := fresh_host(t, "subowner")
	if store == nil do return
	defer destroy_host(store, host, "subowner")
	run_done(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY)")
	testing.expect(t, db.host_client_connect(host, 1))
	testing.expect(t, db.host_client_connect(host, 2))
	defer db.host_client_disconnect(host, 1)
	defer db.host_client_disconnect(host, 2)

	subscribe := db.wire_encode_subscribe([]string{"SELECT id FROM t"})
	defer delete(subscribe)
	snapshot := db.wire_request_owned(host, subscribe, 1)
	defer delete(snapshot)
	id, _, rows, err := db.wire_decode_snapshot(snapshot, context.temp_allocator)
	testing.expect(t, db.error_ok(err))
	_ = rows
	testing.expect_value(t, db.host_subscription_owner(host, id), u64(1))

	ends :: proc(host: ^db.Host, id: u64, owner: u64) -> i64 {
		message := db.wire_encode_unsubscribe(id)
		defer delete(message)
		answer := db.wire_request_owned(host, message, owner)
		defer delete(answer)
		result, err := db.wire_decode_result(answer, context.allocator)
		defer db.sql_result_destroy(&result)
		if !db.error_ok(err) do return -1
		return i64(result.affected)
	}
	testing.expect_value(t, ends(host, id, 2), i64(0))
	testing.expect_value(t, ends(host, id, 0), i64(0))
	testing.expect_value(t, db.host_subscription_owner(host, id), u64(1))
	testing.expect_value(t, ends(host, id, 1), i64(1))
	testing.expect_value(t, db.host_subscription_owner(host, id), u64(0))
}
