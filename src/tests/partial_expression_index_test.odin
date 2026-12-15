package tests

import "core:strings"
import "core:testing"

import db "../engine"

// The planner reads partial and expression indexes (D36, A2.5): a partial
// index when the query's terms imply its WHERE, an expression index for an
// equality with its expression. Each count is SQLite 3.45's, and so is each
// index: `index` is the one SQLite's EXPLAIN QUERY PLAN searches, empty where
// it scans (a scan of a covering index included, which this engine does not
// have).

@(private = "file")
Pe_Case :: struct {
	sql:    string,
	sqlite: i64,
	index:  string,
}

@(private = "file")
PE_CASES := []Pe_Case {
	{"SELECT count(*) FROM t WHERE lower(s) = 'k3'", 37, "t_lower"},
	{"SELECT count(*) FROM t WHERE lower(t.s) = 'k3'", 37, "t_lower"},
	{"SELECT count(*) FROM t WHERE 'k3' = lower(s)", 37, "t_lower"},
	{"SELECT count(*) FROM t WHERE lower(s) = 'K3'", 0, "t_lower"},
	{"SELECT count(*) FROM t WHERE a + flag = 10", 18, "t_sum"},
	{"SELECT count(*) FROM t WHERE a + flag = 10.0", 18, "t_sum"},
	{"SELECT count(*) FROM t WHERE a + flag = '10'", 0, "t_sum"},
	{"SELECT count(*) FROM t WHERE n COLLATE NOCASE = 'k3'", 40, "t_nocase"},
	// BINARY, not the index's NOCASE.
	{"SELECT count(*) FROM t WHERE n = 'k3'", 0, ""},
	{"SELECT count(*) FROM t WHERE a = 5 AND flag = 1", 5, "t_part"},
	{"SELECT count(*) FROM t WHERE flag = 1 AND a = 5", 5, "t_part"},
	// Nothing implies flag = 1: the partial index misses rows.
	{"SELECT count(*) FROM t WHERE a = 5", 19, ""},
	// `s = ...` and `s > ...` imply `s IS NOT NULL`.
	{"SELECT count(*) FROM t WHERE s = 'k3'", 37, "t_nn"},
	{"SELECT count(*) FROM t WHERE s > 'k45'", 333, "t_nn"},
	{"SELECT count(*) FROM t WHERE upper(s) = 'K3'", 37, ""},
	// The constant's COLLATE is the comparison's, not the index's.
	{"SELECT count(*) FROM t WHERE lower(s) = 'k3' COLLATE NOCASE", 37, ""},
	{"SELECT count(*) FROM t WHERE a = 60 AND a > 50 AND flag = 2", 6, "t_big"},
	{"SELECT count(*) FROM t WHERE a = 60 AND flag = 2", 6, ""},
	{"SELECT count(*) FROM t WHERE lower(s) = NULL", 0, "t_lower"},
	{"SELECT count(*) FROM t WHERE a + flag = 10 AND lower(s) = 'k9'", 6, "t_sum"},
	// Ranges and BETWEEN over an expression (DE-05 a).
	{"SELECT count(*) FROM t WHERE lower(s) > 'k45'", 333, "t_lower"},
	{"SELECT count(*) FROM t WHERE lower(s) >= 'k45'", 370, "t_lower"},
	{"SELECT count(*) FROM t WHERE lower(s) < 'k12'", 148, "t_lower"},
	{"SELECT count(*) FROM t WHERE lower(s) <= 'k12'", 185, "t_lower"},
	{"SELECT count(*) FROM t WHERE 'k45' < lower(s)", 333, "t_lower"},
	{"SELECT count(*) FROM t WHERE lower(s) BETWEEN 'k2' AND 'k3'", 443, "t_lower"},
	{"SELECT count(*) FROM t WHERE lower(s) > 'k45' AND lower(s) < 'k48'", 74, "t_lower"},
	{"SELECT count(*) FROM t WHERE a + flag > 95", 94, "t_sum"},
	{"SELECT count(*) FROM t WHERE a + flag < 3", 37, "t_sum"},
	{"SELECT count(*) FROM t WHERE a + flag <= 2.5", 37, "t_sum"},
	{"SELECT count(*) FROM t WHERE a + flag >= 99.5", 18, "t_sum"},
	{"SELECT count(*) FROM t WHERE n COLLATE NOCASE > 'k45'", 360, "t_nocase"},
	{"SELECT count(*) FROM t WHERE n COLLATE NOCASE < 'K12'", 160, "t_nocase"},
	{"SELECT count(*) FROM t WHERE a + flag > 'x'", 0, "t_sum"},
	{"SELECT count(*) FROM t WHERE lower(s) < 5", 0, "t_lower"},
	// An index of two parts that leads with an expression (DE-05 d).
	{"SELECT count(*) FROM t WHERE lower(n) = 'k3'", 40, "t_two"},
	{"SELECT count(*) FROM t WHERE lower(n) = 'k3' AND a = 53", 18, "t_two"},
	{"SELECT count(*) FROM t WHERE lower(n) > 'k45'", 360, "t_two"},
}

