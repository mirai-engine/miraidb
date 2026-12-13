package tests

import "core:fmt"
import "core:strings"
import "core:testing"

import db "../engine"

// Grants, row policies and table owners as two clients see them, Ana and
// Luis, each with a note of their own and a policy that shows a client only
// its notes (AUDIT-14 Z-1 to Z-5).

@(private = "file")
ANA :: "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"
@(private = "file")
LUIS :: "0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f"

@(private = "file")
identity_of :: proc(seed: u8) -> db.Identity {
	id: db.Identity
	for i in 0 ..< len(id) do id[i] = seed
	return id
}

@(private = "file")
run_in :: proc(t: ^testing.T, session: ^db.Session, sql: string, loc := #caller_location) {
	result, err := db.sql_execute_in(session, sql)
	testing.expectf(t, err.kind == .None, "%s: %v %s", sql, err.kind, err.message, loc = loc)
	db.error_free(&err)
	db.sql_result_destroy(&result)
}

// refused runs a statement that must fail as Permission_Denied.
@(private = "file")
refused :: proc(t: ^testing.T, session: ^db.Session, sql: string, loc := #caller_location) {
	result, err := db.sql_execute_in(session, sql)
	testing.expectf(t, err.kind == .Permission_Denied, "%s: expected a refusal, got %v %s", sql, err.kind, err.message, loc = loc)
	db.error_free(&err)
	db.sql_result_destroy(&result)
}

@(private = "file")
count_in :: proc(t: ^testing.T, session: ^db.Session, sql: string, loc := #caller_location) -> i64 {
	result, err := db.sql_execute_in(session, sql)
	defer db.sql_result_destroy(&result)
	if !testing.expectf(t, err.kind == .None, "%s: %v %s", sql, err.kind, err.message, loc = loc) {
		db.error_free(&err)
		return -1
	}
	return result.rows[0][0].i
}

// Two_Clients is a store served to Ana and Luis, with the notes.
@(private = "file")
Two_Clients :: struct {
	store: ^db.Store,
	host:  ^db.Host,
	ana:   ^db.Session,
	luis:  ^db.Session,
}

@(private = "file")
two_clients :: proc(t: ^testing.T) -> (c: Two_Clients, ok: bool) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, err.kind == .None, "open: %s", err.message) do return
	c.store = store
	c.host = db.host_init(store)
	host := &store.default_session
	run_in(t, host, "CREATE TABLE note (id INTEGER PRIMARY KEY AUTOINCREMENT, owner IDENTITY NOT NULL, body TEXT NOT NULL)")
	run_in(t, host, fmt.tprintf("INSERT INTO note (owner, body) VALUES ('%s', 'a1'), ('%s', 'a2'), ('%s', 'l1')", ANA, ANA, LUIS))
	run_in(t, host, "CREATE POLICY note_owner ON note USING (owner = current_identity())")
	testing.expect(t, db.host_client_connect(c.host, 1))
	testing.expect(t, db.host_client_connect(c.host, 2))
	c.ana = db.host_client_session(c.host, 1)
	c.luis = db.host_client_session(c.host, 2)
	db.session_set_identity(c.ana, identity_of(0xa1))
	db.session_set_identity(c.luis, identity_of(0x0f))
	// The clients are untrusted from here on: what the server does.
	store.host_access = false
	return c, true
}

@(private = "file")
two_clients_close :: proc(c: ^Two_Clients) {
	db.host_destroy(c.host)
	db.store_close(c.store)
}

@(private = "file")
Captured :: struct {
	bodies: [dynamic]string,
}

@(private = "file")
capture :: proc(ctx: rawptr, update: ^db.Subscription_Update) {
	captured := (^Captured)(ctx)
	for row in update.inserts {
		for v in row do if v.kind == .String do append(&captured.bodies, strings.clone(v.s))
	}
}

