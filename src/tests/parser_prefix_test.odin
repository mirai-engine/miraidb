package tests

import "core:strings"
import "core:testing"

import db "../engine"

// Every prefix of a statement parses to a tree or to an error, never to a
// crash (AUDIT-14 S-1: `SELECT 1 GROUP` read an expression that was not
// there). The corpus touches each clause the parser knows; a statement cut
// anywhere leaves a clause waiting for what never comes.
@(private = "file")
PREFIX_CORPUS := []string {
	"SELECT a, b AS c, count(*) FROM t AS x LEFT JOIN u ON x.id = u.id WHERE a > 1 AND b IN (1, 2) GROUP BY a, b HAVING count(*) > 1 ORDER BY 1 DESC NULLS LAST LIMIT 10 OFFSET 2",
	"SELECT g, sum(v) FROM w GROUP BY ROLLUP (g, h), CUBE (a), GROUPING SETS ((a, b), (), c)",
	"SELECT sum(v) OVER (PARTITION BY g ORDER BY id ROWS BETWEEN 1 PRECEDING AND CURRENT ROW EXCLUDE GROUP), rank() OVER win FROM w WINDOW win AS (ORDER BY v)",
	"SELECT nth_value(v, 2) OVER (ORDER BY v RANGE BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE CURRENT ROW) FROM w",
	"WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 5), s AS MATERIALIZED (SELECT 2) SELECT * FROM r, s",
	"SELECT CASE WHEN a = 1 THEN 'x' WHEN a IS NULL THEN 'y' ELSE CAST(a AS TEXT) END, coalesce(b, 0) FROM t",
	"SELECT a FROM t WHERE EXISTS (SELECT 1 FROM u WHERE u.a = t.a) AND b NOT BETWEEN 1 AND 3 AND c LIKE 'a%' ESCAPE '\\' AND d GLOB '*x'",
	"SELECT (SELECT max(a) FROM t), a COLLATE NOCASE, -a, NOT a, ~a, a || 'x', a -> '$.k', a ->> '$.k' FROM t",
	"SELECT * FROM t1 NATURAL JOIN t2 CROSS JOIN t3 JOIN t4 USING (a, b) RIGHT JOIN t5 ON 1 FULL OUTER JOIN t6 ON 1",
	"SELECT a FROM t UNION SELECT b FROM u INTERSECT SELECT c FROM v EXCEPT SELECT d FROM w ORDER BY 1",
	"VALUES (1, 'a'), (2, 'b')",
	"INSERT INTO t (a, b) VALUES (1, 2), (3, 4) ON CONFLICT (a) DO UPDATE SET b = excluded.b WHERE b > 0 RETURNING a, b",
	"INSERT OR REPLACE INTO t SELECT * FROM u WHERE 1 ON CONFLICT DO NOTHING",
	"INSERT INTO t DEFAULT VALUES",
	"UPDATE OR IGNORE t SET a = a + 1, b = (SELECT 1) FROM u WHERE t.id = u.id RETURNING *",
	"DELETE FROM t WHERE a IN (SELECT a FROM u) RETURNING a",
	"CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY AUTOINCREMENT, a TEXT NOT NULL DEFAULT 'x' COLLATE NOCASE UNIQUE CHECK (length(a) > 0), b REAL GENERATED ALWAYS AS (id * 2) STORED, c INTEGER REFERENCES u (id) ON DELETE CASCADE, UNIQUE (a, b), FOREIGN KEY (c) REFERENCES u (id)) WITHOUT ROWID, STRICT",
	"CREATE UNIQUE INDEX IF NOT EXISTS i ON t (a DESC, lower(b)) WHERE a > 0",
	"CREATE TRIGGER IF NOT EXISTS tr BEFORE UPDATE OF a ON t FOR EACH ROW WHEN NEW.a > 1 BEGIN INSERT INTO log VALUES (OLD.a); SELECT RAISE(ABORT, 'no'); END",
	"CREATE VIEW v (x, y) AS SELECT a, b FROM t",
	"CREATE VIRTUAL TABLE f USING fts5 (body, tokenize = 'porter')",
	"ALTER TABLE t ADD COLUMN d TEXT DEFAULT 'z'",
	"ALTER TABLE t RENAME COLUMN a TO aa",
	"DROP TABLE IF EXISTS t",
	"BEGIN IMMEDIATE",
	"SAVEPOINT s",
	"RELEASE SAVEPOINT s",
	"ROLLBACK TO SAVEPOINT s",
	"PRAGMA table_info(t)",
	"PRAGMA journal_mode = WAL",
	"ATTACH DATABASE 'x.db' AS x",
	"EXPLAIN QUERY PLAN SELECT * FROM t WHERE a = ?1 AND b = :name AND c = @v AND d = $w",
	"SELECT json_extract(a, '$.b[0]'), printf('%5.2f', b), x'0aff', 1e10, 0x1F, 'it''s' FROM t",
	"CREATE POLICY p ON t USING (owner = current_identity())",
	"GRANT insert ON t TO r",
}

@(test)
test_every_prefix_of_a_statement_parses_or_fails :: proc(t: ^testing.T) {
	for statement in PREFIX_CORPUS {
		for end in 0 ..= len(statement) {
			query, err := db.sql_parse(statement[:end])
			db.query_destroy(&query)
			db.error_free(&err)
		}
	}
	testing.expect(t, true)
}

// A statement with a token left over names that token in its error. The query's
// arena held a string literal's text and was emptied before the message was
// written, so `SELECT INTERVAL '1 day'` (before typed literals) was refused
// with five NUL bytes for a token.
@(test)
test_a_leftover_string_token_is_named_in_the_error :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, err.kind == .None, "open: %s", err.message) do return
	defer db.store_close(store)
	refused := run_error(t, store, "DROP TABLE IF EXISTS t '1 day'")
	testing.expectf(t, strings.contains(refused.message, `"1 day"`), "the error names the literal: %s", refused.message)
}