@(private = "file")
plan_index_of :: proc(t: ^testing.T, store: ^db.Store, sql: string) -> string {
	explain := strings.concatenate({"EXPLAIN QUERY PLAN ", sql}, context.temp_allocator)
	result := run(t, store, explain)
	defer db.sql_result_destroy(&result)
	for row in result.rows {
		detail := row[3].s
		if cut := strings.index(detail, " USING INDEX "); cut >= 0 && strings.has_prefix(detail, "SEARCH ") {
			return strings.clone(detail[cut + len(" USING INDEX "):], context.temp_allocator)
		}
	}
	return ""
}

@(test)
test_partial_and_expression_indexes_answer_as_sqlite :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER, s TEXT, n TEXT, flag INTEGER)")
	run_done(t, store, "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 2000) INSERT INTO t SELECT i, CASE WHEN i % 17 = 0 THEN NULL ELSE i % 100 END, CASE WHEN i % 13 = 0 THEN NULL ELSE 'k' || (i % 50) END, 'K' || (i % 50), i % 3 FROM r")
	run_done(t, store, "CREATE INDEX t_lower ON t(lower(s))")
	run_done(t, store, "CREATE INDEX t_sum ON t(a + flag)")
	run_done(t, store, "CREATE INDEX t_nocase ON t(n COLLATE NOCASE)")
	run_done(t, store, "CREATE INDEX t_part ON t(a) WHERE flag = 1")
	run_done(t, store, "CREATE INDEX t_nn ON t(s) WHERE s IS NOT NULL")
	run_done(t, store, "CREATE INDEX t_big ON t(a) WHERE a > 50 AND flag = 2")
	run_done(t, store, "CREATE INDEX t_two ON t(lower(n), a)")
	for c, i in PE_CASES {
		got := scalar(t, store, c.sql).i
		testing.expectf(t, got == c.sqlite, "case %d: got %d, SQLite %d: %s", i, got, c.sqlite, c.sql)
		index := plan_index_of(t, store, c.sql)
		testing.expectf(t, index == c.index, "case %d: searched %q, SQLite %q: %s", i, index, c.index, c.sql)
	}
	// A write the transaction has not committed is not in an index yet: the
	// scan answers, with the staged row.
	tx := db.tx_begin_write(store)
	inserted, insert_err := db.sql_execute_in_tx(tx, "INSERT INTO t VALUES (5000, 7, 'k3', 'K3', 1)")
	db.sql_result_destroy(&inserted)
	testing.expect(t, db.error_ok(insert_err))
	counted, count_err := db.sql_execute_in_tx(tx, "SELECT count(*) FROM t WHERE lower(s) = 'k3'")
	testing.expect(t, db.error_ok(count_err) && len(counted.rows) == 1 && counted.rows[0][0].i == 38)
	db.sql_result_destroy(&counted)
	db.error_free(&count_err)
	db.tx_rollback(tx)
	// A row written after the index was made is filed under its expression.
	run_done(t, store, "INSERT INTO t VALUES (5001, 7, 'K3', 'K3', 1)")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM t WHERE lower(s) = 'k3'").i, 38)
	run_done(t, store, "DELETE FROM t WHERE lower(s) = 'k3' AND id > 4000")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM t WHERE lower(s) = 'k3'").i, 37)
}

