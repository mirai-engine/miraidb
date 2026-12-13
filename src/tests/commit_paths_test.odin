package tests

// The commit paths (R2.1, DE-57): every way a transaction commits takes the
// same steps in the same order, so what one refuses another does not let
// through half done.

import "core:testing"

import db "../engine"

@(private = "file")
paths_count :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) -> i64 {
	stmt := db.embed_prepare(conn, sql)
	if !testing.expectf(t, stmt != nil, "prepare %s: %s", sql, db.embed_error(conn), loc = loc) do return -1
	defer db.embed_finalize(stmt)
	has_row, err := db.embed_step(stmt)
	defer db.error_free(&err)
	if !testing.expectf(t, db.error_ok(err) && has_row, "step %s: %s", sql, err.message, loc = loc) do return -1
	return db.embed_column_int(stmt, 0)
}

@(private = "file")
paths_ok :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) {
	err := db.embed_exec(conn, sql)
	defer db.error_free(&err)
	testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message, loc = loc)
}

// A commit hook that refuses the commit refuses all of it: the attached
// databases committed their part before the hook was asked, and kept it
// (DE-57, DUR-6).
@(test)
test_a_refused_commit_leaves_the_attached_databases_alone :: proc(t: ^testing.T) {
	conn, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	paths_ok(t, conn, "ATTACH ':memory:' AS aux")
	paths_ok(t, conn, "CREATE TABLE aux.t (v INT)")
	paths_ok(t, conn, "CREATE TABLE m (v INT)")
	conn.session.hooks.commit = proc(ctx: rawptr) -> bool {return true}
	defer conn.session.hooks.commit = nil
	paths_ok(t, conn, "BEGIN")
	paths_ok(t, conn, "INSERT INTO aux.t VALUES (1)")
	paths_ok(t, conn, "INSERT INTO m VALUES (1)")
	refused := db.embed_exec(conn, "COMMIT")
	testing.expect(t, !db.error_ok(refused), "the hook refused the commit")
	db.error_free(&refused)
	// A transaction that wrote only the attached database asks the hook too.
	paths_ok(t, conn, "BEGIN")
	paths_ok(t, conn, "INSERT INTO aux.t VALUES (2)")
	refused = db.embed_exec(conn, "COMMIT")
	testing.expect(t, !db.error_ok(refused), "the hook refused the attached-only commit")
	db.error_free(&refused)
	conn.session.hooks.commit = nil
	if db.embed_in_transaction(conn) do paths_ok(t, conn, "ROLLBACK")
	testing.expect_value(t, paths_count(t, conn, "SELECT count(*) FROM aux.t"), i64(0))
	testing.expect_value(t, paths_count(t, conn, "SELECT count(*) FROM m"), i64(0))
}

// A transaction that wrote an attached database cannot be prepared for a
// group: the group commits the main store's part only, and the attached part
// was dropped without a word (DE-57, DUR-6).
@(test)
test_a_transaction_with_an_attached_write_is_not_prepared :: proc(t: ^testing.T) {
	conn, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	paths_ok(t, conn, "ATTACH ':memory:' AS aux")
	paths_ok(t, conn, "CREATE TABLE aux.t (v INT)")
	paths_ok(t, conn, "BEGIN")
	paths_ok(t, conn, "INSERT INTO aux.t VALUES (1)")
	tx := db.embed_current_tx(conn)
	if !testing.expect(t, tx != nil, "an open transaction") do return
	prepared, prepare_err := db.tx_prepare(tx)
	// Preparing closes the transaction, whatever it answers.
	conn.tx = nil
	defer db.prepared_destroy(prepared)
	testing.expect(t, prepared == nil, "nothing to commit in a group")
	testing.expect_value(t, prepare_err.kind, db.Error_Kind.Sql_Unsupported)
	db.error_free(&prepare_err)
}

// paths_prepare stages `sql` in a write transaction of its own and prepares it.
@(private = "file")
paths_prepare :: proc(t: ^testing.T, store: ^db.Store, sql: string, loc := #caller_location) -> ^db.Prepared_Tx {
	tx := db.tx_begin_write(store)
	result, err := db.sql_execute_in_tx(tx, sql)
	db.sql_result_destroy(&result)
	if !testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message, loc = loc) {
		db.error_free(&err)
		db.tx_rollback(tx)
		return nil
	}
	prepared, prepare_err := db.tx_prepare(tx)
	testing.expectf(t, db.error_ok(prepare_err), "prepare %s: %s", sql, prepare_err.message, loc = loc)
	db.error_free(&prepare_err)
	return prepared
}

@(private = "file")
paths_store_count :: proc(store: ^db.Store, sql: string) -> i64 {
	result, err := db.sql_execute(store, sql)
	defer db.error_free(&err)
	defer db.sql_result_destroy(&result)
	if !db.error_ok(err) || len(result.rows) == 0 do return -1
	return result.rows[0][0].i
}

