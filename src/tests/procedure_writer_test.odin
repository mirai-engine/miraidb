package tests

import "core:testing"
import "core:time"

import db "../engine"

// A procedure called while another connection's transaction holds the writer
// waits as the calling connection's session says and gives up with "database
// is locked". It used to wait without a limit, and a server waiting so held
// its statement lock, which the open transaction's COMMIT needed. The calling
// session comes from host_session_init, which an HTTP request's session uses
// too: without the host's wait there, the call never returns.

@(test)
test_procedure_gives_up_on_a_held_writer :: proc(t: ^testing.T) {
	store := fresh_db(t, "procedure_writer")
	if store == nil do return
	host := db.host_init(store)
	defer db.host_destroy(host)
	defer cleanup_db(store, "procedure_writer")
	host.writer_wait = proc(ctx: rawptr, count: int, started: time.Tick) -> bool {return false}
	caller: db.Session
	db.host_session_init(host, &caller)
	defer db.session_destroy(&caller)
	host.session = &caller
	defer host.session = nil
	noop :: proc(ctx: ^db.Procedure_Ctx, args: []db.Value) -> db.Error {return db.ERROR_NONE}
	testing.expect(t, db.error_ok(db.host_register_procedure(host, "noop", nil, noop)))

	holder := db.tx_begin_write(store)
	refused := db.host_call_procedure(host, "noop", nil)
	testing.expect_value(t, refused.kind, db.Error_Kind.Locked)
	db.error_free(&refused)
	db.tx_rollback(holder)

	called := db.host_call_procedure(host, "noop", nil)
	testing.expect(t, db.error_ok(called), called.message)
	db.error_free(&called)
}