// An expression's value can be a number of any kind, and each kind files its
// own key: the equality reads the keys of every kind the constant equals.
@(test)
test_expression_index_finds_every_numeric_kind :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE u (id INTEGER PRIMARY KEY, x UBIGINT, f REAL)")
	run_done(t, store, "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 100) INSERT INTO u SELECT i, i % 10, (i % 10) * 1.0 FROM r")
	run_done(t, store, "CREATE INDEX u_x ON u(x * 1)")
	run_done(t, store, "CREATE INDEX u_f ON u(f + 0)")
	CASES :: [?]struct {
		sql:   string,
		count: i64,
		index: string,
	} {
		{"SELECT count(*) FROM u WHERE x * 1 = 7", 10, "u_x"},
		{"SELECT count(*) FROM u WHERE x * 1 = 7.0", 10, "u_x"},
		{"SELECT count(*) FROM u WHERE x * 1 = 7.5", 0, "u_x"},
		{"SELECT count(*) FROM u WHERE f + 0 = 7", 10, "u_f"},
		{"SELECT count(*) FROM u WHERE f + 0 = 7.0", 10, "u_f"},
	}
	for c, i in CASES {
		testing.expectf(t, scalar(t, store, c.sql).i == c.count, "case %d: %s", i, c.sql)
		testing.expectf(t, plan_index_of(t, store, c.sql) == c.index, "case %d plan: %s", i, c.sql)
	}
}

