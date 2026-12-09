package tests

import "core:testing"

import db "../engine"

// Rows that trade unique keys over the statements of one transaction: each
// statement is valid where it runs, but the commit lists the changes by row,
// so its apply updates them in an order where the first row takes a key the
// second still holds. The apply refused it ("UNIQUE constraint failed") and
// left the database to be reopened; SQLite commits it. Now an update of the
// commit may take the key, and the row it took it from is filed again by its
// own update; one that no update of the commit gives a key back is still the
// violation it would be.

@(private = "file")
kt_exec :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string, loc := #caller_location) -> bool {
	err := db.embed_exec(conn, sql)
	defer db.error_free(&err)
	return testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message, loc = loc)
}

@(private = "file")
kt_rows :: proc(t: ^testing.T, conn: ^db.Embed_Conn, sql: string) -> string {
	return scalar(t, conn.store, sql).s
}

@(test)
test_rows_that_trade_a_rowid_commit :: proc(t: ^testing.T) {
	conn, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	for sql in ([]string {
		"CREATE TABLE k (id INTEGER PRIMARY KEY, v TEXT)",
		"INSERT INTO k VALUES (2, 'v2'), (3, 'v3'), (4, 'v4')",
		"BEGIN",
		"UPDATE k SET id = 50 WHERE id = 4",
		"UPDATE k SET id = 4 WHERE id = 3",
		"UPDATE k SET id = 3 WHERE id = 2",
		"COMMIT",
	}) {
		if !kt_exec(t, conn, sql) do return
	}
	testing.expect_value(t, kt_rows(t, conn, "SELECT group_concat(id || ':' || v) FROM (SELECT id, v FROM k ORDER BY id)"), "3:v2,4:v3,50:v4")
	// The rowid's index answers for each row, and the table takes writes again.
	testing.expect_value(t, kt_rows(t, conn, "SELECT v FROM k WHERE id = 4"), "v3")
	kt_exec(t, conn, "INSERT INTO k VALUES (2, 'again')")
	testing.expect_value(t, kt_rows(t, conn, "SELECT count(*) || ':' || group_concat(id) FROM (SELECT id FROM k ORDER BY id)"), "4:2,3,4,50")
}

@(test)
test_rows_that_swap_a_unique_key_commit :: proc(t: ^testing.T) {
	conn, err := db.embed_open(":memory:", {})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.embed_close(conn)
	for sql in ([]string {
		"CREATE TABLE u (id INTEGER PRIMARY KEY, code TEXT UNIQUE, n INTEGER)",
		"CREATE UNIQUE INDEX u_n ON u (n)",
		"INSERT INTO u VALUES (1, 'a', 10), (2, 'b', 20), (3, 'c', 30)",
		// A full swap through a spare key: a cycle, which no order of the
		// commit's updates applies without taking a key from another row.
		"BEGIN",
		"UPDATE u SET code = 'tmp', n = 0 WHERE id = 1",
		"UPDATE u SET code = 'a', n = 10 WHERE id = 2",
		"UPDATE u SET code = 'b', n = 20 WHERE id = 1",
		"COMMIT",
	}) {
		if !kt_exec(t, conn, sql) do return
	}
	testing.expect_value(t, kt_rows(t, conn, "SELECT group_concat(id || code || n) FROM (SELECT * FROM u ORDER BY id)"), "1b20,2a10,3c30")
	testing.expect_value(t, scalar(t, conn.store, "SELECT id FROM u WHERE code = 'a'").i, 2)
	testing.expect_value(t, scalar(t, conn.store, "SELECT id FROM u WHERE n = 20").i, 1)
	// The keys are each row's own now: repeating one is refused.
	dup := db.embed_exec(conn, "INSERT INTO u VALUES (9, 'b', 99)")
	defer db.error_free(&dup)
	testing.expect(t, !db.error_ok(dup), "a repeated key was accepted")
}

// The same commit read back from the log: replay applies it in the same order,
// and a reopened database holds the traded rows.
@(test)
test_a_key_trade_replays_from_the_log :: proc(t: ^testing.T) {
	path := "_test_key_trade_replay"
	db.remove_tree(path)
	defer db.remove_tree(path)
	{
		conn, err := db.embed_open(path, {persistent = true, create = true, durable = false})
		if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
		for sql in ([]string {
			"CREATE TABLE k (id INTEGER PRIMARY KEY, v TEXT UNIQUE)",
			"INSERT INTO k VALUES (1, 'x'), (2, 'y')",
			"BEGIN",
			"UPDATE k SET v = 'spare' WHERE id = 1",
			"UPDATE k SET v = 'x' WHERE id = 2",
			"UPDATE k SET v = 'y' WHERE id = 1",
			"COMMIT",
		}) {
			if !kt_exec(t, conn, sql) do break
		}
		db.embed_close(conn)
	}
	again, again_err := db.embed_open(path, {persistent = true, create = false, durable = false})
	if !testing.expectf(t, db.error_ok(again_err), "reopen: %s", again_err.message) do return
	defer db.embed_close(again)
	testing.expect_value(t, kt_rows(t, again, "SELECT group_concat(id || v) FROM (SELECT * FROM k ORDER BY id)"), "1y,2x")
	testing.expect_value(t, scalar(t, again.store, "SELECT id FROM k WHERE v = 'x'").i, 2)
}