// Z-1: a subscription's delta is read as its subscriber, not as whoever
// committed: Luis's note reached Ana's subscription.
@(test)
test_a_subscription_reads_as_its_subscriber :: proc(t: ^testing.T) {
	c, ok := two_clients(t)
	if !ok do return
	defer two_clients_close(&c)
	captured: Captured
	defer {
		for body in captured.bodies do delete(body)
		delete(captured.bodies)
	}
	c.host.on_update = capture
	c.host.on_update_ctx = &captured

	c.host.session = c.ana
	_, snapshot, err := db.host_subscribe_many_owned(c.host, []string{"SELECT body FROM note"}, 1)
	defer db.host_snapshot_destroy(snapshot)
	c.host.session = nil
	if !testing.expectf(t, err.kind == .None, "subscribe: %s", err.message) do return
	testing.expect_value(t, len(snapshot[0]), 2)

	c.host.session = c.luis
	run_in(t, c.luis, fmt.tprintf("INSERT INTO note (owner, body) VALUES ('%s', 'luis-secret')", LUIS))
	c.host.session = c.ana
	run_in(t, c.ana, fmt.tprintf("INSERT INTO note (owner, body) VALUES ('%s', 'ana-new')", ANA))
	c.host.session = nil

	for body in captured.bodies {
		testing.expectf(t, body != "luis-secret" && body != "l1", "Ana's subscription received %q", body)
	}
	saw_own := false
	for body in captured.bodies do if body == "ana-new" do saw_own = true
	testing.expect(t, saw_own, "Ana's subscription sees her own new note")
}

// Z-2: a policy goes with its table when the table is renamed, and a table
// made later under the old name does not inherit it. A column a policy reads
// cannot be dropped or renamed from under it. (Run by the host: who may
// rename is Z-3's.)
@(test)
test_a_policy_follows_its_table :: proc(t: ^testing.T) {
	c, ok := two_clients(t)
	if !ok do return
	defer two_clients_close(&c)
	host := &c.store.default_session
	c.store.host_access = true
	run_in(t, host, "ALTER TABLE note RENAME TO note2")
	c.store.host_access = false
	testing.expect_value(t, count_in(t, c.luis, "SELECT count(*) FROM note2"), i64(1))
	testing.expect_value(t, count_in(t, c.ana, "SELECT count(*) FROM note2"), i64(2))
	c.store.host_access = true
	run_in(t, host, "CREATE TABLE note (id INTEGER PRIMARY KEY, owner IDENTITY, body TEXT)")
	run_in(t, host, fmt.tprintf("INSERT INTO note (owner, body) VALUES ('%s', 'x'), ('%s', 'y')", ANA, LUIS))
	c.store.host_access = false
	testing.expect_value(t, count_in(t, c.luis, "SELECT count(*) FROM note"), i64(2))
	c.store.host_access = true
	for sql in ([]string{"ALTER TABLE note2 DROP COLUMN owner", "ALTER TABLE note2 RENAME COLUMN owner TO who"}) {
		result, err := db.sql_execute_in(host, sql)
		testing.expectf(t, err.kind == .Invalid_Argument, "%s: %v %s", sql, err.kind, err.message)
		db.error_free(&err)
		db.sql_result_destroy(&result)
	}
	run_in(t, host, "ALTER TABLE note2 DROP COLUMN body")
	c.store.host_access = false
	testing.expect_value(t, count_in(t, c.luis, "SELECT count(*) FROM note2"), i64(1))
}

