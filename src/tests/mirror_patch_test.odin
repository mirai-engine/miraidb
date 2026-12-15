package tests

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

import db "../engine"

// The mirror patches a commit into the file instead of re-encoding it (D37):
// a table without an INTEGER PRIMARY KEY by the engine's row id, which is the
// rowid the file gave the row; a table with an index by patching the index
// where its entries sort; and a commit that changed nothing does not touch the
// file.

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
	defer remove_db_files(path)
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
	defer remove_db_files(path)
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
	// The indexes were patched; the file was not re-encoded.
	testing.expect_value(t, conn.store.mirror_full_writes, 0)
	db.embed_close(conn)
	// Every index holds one entry per row, in its order (DESC included).
	mp_valid(t, path)
}

@(test)
test_a_commit_that_changed_nothing_leaves_the_file :: proc(t: ^testing.T) {
	path := "_test_mirror_empty.db"
	defer remove_db_files(path)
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
	defer remove_db_files(path)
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
	defer remove_db_files(path)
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

// Each index of a table is patched where its entries sort (D4): a tree of
// several levels takes inserts that split its leaves and its interior pages,
// deletes that empty leaves and take entries off interior pages, updates that
// move an entry and updates that leave it, keys long enough to spill onto
// overflow pages, a DESC part with a collation, partial and expression
// indexes, and a tree of three levels. Nothing is built again or re-encoded, and after every commit the
// file holds each entry once, in its index's order.
@(test)
test_an_index_is_patched_where_its_entries_sort :: proc(t: ^testing.T) {
	path := "_test_mirror_index_patch.db"
	defer remove_db_files(path)
	setup := []string {
		"CREATE TABLE w (id INTEGER PRIMARY KEY, word TEXT, n INTEGER, note TEXT, pad TEXT)",
		"CREATE INDEX w_word ON w (word COLLATE NOCASE DESC, n)",
		"CREATE INDEX w_n ON w (n)",
		"CREATE INDEX w_odd ON w (word) WHERE n % 2 = 1",
		"CREATE INDEX w_len ON w (length(note), id)",
		// Keys of ~160 bytes: about twenty a page, so three levels.
		"CREATE INDEX w_pad ON w (pad)",
		"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 3000) INSERT INTO w SELECT i, 'Word' || (i * 7919 % 3000), i % 97, substr('xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx', 1, i % 50), 'pppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppp' || i FROM s",
	}
	if !mp_export(t, path, setup) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	steps := []string {
		// Entries in the middle of every index: leaves and interior pages split.
		"INSERT INTO w SELECT id + 10000, 'mid' || id, id % 5, 'y', pad || 'm' FROM w WHERE id <= 500",
		// Keys of a few pages each, on overflow chains.
		"INSERT INTO w SELECT id + 20000, replace(hex(zeroblob(1500 + id)), '0', 'q') || id, id, 'long', 'long' || id FROM w WHERE id <= 40",
		// Entries that move, rows that join and leave the partial index, and an
		// update that leaves every index but one alone.
		"UPDATE w SET n = n + 1 WHERE id % 3 = 0",
		"UPDATE w SET note = note || 'z' WHERE id < 200",
		// Rowids that move: every entry of the row moves.
		"UPDATE w SET id = id + 50000 WHERE id BETWEEN 1000 AND 1100",
		// Runs of deletes empty leaves; long keys leave their chains.
		"DELETE FROM w WHERE id BETWEEN 100 AND 1500",
		"DELETE FROM w WHERE id > 20000 AND id < 20030",
		"DELETE FROM w WHERE id % 4 = 1",
		// Almost everything: the trees fold back into their roots.
		"DELETE FROM w WHERE id > 6",
		// And grow again, in order, from the right edge.
		"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 2500) INSERT INTO w SELECT i + 100000, 'again' || (100000 + i), i, 'n', substr(hex(zeroblob(80)), 1, 150) || i FROM s",
		"DELETE FROM w WHERE id = 3",
	}
	for sql in steps {
		mp_exec(t, conn, sql)
		mp_valid(t, path)
		testing.expectf(t, conn.store.mirror_full_writes == 0, "%s re-encoded the file: %s", sql, conn.store.mirror_reason)
	}
	testing.expect(t, conn.store.mirror_index_patches > 10000)
	want := scalar(t, conn.store, "SELECT count(*) || ':' || sum(id) || ':' || sum(n) FROM w").s
	db.embed_close(conn)
	mp_valid(t, path)

	again, again_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(again_err), "reopen: %s", again_err.message) do return
	defer db.embed_close(again)
	testing.expect_value(t, scalar(t, again.store, "SELECT count(*) || ':' || sum(id) || ':' || sum(n) FROM w").s, want)
}

