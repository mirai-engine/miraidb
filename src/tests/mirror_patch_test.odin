package tests

import "core:fmt"
import "core:os"
import "core:testing"

import db "../engine"

// The mirror patches a commit into the file instead of re-encoding it (D37):
// a table without an INTEGER PRIMARY KEY by the engine's row id, which is the
// rowid the file gave the row; a table with an index by building the index
// again; and a commit that changed nothing does not touch the file.

@(private = "file")
mp_export :: proc(t: ^testing.T, path: string, statements: []string) -> bool {
	os.remove(path)
	os.remove(fmt.tprintf("%s-journal", path))
	// The store it is written from is the test's own: the tests run at once.
	name := fmt.tprintf("mirror_patch_%s", path)
	source := fresh_db(t, name)
	if source == nil do return false
	defer cleanup_db(source, name)
	for statement in statements do run_done(t, source, statement)
	_, _, export_err := db.sqlite_file_write(source, path)
	return testing.expectf(t, db.error_ok(export_err), "export: %s", export_err.message)
}

@(private = "file")
mp_exec :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) {
	err := db.embed_exec(conn, sql)
	defer db.error_free(&err)
	testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message, loc = loc)
}

@(private = "file")
mp_valid :: proc(t: ^testing.T, path: string, loc := #caller_location) {
	ok, reason := db.sqlite_mirror_validate(path, context.temp_allocator)
	testing.expectf(t, ok, "the file is not valid: %s", reason, loc = loc)
}

@(test)
test_a_table_without_an_integer_key_keeps_its_rowids :: proc(t: ^testing.T) {
	path := "_test_mirror_rowids.db"
	defer os.remove(path)
	// Rowids with gaps, as SQLite leaves them after deletes.
	setup := []string {
		"CREATE TABLE c (x INTEGER, y TEXT)",
		"INSERT INTO c (rowid, x, y) VALUES (5, 1, 'a'), (9, 2, 'b'), (40, 3, 'c')",
	}
	if !mp_export(t, path, setup) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	// The rowids are the file's, not numbered again from 1.
	testing.expect_value(t, scalar(t, conn.store, "SELECT group_concat(rowid) FROM (SELECT rowid FROM c ORDER BY rowid)").s, "5,9,40")
	mp_exec(t, conn, "INSERT INTO c (x, y) VALUES (4, 'd')")
	mp_exec(t, conn, "UPDATE c SET y = 'B' WHERE x = 2")
	mp_exec(t, conn, "DELETE FROM c WHERE x = 1")
	// Each commit was a patch, under the rows' own rowids.
	testing.expect_value(t, conn.store.mirror_full_writes, 0)
	db.embed_close(conn)
	mp_valid(t, path)

	again, again_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(again_err), "reopen: %s", again_err.message) do return
	defer db.embed_close(again)
	testing.expect_value(t, scalar(t, again.store, "SELECT group_concat(rowid || ':' || y) FROM (SELECT rowid, y FROM c ORDER BY rowid)").s, "9:B,40:c,41:d")
}

@(test)
test_a_table_with_an_index_is_patched :: proc(t: ^testing.T) {
	path := "_test_mirror_index.db"
	defer os.remove(path)
	setup := []string {
		"CREATE TABLE tags (id INTEGER PRIMARY KEY, tag TEXT, n INTEGER)",
		"CREATE INDEX tags_tag ON tags (tag)",
		"CREATE INDEX tags_n ON tags (n DESC, tag)",
		"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 120) INSERT INTO tags SELECT i, 'tag' || (i * 7 % 120), i % 13 FROM s",
	}
	if !mp_export(t, path, setup) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	mp_exec(t, conn, "INSERT INTO tags VALUES (1000, 'aaa first', 99)")
	mp_exec(t, conn, "UPDATE tags SET tag = 'zzz last', n = -1 WHERE id = 7")
	mp_exec(t, conn, "DELETE FROM tags WHERE id = 8")
	mp_exec(t, conn, "INSERT INTO tags SELECT id + 2000, tag || 'x', n FROM tags WHERE id < 20")
	// The indexes were built again; the file was not re-encoded.
	testing.expect_value(t, conn.store.mirror_full_writes, 0)
	db.embed_close(conn)
	// Every index holds one entry per row, in its order (DESC included).
	mp_valid(t, path)
}

@(test)
test_a_commit_that_changed_nothing_leaves_the_file :: proc(t: ^testing.T) {
	path := "_test_mirror_empty.db"
	defer os.remove(path)
	setup := []string{"CREATE TABLE e (id INTEGER PRIMARY KEY, v TEXT)", "INSERT INTO e VALUES (1, 'one')"}
	if !mp_export(t, path, setup) do return
	before, counted := db.sqlite_file_change_counter(path)
	if !testing.expect(t, counted) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	// The read goes through the connection: a statement on the store would wait
	// for the transaction the connection holds.
	mp_exec(t, conn, "BEGIN IMMEDIATE")
	mp_exec(t, conn, "SELECT v FROM e WHERE id = 1")
	mp_exec(t, conn, "COMMIT")
	mp_exec(t, conn, "BEGIN")
	mp_exec(t, conn, "COMMIT")
	after, _ := db.sqlite_file_change_counter(path)
	testing.expect_value(t, after, before)
	testing.expect_value(t, conn.store.mirror_pages_written, 0)
}

