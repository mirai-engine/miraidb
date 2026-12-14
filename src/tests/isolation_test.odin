package tests

// Snapshot isolation under threads (DE-41): writers move amounts between
// accounts, one transaction per transfer, while readers check what every read
// transaction sees. The total never changes, a second read inside the same
// transaction sees the same rows as the first, and a transfer that rolls back
// leaves no trace. It runs on a store held in memory and on one whose tables
// live in page files, where reads hold the store's lock and writes go through
// the page pool.

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import db "../engine"

@(private = "file")
ACCOUNTS :: 40
@(private = "file")
START :: 1000

@(private = "file")
Isolation_State :: struct {
	store:      ^db.Store,
	stop:       i32,
	transfers:  i32,
	reads:      i32,
	wrong_sum:  i32,
	torn_read:  i32,
	errors:     i32,
	writer_id:  i32,
}

@(private = "file")
isolation_context :: proc() -> runtime.Context {
	ctx := db.oom_context()
	ctx.logger = context.logger
	return ctx
}

@(private = "file")
balances :: proc(tx: ^db.Tx) -> (out: [ACCOUNTS]i64, ok: bool) {
	result, err := db.sql_execute_in_tx(tx, "SELECT id, bal FROM acct ORDER BY id")
	defer db.sql_result_destroy(&result)
	defer db.error_free(&err)
	if !db.error_ok(err) || len(result.rows) != ACCOUNTS do return
	for row, i in result.rows {
		if row[1].kind != .Int do return
		out[i] = row[1].i
	}
	return out, true
}

@(private = "file")
isolation_run :: proc(t: ^testing.T, store: ^db.Store, face: string) {
	context = isolation_context()
	run_done(t, store, "CREATE TABLE acct (id INTEGER PRIMARY KEY, bal INTEGER NOT NULL)")
	run_done(t, store, fmt.tprintf("INSERT INTO acct SELECT value, %d FROM generate_series(1, %d)", START, ACCOUNTS))
	state := Isolation_State{store = store}
	writers: [3]^thread.Thread
	readers: [3]^thread.Thread
	for &writer in writers {
		writer = thread.create_and_start_with_data(&state, proc(data: rawptr) {
			state := (^Isolation_State)(data)
			context = db.oom_context()
			seed := u64(sync.atomic_add(&state.writer_id, 1) + 1)
			random := rand.create(seed)
			context.random_generator = rand.default_random_generator(&random)
			for sync.atomic_load(&state.stop) == 0 {
				from := rand.int_max(ACCOUNTS) + 1
				to := rand.int_max(ACCOUNTS) + 1
				amount := rand.int_max(50) + 1
				tx := db.tx_begin_write(state.store)
				ok := true
				for sql in ([]string {
					fmt.tprintf("UPDATE acct SET bal = bal - %d WHERE id = %d", amount, from),
					fmt.tprintf("UPDATE acct SET bal = bal + %d WHERE id = %d", amount, to),
				}) {
					result, err := db.sql_execute_in_tx(tx, sql)
					ok = ok && db.error_ok(err)
					db.sql_result_destroy(&result)
					db.error_free(&err)
				}
				// One transfer in eight gives up half way: it must leave nothing.
				if !ok || rand.int_max(8) == 0 {
					db.tx_rollback(tx)
					if !ok do sync.atomic_add(&state.errors, 1)
					continue
				}
				if !db.error_drop(db.tx_commit(tx)) {
					sync.atomic_add(&state.errors, 1)
					continue
				}
				sync.atomic_add(&state.transfers, 1)
			}
		})
	}
	for &reader in readers {
		reader = thread.create_and_start_with_data(&state, proc(data: rawptr) {
			state := (^Isolation_State)(data)
			context = db.oom_context()
			for sync.atomic_load(&state.stop) == 0 {
				tx := db.tx_begin_read(state.store)
				first, first_ok := balances(tx)
				// Let the writers commit between the two reads.
				thread.yield()
				second, second_ok := balances(tx)
				db.tx_end(tx)
				if !first_ok || !second_ok {
					sync.atomic_add(&state.errors, 1)
					continue
				}
				total: i64 = 0
				for balance in first do total += balance
				if total != ACCOUNTS * START do sync.atomic_add(&state.wrong_sum, 1)
				if first != second do sync.atomic_add(&state.torn_read, 1)
				sync.atomic_add(&state.reads, 1)
			}
		})
	}
	time.sleep(1500 * time.Millisecond)
	sync.atomic_store(&state.stop, 1)
	for worker in writers {
		thread.join(worker)
		thread.destroy(worker)
	}
	for worker in readers {
		thread.join(worker)
		thread.destroy(worker)
	}
	testing.expectf(t, sync.atomic_load(&state.transfers) > 0, "%s: no transfer committed", face)
	testing.expectf(t, sync.atomic_load(&state.reads) > 0, "%s: no read finished", face)
	testing.expectf(t, sync.atomic_load(&state.wrong_sum) == 0, "%s: %d reads saw a total other than %d", face, state.wrong_sum, ACCOUNTS * START)
	testing.expectf(t, sync.atomic_load(&state.torn_read) == 0, "%s: %d transactions read two different states", face, state.torn_read)
	testing.expectf(t, sync.atomic_load(&state.errors) == 0, "%s: %d statements failed", face, state.errors)
	testing.expect_value(t, scalar(t, store, "SELECT sum(bal) FROM acct").i, i64(ACCOUNTS * START))
}

@(test)
test_readers_see_whole_transfers_in_memory :: proc(t: ^testing.T) {
	context = isolation_context()
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	isolation_run(t, store, "memory")
}

@(test)
test_readers_see_whole_transfers_on_pages :: proc(t: ^testing.T) {
	context = isolation_context()
	PATH :: "_test_isolation_paged"
	db.remove_tree(PATH)
	defer db.remove_tree(PATH)
	store, err := db.store_open(PATH, {persistent = true, create = true, durable = false, paged_tables = true, page_frames = 8})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	isolation_run(t, store, "paged")
}
