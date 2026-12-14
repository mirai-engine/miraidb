package tests

// The commit paths (R2.1, DE-57): every way a transaction commits takes the
// same steps in the same order, so what one refuses another does not let
// through half done.

import "core:os"
import "core:strings"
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

@(private = "file")
SUPER_PAGE :: 4096

@(private = "file")
super_put :: proc(t: ^testing.T, vfs: ^db.Vfs, path: string, data: []u8) {
	file, err := vfs.ops.open(vfs, path, {.Read, .Write, .Create, .Trunc})
	if !testing.expectf(t, db.error_ok(err), "create %s: %s", path, err.message) {
		db.error_free(&err)
		return
	}
	defer vfs.ops.close(file)
	write_err := db.vfs_write_all(file, data)
	testing.expect(t, db.error_ok(write_err))
	db.error_free(&write_err)
}

@(private = "file")
super_be32 :: proc(out: ^[dynamic]u8, v: u32) {
	append(out, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
}

// super_journal is a rollback journal in SQLite's format holding page 2 as
// `old`, ending with the name of a super-journal when `super` is not empty.
@(private = "file")
super_journal :: proc(old: []u8, super: string) -> [dynamic]u8 {
	magic := [8]u8{0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7}
	nonce: u32 = 0x1234
	out: [dynamic]u8
	append(&out, ..magic[:])
	super_be32(&out, 1)
	super_be32(&out, nonce)
	super_be32(&out, 2)
	super_be32(&out, 512)
	super_be32(&out, SUPER_PAGE)
	for len(out) < 512 do append(&out, 0)
	super_be32(&out, 2)
	append(&out, ..old)
	sum := nonce
	for i := SUPER_PAGE - 200; i > 0; i -= 200 do sum += u32(old[i])
	super_be32(&out, sum)
	if len(super) > 0 {
		for len(out) % 512 != 0 do append(&out, 0)
		super_be32(&out, 0x4000_0000 / SUPER_PAGE + 1)
		append(&out, ..transmute([]u8)super)
		super_be32(&out, u32(len(super)))
		name_sum: u32 = 0
		for b in transmute([]u8)super do name_sum += u32(b)
		super_be32(&out, name_sum)
		append(&out, ..magic[:])
	}
	return out
}

// A hot journal that names a super-journal belongs to a transaction over
// several databases. With the super-journal gone the transaction committed and
// the journal is not played back; with it there, it did not, the journal is
// played back and the super-journal, named by no other hot journal, goes. The
// engine read every hot journal as one to play back (R2.1), which SQLite does
// not (checked against SQLite 3.45 with the same bytes).
@(test)
test_a_journal_naming_a_super_journal_plays_back_only_while_it_exists :: proc(t: ^testing.T) {
	memory := db.vfs_memory_new()
	defer db.vfs_memory_destroy(memory)
	for super_there in ([2]bool{false, true}) {
		path := super_there ? "there.db" : "gone.db"
		super := super_there ? "there.db-mj01" : "gone.db-mj01"
		image := make([]u8, 2 * SUPER_PAGE)
		defer delete(image)
		old := make([]u8, SUPER_PAGE)
		defer delete(old)
		for i in 0 ..< SUPER_PAGE {
			image[SUPER_PAGE + i] = 'N'
			old[i] = 'O'
		}
		super_put(t, memory, path, image)
		journal := super_journal(old, super)
		defer delete(journal)
		journal_path := super_there ? "there.db-journal" : "gone.db-journal"
		super_put(t, memory, journal_path, journal[:])
		if super_there {
			listed := "there.db-journal\x00"
			super_put(t, memory, super, transmute([]u8)listed)
		}
		recovered, err := db.sqlite_journal_recover_file(path, memory)
		testing.expectf(t, db.error_ok(err), "%s: %s", path, err.message)
		db.error_free(&err)
		testing.expect(t, recovered, "a journal was there")
		after, read_err := db.vfs_read_path(memory, path)
		defer delete(after)
		db.error_free(&read_err)
		if len(after) == 2 * SUPER_PAGE {
			testing.expectf(t, after[SUPER_PAGE] == (super_there ? 'O' : 'N'), "%s: page 2 holds %c", path, after[SUPER_PAGE])
		}
		testing.expectf(t, !db.log_file_exists(memory, super), "%s: the super-journal is left", path)
		testing.expectf(t, !db.sqlite_journal_hot(memory, journal_path), "%s: the journal is left", path)
	}
}

@(private = "file")
SJ_MAIN :: "_test_sj_main"
@(private = "file")
SJ_AUX :: "_test_sj_aux"
@(private = "file")
SJ_FILE :: "_test_sj_file.sqlite"

// sj_left lists what a transaction over several databases left in the
// working directory and in the engine databases: super-journals and markers.
@(private = "file")
sj_left :: proc() -> int {
	left := 0
	entries, err := os.read_all_directory_by_path(".", context.temp_allocator)
	if err != nil do return -1
	for entry in entries {
		if strings.has_prefix(entry.name, "_test_sj_") && strings.contains(entry.name, "-mj") do left += 1
	}
	for dir in ([]string{SJ_MAIN, SJ_AUX}) {
		if os.exists(strings.concatenate({dir, "/", db.SUPER_MARKER_NAME}, context.temp_allocator)) do left += 1
	}
	return left
}

@(private = "file")
sj_clean :: proc() {
	db.remove_tree(SJ_MAIN)
	db.remove_tree(SJ_AUX)
	os.remove(SJ_FILE)
	os.remove(SJ_FILE + "-journal")
	entries, err := os.read_all_directory_by_path(".", context.temp_allocator)
	if err != nil do return
	for entry in entries do if strings.has_prefix(entry.name, "_test_sj_") do db.remove_tree(entry.name)
}

// sj_open opens main with both attachments, and with `create` makes them.
@(private = "file")
sj_open :: proc(t: ^testing.T, create: bool, loc := #caller_location) -> ^db.Embed_Conn {
	if create {
		aux, aux_err := db.store_open(SJ_AUX, {persistent = true, create = true, durable = true})
		if !testing.expectf(t, db.error_ok(aux_err), "create aux: %s", aux_err.message, loc = loc) do return nil
		db.store_close(aux)
		testing.expect(t, db.sqlite_create_empty_file(SJ_FILE), "create the .sqlite file", loc = loc)
	}
	conn, err := db.embed_open(SJ_MAIN)
	if !testing.expectf(t, db.error_ok(err), "open main: %s", err.message, loc = loc) do return nil
	paths_ok(t, conn, "ATTACH '" + SJ_AUX + "' AS aux", loc = loc)
	paths_ok(t, conn, "ATTACH '" + SJ_FILE + "' AS file", loc = loc)
	if create {
		paths_ok(t, conn, "CREATE TABLE m (v INT)", loc = loc)
		paths_ok(t, conn, "CREATE TABLE aux.a (v INT)", loc = loc)
		paths_ok(t, conn, "CREATE TABLE file.f (v INT)", loc = loc)
	}
	return conn
}

// sj_counts are the rows of the three databases' tables, read after a
// reopen.
@(private = "file")
sj_counts :: proc(t: ^testing.T, loc := #caller_location) -> [3]i64 {
	conn := sj_open(t, false, loc)
	if conn == nil do return {-1, -1, -1}
	defer db.embed_close(conn)
	counts := [3]i64 {
		paths_count(t, conn, "SELECT count(*) FROM m", loc),
		paths_count(t, conn, "SELECT count(*) FROM aux.a", loc),
		paths_count(t, conn, "SELECT count(*) FROM file.f", loc),
	}
	// A .sqlite file's journal is played back where it is read, and goes from
	// the disk with the next write, as a journal of one database does; the
	// super-journal stays as long as a journal that names it is hot.
	paths_ok(t, conn, "INSERT INTO file.f VALUES (9)", loc = loc)
	paths_ok(t, conn, "DELETE FROM file.f WHERE v = 9", loc = loc)
	return counts
}

// A transaction that writes main, an attached engine database and an
// attached .sqlite file commits through a super-journal (R2.1, DE-57): each
// database committed on its own, so a crash between two of them kept one
// part and lost the other. A crash before the super-journal goes takes every
// part back; one after it keeps every part; a commit that ends leaves no
// super-journal, marker or journal behind.
@(test)
test_a_transaction_over_several_databases_commits_whole_or_not_at_all :: proc(t: ^testing.T) {
	sj_clean()
	defer sj_clean()
	for crash in db.Super_Crash {
		sj_clean()
		conn := sj_open(t, true)
		if conn == nil do return
		paths_ok(t, conn, "INSERT INTO m VALUES (0)")
		conn.store.super_crash = crash
		paths_ok(t, conn, "BEGIN")
		paths_ok(t, conn, "INSERT INTO m VALUES (1)")
		paths_ok(t, conn, "INSERT INTO aux.a VALUES (1)")
		paths_ok(t, conn, "INSERT INTO file.f VALUES (1)")
		committed := db.embed_exec(conn, "COMMIT")
		testing.expectf(t, db.error_ok(committed) == (crash != .Before_Commit_Point), "%v: commit answered %s", crash, committed.message)
		db.error_free(&committed)
		if db.embed_in_transaction(conn) do paths_ok(t, conn, "ROLLBACK")
		left := sj_left()
		testing.expectf(t, (left == 0) == (crash == .None), "%v: %d super-journals and markers left at the commit", crash, left)
		db.embed_close(conn)
		want := crash == .Before_Commit_Point ? [3]i64{1, 0, 0} : [3]i64{2, 1, 1}
		got := sj_counts(t)
		testing.expectf(t, got == want, "%v: rows after reopening %v, want %v", crash, got, want)
		testing.expectf(t, sj_left() == 0, "%v: %d super-journals and markers left after reopening", crash, sj_left())
		testing.expectf(t, !db.sqlite_journal_hot(nil, SJ_FILE + "-journal"), "%v: the .sqlite journal is left", crash)
	}
}

// An attached database keeps its own path: the text of the ATTACH lives in the
// statement's arena, which is emptied and zeroed once the statement ends, and
// the store and its log used to point into it (DE-75).
@(test)
test_an_attached_database_keeps_its_own_path :: proc(t: ^testing.T) {
	MAIN :: "_test_de75_main"
	SIDE :: "_test_de75_side"
	db.remove_tree(MAIN)
	db.remove_tree(SIDE)
	defer db.remove_tree(MAIN)
	defer db.remove_tree(SIDE)
	side, side_err := db.store_open(SIDE, {persistent = true, create = true})
	if !testing.expectf(t, db.error_ok(side_err), "create side: %s", side_err.message) do return
	db.store_close(side)
	conn, err := db.embed_open(MAIN)
	if !testing.expectf(t, db.error_ok(err), "open main: %s", err.message) do return
	defer db.embed_close(conn)
	paths_ok(t, conn, "ATTACH '" + SIDE + "' AS side")
	// More statements reuse the arena the ATTACH text was in.
	paths_ok(t, conn, "CREATE TABLE side.t (v TEXT)")
	paths_ok(t, conn, "INSERT INTO side.t VALUES ('xxxxxxxxxxxxxxxxxxxxxxxx')")
	attached := db.session_attached_get(&conn.session, "side")
	if !testing.expect(t, attached != nil, "side is attached") do return
	testing.expect_value(t, attached.path, SIDE)
	testing.expect_value(t, attached.log.directory, SIDE)
}