// Two prepared transactions that insert into the same table commit together:
// the second staged its rows under the row ids the first took, and the group
// refused them as taken (DE-46).
@(test)
test_a_group_of_two_inserts_into_one_table_commits :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE t (v INT)")
	run_done(t, store, "CREATE TABLE s (id INTEGER PRIMARY KEY AUTOINCREMENT, v INT)")
	first := paths_prepare(t, store, "INSERT INTO t VALUES (1), (2)")
	second := paths_prepare(t, store, "INSERT INTO t VALUES (3)")
	third := paths_prepare(t, store, "INSERT INTO s (v) VALUES (1)")
	fourth := paths_prepare(t, store, "INSERT INTO s (v) VALUES (2)")
	defer for prepared in ([]^db.Prepared_Tx{first, second, third, fourth}) do db.prepared_destroy(prepared)
	if first == nil || second == nil || third == nil || fourth == nil do return
	written, commit_err := db.store_commit_prepared(store, []^db.Prepared_Tx{first, second, third, fourth})
	defer db.error_free(&commit_err)
	testing.expectf(t, db.error_ok(commit_err), "group commit: %s", commit_err.message)
	testing.expect_value(t, written, 4)
	testing.expect_value(t, paths_store_count(store, "SELECT count(DISTINCT rowid) FROM t"), i64(3))
	testing.expect_value(t, paths_store_count(store, "SELECT count(DISTINCT id) FROM s"), i64(2))
}

// A damaged store refuses a group as it refuses a transaction's commit
// (DUR-10).
@(test)
test_a_damaged_store_refuses_a_group :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE t (v INT)")
	prepared := paths_prepare(t, store, "INSERT INTO t VALUES (1)")
	defer db.prepared_destroy(prepared)
	if prepared == nil do return
	cause := db.errf(.Io, "a test broke it")
	db.store_damage(store, cause)
	db.error_free(&cause)
	_, commit_err := db.store_commit_prepared(store, []^db.Prepared_Tx{prepared})
	defer db.error_free(&commit_err)
	testing.expect(t, !db.error_ok(commit_err), "the damaged store refused the group")
	db.error_free(&store.damaged)
	testing.expect_value(t, paths_store_count(store, "SELECT count(*) FROM t"), i64(0))
}

// A group whose sync fails is not served: its rows were applied before the
// sync and stayed readable after the group answered the error, though the log
// may not hold them (DUR-9). The store refuses what follows, and reopened it
// holds what committed before the group.
@(test)
test_a_group_whose_sync_fails_is_taken_back :: proc(t: ^testing.T) {
	memory := db.vfs_memory_new()
	defer db.vfs_memory_destroy(memory)
	fault := db.vfs_fault_new(memory)
	defer db.vfs_fault_destroy(fault)
	path := "_group_sync_fault"
	store, err := db.store_open(path, {persistent = true, create = true, durable = true, vfs = fault})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	run_done(t, store, "CREATE TABLE t (v INT)")
	run_done(t, store, "INSERT INTO t VALUES (1)")
	first := paths_prepare(t, store, "INSERT INTO t VALUES (2)")
	second := paths_prepare(t, store, "INSERT INTO t VALUES (3)")
	db.vfs_fault_arm(fault, .Sync, 1)
	_, commit_err := db.store_commit_prepared(store, []^db.Prepared_Tx{first, second})
	fired := db.vfs_fault_fired(fault)
	db.vfs_fault_arm(fault, .None, 0)
	db.prepared_destroy(first)
	db.prepared_destroy(second)
	testing.expect(t, fired, "the group synced")
	testing.expect(t, !db.error_ok(commit_err), "the group reported its failed sync")
	db.error_free(&commit_err)
	refused, refused_err := db.sql_execute(store, "SELECT count(*) FROM t")
	db.sql_result_destroy(&refused)
	testing.expect(t, !db.error_ok(refused_err), "the store refuses statements after the failed group")
	db.error_free(&refused_err)
	db.store_close(store)
	reopened, reopen_err := db.store_open(path, {persistent = true, create = false, durable = false, vfs = memory})
	if !testing.expectf(t, db.error_ok(reopen_err), "reopen: %s", reopen_err.message) do return
	defer db.store_close(reopened)
	testing.expect_value(t, paths_store_count(reopened, "SELECT count(*) FROM t"), i64(1))
}