// An ORDER BY reads a partial index when the WHERE implies it, and an
// expression index by its expression; a join probes the inner side through
// either (DE-05 b, c). The rows and SQLite's plans are SQLite 3.45's.
@(test)
test_order_by_and_joins_read_partial_and_expression_indexes :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	run_done(t, store, "CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER, s TEXT, n TEXT, flag INTEGER)")
	run_done(t, store, "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 2000) INSERT INTO t SELECT i, CASE WHEN i % 17 = 0 THEN NULL ELSE i % 100 END, CASE WHEN i % 13 = 0 THEN NULL ELSE 'k' || (i % 50) END, 'K' || (i % 50), i % 3 FROM r")
	run_done(t, store, "CREATE INDEX t_lower ON t(lower(s))")
	run_done(t, store, "CREATE INDEX t_sum ON t(a + flag)")
	run_done(t, store, "CREATE INDEX t_part ON t(a) WHERE flag = 1")
	run_done(t, store, "CREATE INDEX t_upart ON t(upper(s)) WHERE flag = 1")
	run_done(t, store, "CREATE TABLE o (id INTEGER PRIMARY KEY, name TEXT, k INTEGER)")
	run_done(t, store, "INSERT INTO o VALUES (1, 'k3', 1), (2, 'K7', 1), (3, 'zz', 2), (4, 'k45', 1)")
	ids :: proc(t: ^testing.T, store: ^db.Store, sql: string) -> [5]i64 {
		out: [5]i64
		rows := run_temp(t, store, sql)
		for row, i in rows.rows do if i < 5 do out[i] = row[0].i
		return out
	}
	// What the engine's plan says it reads, in its own words.
	plan_has :: proc(t: ^testing.T, store: ^db.Store, sql: string, wanted: string) -> bool {
		result := run_temp(t, store, strings.concatenate({"EXPLAIN ", sql}, context.temp_allocator))
		for row in result.rows do if strings.contains(row[0].s, wanted) do return true
		return false
	}
	ORDERED :: [?]struct {
		sql:   string,
		ids:   [5]i64,
		index: string,
	} {
		{"SELECT id FROM t WHERE flag = 1 ORDER BY a LIMIT 5", {34, 85, 136, 187, 238}, "t_part"},
		{"SELECT id FROM t ORDER BY lower(s) LIMIT 5", {13, 26, 39, 52, 65}, "t_lower"},
		{"SELECT id FROM t ORDER BY a + flag LIMIT 5", {17, 34, 51, 68, 85}, "t_sum"},
		{"SELECT id FROM t WHERE a > 90 ORDER BY a + flag, id LIMIT 5", {291, 591, 891, 1191, 1491}, ""},
		// Nothing implies flag = 1: the partial index would miss rows.
		{"SELECT id FROM t ORDER BY a LIMIT 5", {17, 34, 51, 68, 85}, ""},
	}
	for c, i in ORDERED {
		testing.expectf(t, ids(t, store, c.sql) == c.ids, "ordered case %d: got %v, SQLite %v: %s", i, ids(t, store, c.sql), c.ids, c.sql)
		if len(c.index) > 0 {
			wanted := strings.concatenate({"order by (index ", c.index, ")"}, context.temp_allocator)
			testing.expectf(t, plan_has(t, store, c.sql, wanted), "ordered case %d does not read %s: %s", i, c.index, c.sql)
		}
	}
	// A program's collation orders by its own rule, which the keys do not
	// follow: the statement sorts (SQLite reads the index and calls it).
	testing.expect(t, db.error_ok(db.store_register_collation(store, "by_length", collation_by_length)))
	run_done(t, store, "CREATE INDEX t_len ON t(lower(s) COLLATE by_length)")
	by_length := "SELECT id FROM t WHERE s IS NOT NULL ORDER BY lower(s) COLLATE by_length LIMIT 5 OFFSET 74"
	testing.expectf(t, ids(t, store, by_length) == [5]i64{2, 102, 152, 202, 252}, "by_length: got %v", ids(t, store, by_length))
	testing.expectf(t, plan_has(t, store, by_length, "order by (sort)"), "by_length: the plan reads t_len: %s", by_length)
	JOINED :: [?]struct {
		sql:   string,
		count: i64,
		index: string,
	} {
		{"SELECT count(*) FROM o JOIN t ON lower(t.s) = o.name", 74, "t_lower"},
		{"SELECT count(*) FROM o JOIN t ON t.a + t.flag = o.k + 40", 74, "t_sum"},
		{"SELECT count(*) FROM o JOIN t ON t.a = o.k AND t.flag = 1", 24, "t_part"},
		{"SELECT count(*) FROM o JOIN t ON upper(t.s) = upper(o.name) AND t.flag = 1", 37, "t_upart"},
		{"SELECT count(*) FROM o JOIN t ON upper(t.s) = upper(o.name)", 111, ""},
		// Without flag = 1 the partial index is not the inner side's.
		{"SELECT count(*) FROM o JOIN t ON t.a = o.k", 75, ""},
	}
	for c, i in JOINED {
		testing.expectf(t, scalar(t, store, c.sql).i == c.count, "join case %d: got %d, SQLite %d: %s", i, scalar(t, store, c.sql).i, c.count, c.sql)
		if len(c.index) > 0 {
			wanted := strings.concatenate({"using index ", c.index}, context.temp_allocator)
			testing.expectf(t, plan_has(t, store, c.sql, wanted), "join case %d does not probe %s: %s", i, c.index, c.sql)
		}
	}
	// The comparison gives the expression the outer column's affinity: a
	// numeric one makes the text ' 1' and '1.0' the number 1, a text one makes
	// the number 1 the text '1' (and not '1.0').
	run_done(t, store, "CREATE TABLE p (id INTEGER PRIMARY KEY, s TEXT, a INTEGER)")
	run_done(t, store, "INSERT INTO p VALUES (1, ' 1', 1), (2, '2 ', 2), (3, 'x', 3), (4, '1.0', 1), (5, ' 1 ', 7)")
	run_done(t, store, "CREATE INDEX p_trim ON p(trim(s))")
	run_done(t, store, "CREATE INDEX p_plus ON p(a + 0)")
	run_done(t, store, "CREATE TABLE q (k INTEGER)")
	run_done(t, store, "INSERT INTO q VALUES (1), (2), (3)")
	run_done(t, store, "CREATE TABLE r (v TEXT)")
	run_done(t, store, "INSERT INTO r VALUES ('1'), ('2'), ('x'), ('1.0')")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM q JOIN p ON trim(p.s) = q.k").i, i64(4))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM r JOIN p ON p.a + 0 = r.v").i, i64(3))
	// A range over a text column's COLLATE compares the number 3 as the text
	// '3': the scan reads the keys below that text too.
	run_done(t, store, "CREATE INDEX p_nc ON p(s COLLATE NOCASE)")
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM p WHERE s COLLATE NOCASE < 3").i, i64(4))
	testing.expect_value(t, scalar(t, store, "SELECT count(*) FROM p WHERE s COLLATE NOCASE BETWEEN 1 AND 3").i, i64(2))
	// An unsigned column's numbers are filed apart from the signed ones, so
	// an index over an expression of it does not order the rows: the
	// statement sorts.
	run_done(t, store, "CREATE TABLE w (id INTEGER PRIMARY KEY, u UINTEGER, a INTEGER)")
	run_done(t, store, "INSERT INTO w VALUES (1, 5, NULL), (2, NULL, 10), (3, 7, NULL), (4, NULL, 1)")
	run_done(t, store, "CREATE INDEX w_c ON w(coalesce(u, a))")
	unsigned := "SELECT id FROM w ORDER BY coalesce(u, a) LIMIT 5"
	testing.expectf(t, plan_has(t, store, unsigned, "order by (sort)"), "unsigned: the plan reads w_c: %s", unsigned)
}