// An interior page of an index that loses its last entry merges with a
// sibling: skipping it put the leaves under it a level above the others, which
// SQLite's integrity_check reports as "Child page depth differs" (the index
// fuzz found it). Range deletes over a three-level index, in an order that
// leaves such a page, keep every leaf at one depth.
@(test)
test_an_index_page_left_without_entries_merges :: proc(t: ^testing.T) {
	path := "_test_mirror_index_merge.db"
	defer remove_db_files(path)
	setup := []string {
		"CREATE TABLE w (id INTEGER PRIMARY KEY, n INTEGER, pad TEXT)",
		"CREATE INDEX w_pad ON w (pad)",
		"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 3000) INSERT INTO w SELECT i, i % 97, 'pppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppp' || i FROM s",
	}
	if !mp_export(t, path, setup) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	for k in 1 ..< 120 {
		low := k * 1237 % 3000
		mp_exec(t, conn, fmt.tprintf("DELETE FROM w WHERE id BETWEEN %d AND %d", low, low + 150))
		mp_valid(t, path)
	}
	testing.expect_value(t, conn.store.mirror_full_writes, 0)
}

// A table whose key declarations imply automatic indexes (a UNIQUE column, a
// UNIQUE pair, a primary key of two columns) is patched too: the file's
// `sqlite_autoindex_T_N` is the engine index the declaration made, and its
// entries are taken out and put in like a named index's. These tables used to
// re-encode the file on every commit ("unsupported table").
@(test)
test_an_automatic_index_is_patched :: proc(t: ^testing.T) {
	path := "_test_mirror_autoindex.db"
	defer remove_db_files(path)
	setup := []string {
		"CREATE TABLE u (id INTEGER PRIMARY KEY, e TEXT UNIQUE, a INTEGER, b TEXT, UNIQUE (a, b))",
		"CREATE TABLE p (x TEXT, y INTEGER, z TEXT, PRIMARY KEY (x, y))",
		"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 800) INSERT INTO u SELECT i, 'e' || i, i % 9, 'b' || i FROM s",
		"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 800) INSERT INTO p SELECT 'x' || (i % 40), i, 'z' FROM s",
	}
	if !mp_export(t, path, setup) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	for sql in ([]string {
		"INSERT INTO u (e, a, b) VALUES ('new', 1, 'nb')",
		"UPDATE u SET e = 'moved' || id WHERE id % 50 = 0",
		"UPDATE u SET a = a + 100 WHERE id < 30",
		"DELETE FROM u WHERE id BETWEEN 200 AND 420",
		"INSERT INTO p VALUES ('aaa', 1, 'first')",
		"UPDATE p SET y = y + 1000 WHERE x = 'x7'",
		"DELETE FROM p WHERE y % 3 = 0",
	}) {
		mp_exec(t, conn, sql)
		mp_valid(t, path)
	}
	testing.expectf(t, conn.store.mirror_full_writes == 0, "re-encoded: %s", conn.store.mirror_reason)
	db.embed_close(conn)

	again, again_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(again_err), "reopen: %s", again_err.message) do return
	defer db.embed_close(again)
	testing.expect_value(t, scalar(t, again.store, "SELECT count(*) || ':' || count(DISTINCT e) FROM u").s, "580:580")
}

// Updates that move rows onto the rowids other updates of the same commit move
// away from: the commit lists them by row, not in the order they ran, so the
// table's tree takes every row that left before any row that came in. Applied
// in the list's order, a row landed on a rowid whose old row then left, and
// took it along.
@(test)
test_rows_that_trade_rowids_in_one_commit_stay :: proc(t: ^testing.T) {
	path := "_test_mirror_rowid_trade.db"
	defer remove_db_files(path)
	setup := []string {
		"CREATE TABLE k (id INTEGER PRIMARY KEY, v TEXT)",
		"CREATE INDEX k_v ON k (v)",
		"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 10) INSERT INTO k SELECT i, 'v' || i FROM s",
	}
	if !mp_export(t, path, setup) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	for sql in ([]string {
		"BEGIN",
		"UPDATE k SET id = 50 WHERE id = 4",
		"UPDATE k SET id = 4 WHERE id = 3",
		"UPDATE k SET id = 3 WHERE id = 2",
		"COMMIT",
	}) {
		mp_exec(t, conn, sql)
	}
	testing.expectf(t, conn.store.mirror_full_writes == 0, "re-encoded: %s", conn.store.mirror_reason)
	db.embed_close(conn)
	mp_valid(t, path)

	again, again_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(again_err), "reopen: %s", again_err.message) do return
	defer db.embed_close(again)
	testing.expect_value(t, scalar(t, again.store, "SELECT group_concat(id || ':' || v) FROM (SELECT id, v FROM k ORDER BY id)").s, "1:v1,3:v2,4:v3,5:v5,6:v6,7:v7,8:v8,9:v9,10:v10,50:v4")
}