// Z-3, Z-4: once the database protects something (a grant, or a row policy
// on the table), a client does DDL only on a table it owns. It still creates
// tables, which are its own, and may alter and drop those. It never puts a
// trigger on the engine's tables.
@(test)
test_only_a_tables_owner_changes_it :: proc(t: ^testing.T) {
	for grants in ([]bool{false, true}) {
		c, ok := two_clients(t)
		if !ok do return
		defer two_clients_close(&c)
		if grants {
			c.store.host_access = true
			run_in(t, &c.store.default_session, "GRANT member TO '*'")
			run_in(t, &c.store.default_session, "GRANT insert ON note TO member")
			run_in(t, &c.store.default_session, "GRANT select ON note TO member")
			c.store.host_access = false
		}
		for sql in ([]string {
			"ALTER TABLE note ADD COLUMN extra TEXT",
			"ALTER TABLE note RENAME TO open_note",
			"ALTER TABLE note RENAME COLUMN body TO text",
			"ALTER TABLE note DROP COLUMN body",
			"CREATE INDEX note_body ON note (body)",
			"CREATE TRIGGER copy AFTER INSERT ON note BEGIN SELECT 1; END",
			"DROP TABLE note",
		}) {
			refused(t, c.luis, sql)
		}
		if grants do refused(t, c.luis, "CREATE TRIGGER t_grant AFTER INSERT ON _grant BEGIN SELECT 1; END")
		// Luis's own table is his to change.
		run_in(t, c.luis, "CREATE TABLE spy (body TEXT)")
		run_in(t, c.luis, "CREATE INDEX spy_body ON spy (body)")
		run_in(t, c.luis, "CREATE TRIGGER spy_log AFTER INSERT ON spy BEGIN SELECT 1; END")
		run_in(t, c.luis, "ALTER TABLE spy ADD COLUMN extra TEXT")
		run_in(t, c.luis, "ALTER TABLE spy RENAME TO spy2")
		// ... and, once the database grants anything, not Ana's: the owner
		// follows the rename. A database that protects nothing stays open.
		if grants do refused(t, c.ana, "DROP TABLE spy2")
		run_in(t, c.luis, "DROP TABLE spy2")
		// The notes are still whole, and still filtered.
		testing.expect_value(t, count_in(t, c.luis, "SELECT count(*) FROM note"), i64(1))
		testing.expect_value(t, count_in(t, c.ana, "SELECT count(*) FROM note"), i64(2))
	}
}

// Z-5: once the database grants anything, a client reads a table only with
// SELECT on it, however the read is spelled. Its own tables it reads without
// one, and the host reads everything.
@(test)
test_select_is_granted :: proc(t: ^testing.T) {
	c, ok := two_clients(t)
	if !ok do return
	defer two_clients_close(&c)
	host := &c.store.default_session
	c.store.host_access = true
	run_in(t, host, "CREATE TABLE secret (v TEXT)")
	run_in(t, host, "INSERT INTO secret VALUES ('s')")
	run_in(t, host, "CREATE VIEW secret_view AS SELECT v FROM secret")
	run_in(t, host, "GRANT member TO '*'")
	run_in(t, host, "GRANT select ON note TO member")
	c.store.host_access = false
	for sql in ([]string {
		"SELECT v FROM secret",
		"SELECT (SELECT v FROM secret)",
		"SELECT count(*) FROM note WHERE EXISTS (SELECT 1 FROM secret)",
		"SELECT v FROM secret_view",
		"SELECT n.body FROM note n JOIN secret s ON 1",
	}) {
		refused(t, c.luis, sql)
	}
	testing.expect_value(t, count_in(t, c.luis, "SELECT count(*) FROM note"), i64(1))
	// A subscription is a read too.
	c.host.session = c.luis
	_, snapshot, err := db.host_subscribe_many_owned(c.host, []string{"SELECT v FROM secret"}, 2)
	db.host_snapshot_destroy(snapshot)
	c.host.session = nil
	testing.expectf(t, err.kind == .Permission_Denied, "subscribe: %v %s", err.kind, err.message)
	db.error_free(&err)
	// Luis's own table needs no grant, and the host reads everything.
	run_in(t, c.luis, "CREATE TABLE mine (v TEXT)")
	run_in(t, c.luis, "INSERT INTO mine VALUES ('m')")
	testing.expect_value(t, count_in(t, c.luis, "SELECT count(*) FROM mine"), i64(1))
	c.store.host_access = true
	testing.expect_value(t, count_in(t, host, "SELECT count(*) FROM secret"), i64(1))
	run_in(t, host, "GRANT select ON secret TO member")
	c.store.host_access = false
	testing.expect_value(t, count_in(t, c.luis, "SELECT count(*) FROM secret"), i64(1))
}