// The mirror hears each update and delete with the row it replaced, TEMP
// changes left out of the list and of its old rows alike, and checks that row
// against the rowid it holds the row under (A4.2): an IPK that moves, a row
// deleted and inserted again in one commit, a table keyed by its rowid, and
// TEMP writes around them in the same transaction all patch, with no "old row"
// fallback.
@(test)
test_the_mirror_hears_the_row_each_change_replaced :: proc(t: ^testing.T) {
	path := "_test_mirror_old_rows.db"
	defer os.remove(path)
	setup := []string {
		"CREATE TABLE k (id INTEGER PRIMARY KEY, v TEXT)",
		"CREATE TABLE r (x INTEGER, y TEXT)",
		"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 50) INSERT INTO k SELECT i, 'k' || i FROM s",
		"INSERT INTO r (rowid, x, y) VALUES (3, 1, 'a'), (8, 2, 'b'), (21, 3, 'c')",
	}
	if !mp_export(t, path, setup) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	mp_exec(t, conn, "CREATE TEMP TABLE scratch (n INTEGER)")
	for sql in ([]string {
		"BEGIN",
		"INSERT INTO scratch VALUES (1)",
		"UPDATE k SET id = 500, v = 'moved' WHERE id = 7",
		"INSERT INTO scratch VALUES (2)",
		"DELETE FROM k WHERE id = 9",
		"INSERT INTO k VALUES (9, 'again')",
		"UPDATE scratch SET n = n + 1",
		"UPDATE r SET y = 'B' WHERE x = 2",
		"DELETE FROM r WHERE x = 3",
		"DELETE FROM scratch WHERE n = 2",
		"UPDATE k SET v = 'twice' WHERE id = 500",
		"COMMIT",
	}) {
		mp_exec(t, conn, sql)
	}
	mp_exec(t, conn, "UPDATE k SET v = v || '!' WHERE id BETWEEN 20 AND 30")
	mp_exec(t, conn, "DELETE FROM k WHERE id BETWEEN 46 AND 50")
	testing.expectf(t, conn.store.mirror_full_writes == 0, "the commits re-encoded the file %d times: %v", conn.store.mirror_full_writes, conn.store.mirror_rewrite_causes)
	_, fell_back := conn.store.mirror_rewrite_causes["old row"]
	testing.expect(t, !fell_back, "an old row named another rowid than the file's")
	db.embed_close(conn)
	mp_valid(t, path)

	again, again_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(again_err), "reopen: %s", again_err.message) do return
	defer db.embed_close(again)
	testing.expect_value(t, scalar(t, again.store, "SELECT group_concat(id || ':' || v) FROM (SELECT id, v FROM k WHERE id IN (7, 9, 25, 500) ORDER BY id)").s, "9:again,25:k25!,500:twice")
	testing.expect_value(t, scalar(t, again.store, "SELECT group_concat(rowid || ':' || y) FROM (SELECT rowid, y FROM r ORDER BY rowid)").s, "3:a,8:B")
	testing.expect_value(t, scalar(t, again.store, "SELECT count(*) FROM k").i, i64(45))
}

// A commit that deletes rows and inserts rows under the same rowids edits a
// leaf twice for each of them, and the delete must land first. The edits were
// grouped by leaf with an unstable sort, which put some inserts before the
// delete of their own rowid and lost the rows: 27 of 356 here, a file SQLite's
// integrity_check still called sound. The index fuzz found it once A4.3 stopped
// re-encoding such commits for their indexes.
@(test)
test_a_rowid_deleted_and_taken_again_in_one_commit_stays :: proc(t: ^testing.T) {
	path := "_test_mirror_rowid_reuse.db"
	defer os.remove(path)
	setup := []string {
		"CREATE TABLE k (id INTEGER PRIMARY KEY, v TEXT)",
		"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 351) INSERT INTO k SELECT i, 'old' || i FROM s",
	}
	if !mp_export(t, path, setup) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	for sql in ([]string {
		"BEGIN",
		"DELETE FROM k WHERE id > 291",
		"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 65) INSERT INTO k (v) SELECT 'new' || i FROM s",
		"COMMIT",
	}) {
		mp_exec(t, conn, sql)
	}
	testing.expect_value(t, conn.store.mirror_full_writes, 0)
	db.embed_close(conn)
	mp_valid(t, path)

	again, again_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(again_err), "reopen: %s", again_err.message) do return
	defer db.embed_close(again)
	testing.expect_value(t, scalar(t, again.store, "SELECT count(*) || ':' || max(id) || ':' || sum(v LIKE 'new%') FROM k").s, "356:356:65")
}