// A table's tree grows a level when its root fills, and shrinks back when
// deletes empty it: wide rows past what a root of leaves can point at, then
// most of them deleted in runs. The patcher used to give up on a root that
// overflowed ("pack interior") and on a leaf emptied below the root's children
// ("chain", "drop empty leaf"), and re-encode the file.
@(test)
test_a_table_tree_grows_and_shrinks_in_place :: proc(t: ^testing.T) {
	path := "_test_mirror_table_tree.db"
	defer remove_db_files(path)
	setup := []string {
		"CREATE TABLE w (id INTEGER PRIMARY KEY, pad TEXT)",
		"INSERT INTO w VALUES (1, 'first')",
	}
	if !mp_export(t, path, setup) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	for k in 0 ..< 6 {
		mp_exec(t, conn, fmt.tprintf("WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 4000) INSERT INTO w (pad) SELECT hex(zeroblob(100)) || i FROM s"))
		_ = k
	}
	mp_valid(t, path)
	for k in 1 ..< 60 {
		low := k * 3571 % 24000
		mp_exec(t, conn, fmt.tprintf("DELETE FROM w WHERE id BETWEEN %d AND %d", low, low + 700))
	}
	mp_valid(t, path)
	mp_exec(t, conn, "DELETE FROM w WHERE id > 10")
	mp_valid(t, path)
	testing.expectf(t, conn.store.mirror_full_writes == 0, "re-encoded: %s", conn.store.mirror_reason)
	want := scalar(t, conn.store, "SELECT count(*) || ':' || sum(id) FROM w").s
	db.embed_close(conn)

	again, again_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(again_err), "reopen: %s", again_err.message) do return
	defer db.embed_close(again)
	testing.expect_value(t, scalar(t, again.store, "SELECT count(*) || ':' || sum(id) FROM w").s, want)
}

// A commit that adds thousands of pages to the file takes them one at a time
// from the end of the image, which grew by exactly one page for each: the
// whole file was copied for every page, and a 64-row UPDATE of mptest's spent
// most of a second on it under the write lock (DE-43). Here 3 000 pages
// copied a file of up to 12 MB each time; the image now grows by half again.
@(test)
test_a_commit_that_adds_many_pages_does_not_copy_the_file_for_each :: proc(t: ^testing.T) {
	path := "_test_mirror_many_pages.db"
	defer remove_db_files(path)
	if !mp_export(t, path, []string{"CREATE TABLE g (id INTEGER PRIMARY KEY, b BLOB)"}) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	mp_exec(t, conn, "PRAGMA synchronous=OFF")
	started := time.tick_now()
	mp_exec(t, conn, "WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 3000) INSERT INTO g (b) SELECT zeroblob(3000) FROM s")
	took := time.tick_since(started)
	testing.expectf(t, conn.store.mirror_full_writes == 0, "re-encoded: %s", conn.store.mirror_reason)
	// Seven seconds before the image grew by half, under a second after; the
	// sanitizer's build gets more room.
	limit := 6 * time.Second when .Address in ODIN_SANITIZER_FLAGS else 3 * time.Second
	testing.expectf(t, took < limit, "a commit of 3000 pages took %v", took)
	mp_valid(t, path)
	testing.expect_value(t, scalar(t, conn.store, "SELECT count(*) FROM g").i, i64(3000))
}

// A row whose payload spills onto overflow pages still keeps up to a page of it
// in the leaf: put between small rows that fill the leaf, it needs a page of
// its own, and the leaf splits in three. The split made two pages and gave up
// (the mirror fuzz found it).
@(test)
test_a_wide_row_between_small_ones_splits_its_leaf_in_three :: proc(t: ^testing.T) {
	path := "_test_mirror_wide_row.db"
	defer remove_db_files(path)
	setup := []string {
		"CREATE TABLE r (id INTEGER PRIMARY KEY, body TEXT)",
		"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 30) INSERT INTO r SELECT i, hex(zeroblob(60)) || i FROM s",
	}
	if !mp_export(t, path, setup) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	for sql in ([]string {
		"UPDATE r SET body = hex(zeroblob(6011)) WHERE id = 15",
		"UPDATE r SET body = hex(zeroblob(6013)) WHERE id = 7",
		"INSERT INTO r VALUES (100, hex(zeroblob(6015)))",
	}) {
		mp_exec(t, conn, sql)
		mp_valid(t, path)
	}
	testing.expectf(t, conn.store.mirror_full_writes == 0, "re-encoded: %s", conn.store.mirror_reason)
	db.embed_close(conn)

	again, again_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(again_err), "reopen: %s", again_err.message) do return
	defer db.embed_close(again)
	testing.expect_value(t, scalar(t, again.store, "SELECT count(*) || ':' || sum(length(body)) FROM r").s, "31:39486")
}