@(private = "file")
Closures :: struct {
	ids:     [dynamic]u64,
	reasons: [dynamic]string,
	deltas:  int,
}

@(private = "file")
capture_closures :: proc(ctx: rawptr, update: ^db.Subscription_Update) {
	closures := (^Closures)(ctx)
	if update.closed {
		append(&closures.ids, update.subscription_id)
		append(&closures.reasons, strings.clone(update.reason))
	} else {
		closures.deltas += 1
	}
}

// DE-54: a subscription whose subscriber loses a table it reads, by a revoked
// grant or a changed row policy, is closed instead of updated; it kept
// receiving the rows the grant no longer allowed. A subscription the change
// does not touch stays and keeps its deltas.
@(test)
test_a_revoked_grant_closes_an_open_subscription :: proc(t: ^testing.T) {
	c, ok := two_clients(t)
	if !ok do return
	defer two_clients_close(&c)
	host := &c.store.default_session
	c.store.host_access = true
	run_in(t, host, "CREATE TABLE open_board (id INTEGER PRIMARY KEY, body TEXT)")
	run_in(t, host, "GRANT member TO '*'")
	run_in(t, host, "GRANT select ON note TO member")
	run_in(t, host, "GRANT select ON open_board TO member")
	// The host's own writes ask the grants too.
	run_in(t, host, "GRANT insert ON note TO member")
	run_in(t, host, "GRANT insert ON open_board TO member")
	c.store.host_access = false
	closures: Closures
	defer {
		for reason in closures.reasons do delete(reason)
		delete(closures.reasons)
		delete(closures.ids)
	}
	c.host.on_update = capture_closures
	c.host.on_update_ctx = &closures

	c.host.session = c.ana
	note_id, note_snapshot, note_err := db.host_subscribe_many_owned(c.host, []string{"SELECT body FROM note"}, 1)
	defer db.host_snapshot_destroy(note_snapshot)
	board_id, board_snapshot, board_err := db.host_subscribe_many_owned(c.host, []string{"SELECT body FROM open_board"}, 1)
	defer db.host_snapshot_destroy(board_snapshot)
	c.host.session = nil
	if !testing.expectf(t, note_err.kind == .None && board_err.kind == .None, "subscribe: %s %s", note_err.message, board_err.message) do return

	// The grant on note goes: Ana's subscription to it ends, the other stays.
	c.store.host_access = true
	run_in(t, host, "REVOKE select ON note FROM member")
	run_in(t, host, fmt.tprintf("INSERT INTO note (owner, body) VALUES ('%s', 'after the revoke')", ANA))
	run_in(t, host, "INSERT INTO open_board (body) VALUES ('still served')")
	c.store.host_access = false
	testing.expect_value(t, len(closures.ids), 1)
	if len(closures.ids) == 1 {
		testing.expect_value(t, closures.ids[0], note_id)
		testing.expectf(t, strings.contains(closures.reasons[0], "note"), "the reason names the table: %s", closures.reasons[0])
	}
	testing.expect_value(t, db.host_subscription_owner(c.host, note_id), u64(0))
	testing.expect_value(t, db.host_subscription_owner(c.host, board_id), u64(1))
	testing.expect(t, closures.deltas >= 1, "the subscription the revoke did not touch still gets its delta")

	// A changed row policy closes the subscriptions over its table too.
	c.host.session = c.ana
	_, again_snapshot, again_err := db.host_subscribe_many_owned(c.host, []string{"SELECT body FROM open_board"}, 1)
	defer db.host_snapshot_destroy(again_snapshot)
	c.host.session = nil
	testing.expectf(t, again_err.kind == .None, "subscribe: %s", again_err.message)
	c.store.host_access = true
	run_in(t, host, "CREATE POLICY board_none ON open_board USING (false)")
	c.store.host_access = false
	testing.expect_value(t, len(closures.ids), 3)
}
