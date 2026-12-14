package tests

import "core:testing"

import db "../engine"

// TX_SIZE_CAP is what a Tx may measure. A store reuses closed transactions
// (tx_take) and zeroes each one before handing it out, so every transaction,
// even an empty commit, pays for its size: a fixed array of view names made it
// 1.5 KiB larger in `15781df` and an empty commit 40 ns slower, and nobody
// noticed until the parity gate did (DE-74). Raising the cap is a decision, made
// here with the reason.
@(private = "file")
TX_SIZE_CAP :: 1744

@(test)
test_a_transaction_stays_under_its_size_cap :: proc(t: ^testing.T) {
	testing.expectf(t, size_of(db.Tx) <= TX_SIZE_CAP, "a Tx is %d bytes, over the cap of %d", size_of(db.Tx), TX_SIZE_CAP)
}

// A closed transaction goes back to its store and the next one, read or write,
// reuses it. Nothing of the first may be seen by the second: not its flags, not
// the table its inserts resolved, not its staged rows.
@(test)
test_a_reused_transaction_starts_clean :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	result, exec_err := db.sql_execute(store, "CREATE TABLE pool_t (id INTEGER PRIMARY KEY, v TEXT)")
	db.sql_result_destroy(&result)
	if !testing.expectf(t, db.error_ok(exec_err), "create: %s", exec_err.message) do return

	write := db.tx_begin_write(store)
	values := []db.Value{db.value_int(1), db.value_string("a")}
	_, insert_err := db.tx_insert(write, "pool_t", values)
	testing.expectf(t, db.error_ok(insert_err), "insert: %s", insert_err.message)
	testing.expect(t, write.insert_table != nil, "the insert resolved its table")
	first := write
	testing.expect(t, db.error_ok(db.tx_commit(write)))

	read := db.tx_begin_read(store)
	defer db.tx_end(read)
	when db.TX_POOL > 0 {
		testing.expect(t, read == first, "the read reuses the closed write's Tx")
	}
	testing.expect(t, read.read_only && read.active, "the read is a read")
	testing.expect(t, !read.wrote, "the read did not write")
	testing.expect(t, read.insert_table == nil && read.insert_name == "", "no table resolved by the earlier insert")
	testing.expect(t, len(read.state.writes) == 0, "no staged rows")
	testing.expect(t, !read.writer_held && read.read_seq == store.commit_seq, "its own writer and sequence")
}

// The store keeps at most TX_POOL closed transactions, however many were open
// at once.
@(test)
test_the_transaction_pool_is_bounded :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	reads: [db.TX_POOL + 3]^db.Tx
	for &read in reads do read = db.tx_begin_read(store)
	for read in reads do db.tx_end(read)
	testing.expectf(t, len(store.spare_txs) == db.TX_POOL, "the store keeps %d, want %d", len(store.spare_txs), db.TX_POOL)
}