// A file with a WITHOUT ROWID table: commits to the other tables patch their
// pages, and only a commit that writes that table re-encodes the file (DE-21).
// The whole file used to be refused, so every commit to it re-encoded it.
@(test)
test_a_without_rowid_table_leaves_the_others_patched :: proc(t: ^testing.T) {
	path := "_test_mirror_without_rowid.db"
	defer remove_db_files(path)
	setup := []string {
		"CREATE TABLE kv (k TEXT PRIMARY KEY, v INTEGER) WITHOUT ROWID",
		"CREATE TABLE r (id INTEGER PRIMARY KEY, v TEXT)",
		"INSERT INTO kv VALUES ('a', 1), ('b', 2)",
		"INSERT INTO r VALUES (1, 'one'), (2, 'two')",
	}
	if !mp_export(t, path, setup) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	mp_exec(t, conn, "INSERT INTO r VALUES (3, 'three')")
	mp_exec(t, conn, "UPDATE r SET v = 'TWO' WHERE id = 2")
	testing.expectf(t, conn.store.mirror_full_writes == 0, "re-encoded: %s", conn.store.mirror_reason)
	mp_exec(t, conn, "INSERT INTO kv VALUES ('c', 3)")
	testing.expect_value(t, conn.store.mirror_full_writes, 1)
	testing.expect_value(t, conn.store.mirror_rewrite_causes["unsupported table"], 1)
	mp_exec(t, conn, "DELETE FROM r WHERE id = 1")
	testing.expect_value(t, conn.store.mirror_full_writes, 1)
	db.embed_close(conn)
	mp_valid(t, path)

	again, again_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(again_err), "reopen: %s", again_err.message) do return
	defer db.embed_close(again)
	testing.expect_value(t, scalar(t, again.store, "SELECT group_concat(id || v) FROM (SELECT * FROM r ORDER BY id)").s, "2TWO,3three")
	testing.expect_value(t, scalar(t, again.store, "SELECT group_concat(k || v) FROM (SELECT * FROM kv ORDER BY k)").s, "a1,b2,c3")
}

// A commit to a .sqlite file truncates its rollback journal when it is done
// instead of deleting it (journal_mode=truncate, as SQLite's pager does in
// that mode), and PRAGMA synchronous=OFF reaches the file: its commits are
// written with no fsync (A4.4, DE-16). An empty journal is not hot: the next
// open does not roll anything back.
@(test)
test_the_mirror_truncates_its_journal_and_hears_synchronous :: proc(t: ^testing.T) {
	path := "_test_mirror_journal_mode.db"
	journal := fmt.tprintf("%s-journal", path)
	defer remove_db_files(path)
	defer remove_db_files(journal)
	if !mp_export(t, path, {"CREATE TABLE j (id INTEGER PRIMARY KEY, v TEXT)", "INSERT INTO j VALUES (1, 'one')"}) do return
	conn, open_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	testing.expect_value(t, scalar(t, conn.store, "PRAGMA journal_mode").s, "truncate")
	mp_exec(t, conn, "INSERT INTO j VALUES (2, 'two')")
	info, stat_err := os.stat(journal, context.temp_allocator)
	testing.expectf(t, stat_err == nil && info.size == 0, "the journal is kept empty: %v", stat_err)
	mp_exec(t, conn, "PRAGMA synchronous = OFF")
	testing.expect(t, conn.store.mirror != nil && conn.store.mirror.sync_off == false)
	mp_exec(t, conn, "INSERT INTO j VALUES (3, 'three')")
	testing.expect(t, conn.store.mirror != nil && conn.store.mirror.sync_off)
	mp_exec(t, conn, "PRAGMA synchronous = FULL")
	mp_exec(t, conn, "INSERT INTO j VALUES (4, 'four')")
	testing.expect(t, conn.store.mirror != nil && !conn.store.mirror.sync_off)
	testing.expect_value(t, conn.store.mirror_full_writes, 0)
	db.embed_close(conn)
	mp_valid(t, path)

	again, again_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(again_err), "reopen: %s", again_err.message) do return
	defer db.embed_close(again)
	testing.expect_value(t, scalar(t, again.store, "SELECT group_concat(v) FROM (SELECT v FROM j ORDER BY id)").s, "one,two,three,four")
}