// A page written out of a full pool holds rows of a commit whose record the
// log may not have synced yet (synchronous=NORMAL). The open trusts page files
// whose sequence matches the log's, so a power cut that kept the page and lost
// the record opened half a commit as whole (DUR-7). The log is synced before
// the page is written: the moment a page of a commit can reach the disk, its
// record is there first, and a power cut right after keeps the whole commit.
@(test)
test_an_evicted_page_waits_for_its_commit_in_the_log :: proc(t: ^testing.T) {
	vfs := db.vfs_crash_new()
	defer db.vfs_crash_destroy(vfs)
	options := db.Store_Options {
		persistent   = true,
		create       = true,
		durable      = true,
		durability   = .Batched,
		vfs          = vfs,
		paged_tables = true,
		page_frames  = 8,
	}
	store, err := db.store_open("evicted", options)
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	run_done(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
	db.store_close(store)
	options.create = false
	store, err = db.store_open("evicted", options)
	if !testing.expectf(t, db.error_ok(err), "reopen: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 2000) INSERT INTO t SELECT x, printf('%0100d', x) FROM c")
	image := db.vfs_crash_now(vfs, .Power)
	defer db.vfs_memory_destroy(image)
	reopened, reopen_err := db.store_open("evicted", {persistent = true, create = false, durable = false, vfs = image})
	if !testing.expectf(t, db.error_ok(reopen_err), "open the image: %s", reopen_err.message) do return
	defer db.store_close(reopened)
	testing.expect_value(t, paths_store_count(reopened, "SELECT count(*) FROM t"), i64(2000))
}

// synchronous=NORMAL syncs its last commits when the database closes, and a
// close whose sync fails says so: the error was dropped, and the program that
// closed the database never learned its last commits may be gone (DUR-12).
@(test)
test_a_close_whose_sync_fails_reports_it :: proc(t: ^testing.T) {
	memory := db.vfs_memory_new()
	defer db.vfs_memory_destroy(memory)
	fault := db.vfs_fault_new(memory)
	defer db.vfs_fault_destroy(fault)
	store, err := db.store_open("_close_sync_fault", {persistent = true, create = true, durable = true, durability = .Batched, vfs = fault})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	run_done(t, store, "CREATE TABLE t (v INT)")
	run_done(t, store, "INSERT INTO t VALUES (1)")
	db.vfs_fault_arm(fault, .Sync, 1)
	close_err := db.store_close(store)
	fired := db.vfs_fault_fired(fault)
	db.vfs_fault_arm(fault, .None, 0)
	defer db.error_free(&close_err)
	testing.expect(t, fired, "the close synced the log")
	testing.expect(t, !db.error_ok(close_err), "the close reported its failed sync")
}

@(private = "file")
VACUUM_ROWS :: 20

// vacuum_workload fills a database and copies it with VACUUM INTO.
@(private = "file")
vacuum_workload :: proc(t: ^testing.T, vfs: ^db.Vfs) {
	store, err := db.store_open("source", {persistent = true, create = true, durable = true, vfs = vfs})
	if !db.error_ok(err) {
		db.error_free(&err)
		return
	}
	defer db.store_close(store)
	if !db.error_ok(run_err(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")) do return
	if !db.error_ok(run_err(t, store, "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 20) INSERT INTO t SELECT x, printf('row %d', x) FROM c")) do return
	copy_err := db.store_vacuum_into(store, "copy")
	db.error_free(&copy_err)
}

// VACUUM INTO writes its copy under a name of its own and renames it into
// place once synced: it wrote the copy at its path, so a crash halfway left a
// database there holding part of the state, or none (DUR-14). The power goes
// at every step: the copy is either not there or whole.
@(test)
test_a_vacuum_into_copy_is_whole_or_absent :: proc(t: ^testing.T) {
	steps: u64
	{
		vfs := db.vfs_crash_new()
		defer db.vfs_crash_destroy(vfs)
		vacuum_workload(t, vfs)
		steps = db.vfs_crash_steps(vfs)
	}
	testing.expect(t, steps > 10, "the workload reaches the disk")
	whole, absent := 0, 0
	for mode in ([?]db.Crash_Mode{.Process, .Power}) {
		for step in 1 ..= steps {
			vfs := db.vfs_crash_new()
			db.vfs_crash_arm(vfs, step, mode)
			vacuum_workload(t, vfs)
			image := db.vfs_crash_take_image(vfs)
			db.vfs_crash_destroy(vfs)
			if image == nil do continue
			defer db.vfs_memory_destroy(image)
			copy, open_err := db.store_open("copy", {persistent = true, create = false, durable = false, vfs = image})
			if !db.error_ok(open_err) {
				db.error_free(&open_err)
				absent += 1
				continue
			}
			defer db.store_close(copy)
			got := paths_store_count(copy, "SELECT count(*) FROM t")
			testing.expectf(t, got == VACUUM_ROWS, "%v crash before step %d of %d: the copy holds %d rows", mode, step, steps, got)
			whole += 1
		}
	}
	testing.expectf(t, whole > 0 && absent > 0, "the crashes fell before and after the copy: %d whole, %d absent of %d steps", whole, absent, steps)
}
