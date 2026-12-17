#!/usr/bin/env python3
"""The SQLite face against SQLite: the same statements, the same answers.

`differential.py` compares the native format with SQLite, where this engine
keeps some answers of its own on purpose. A database opened from a SQLite file
answers with SQLite's rules instead, and this gate holds it to them: each block
of `BLOCKS` runs on a fresh file through Python's sqlite3 module twice, once
linked against SQLite and once against the facade (both staged as
`python_sqlite3.py` stages a library). The SQLite is the release the facade
answers as, built from its source tree (`reference_library`), not the older
one Python ships (DE-106). Every statement opens the file again, so what
the facade wrote is what the next statement reads.

Each statement must give the same rows, with the same types, or be refused by
both. The blocks are the wrong answers AUDIT-14 §5 found, kept so they stay
fixed.

A statement that starts with `@sqlite ` runs on SQLite on both sides: on the
facade side it is SQLite writing the file the facade reads next, or reading
what the facade wrote (DE-112, the generated columns of a file). One that
starts with `@names ` answers its result's column names before its rows, and
one that starts with `@message ` is refused with SQLite's own message.

Usage:
    python scripts/sqlite_face.py [path/to/sqlite3_miraidb.dll]
"""

from __future__ import annotations

import json
import math
import os
import subprocess
import sys
import tempfile

from python_sqlite3 import reference_library, stage

BLOCKS: list[list[str]] = [
    # What already answered as SQLite does when the gate came: each storage
    # class through each affinity, read after a reopen.
    [
        "CREATE TABLE t(i INTEGER, r REAL, s TEXT, b BLOB, n)",
        "INSERT INTO t VALUES (1, 2.5, 'x', x'00ff', NULL)",
        "INSERT INTO t VALUES ('7', '3', 4, 'y', 1.5)",
        "SELECT typeof(i), i, typeof(r), r, typeof(s), s, typeof(b), hex(b), typeof(n), n FROM t ORDER BY rowid",
        "SELECT count(*), sum(i), total(r), group_concat(s) FROM t",
    ],
    # Hexadecimal literals (S-5).
    [
        "SELECT 0xff, 0x10 + 1, char(0x41), -0x1, 0xffffffffffffffff, 0X7FFFFFFFFFFFFFFF",
        "SELECT 0x1ffffffffffffffff",
    ],
    # An integer past 64 bits is a real (S-4).
    [
        "SELECT 9223372036854775808, typeof(9223372036854775808), -9223372036854775808, typeof(-9223372036854775808)",
        "SELECT 100000000000000000000 / 3, 18446744073709551616, -18446744073709551616",
        "SELECT CAST('9223372036854775808' AS NUMERIC), CAST('9223372036854775808' AS INTEGER), CAST('-9223372036854775809' AS INTEGER)",
    ],
    # Arithmetic reads a text as the number it starts with, a real when it is
    # written as one (S-6).
    [
        "SELECT '5.0' / 2, 1 + '1.5', '10.0' + 0, typeof('10.0' + 0), '1e3' * 1, ' 7 ' * 2, '12abc' + 0, x'3132' + 1",
        "SELECT +'3', typeof(+'3'), -'3', -'2.5', -'abc', -x'35'",
    ],
    # A reopen reads each column with the affinity and the collation it was
    # declared with, and loads what SQLite stored as it is (S-3, S-4).
    [
        "CREATE TABLE a(i INTEGER, n NUMERIC, r REAL, t TEXT)",
        "INSERT INTO a VALUES ('9223372036854775808', '9223372036854775808', '9223372036854775808', '9223372036854775808')",
        "INSERT INTO a VALUES (9223372036854775808, '1e400', '-1e400', 1)",
        "INSERT INTO a VALUES ('10.0', '10.0', '10', '10.0')",
        "SELECT typeof(i), i, typeof(n), n, typeof(r), r, t, t + 0, t * 1 FROM a ORDER BY rowid",
    ],
    [
        "CREATE TABLE ro(id INTEGER PRIMARY KEY, b TEXT COLLATE NOCASE, r TEXT COLLATE RTRIM)",
        "CREATE INDEX ro_b ON ro(b)",
        "INSERT INTO ro(b, r) VALUES ('Abc', 'x  ')",
        "SELECT id FROM ro WHERE b = 'ABC'",
        "SELECT id FROM ro WHERE r = 'x'",
        "SELECT b FROM ro ORDER BY b = 'aBC' DESC",
        "PRAGMA integrity_check",
    ],
    # IN and BETWEEN are the comparisons they stand for: NULL IN () is false,
    # a NULL bound leaves BETWEEN to its other comparison, and the left
    # operand's affinity (and a subquery column's) applies (S-7, S-9).
    [
        "SELECT NULL IN (), NULL NOT IN (), 3 BETWEEN NULL AND 2, 1 NOT BETWEEN NULL AND 0, NULL IN (SELECT 1 WHERE 0), NULL IN (1), 2 BETWEEN 1 AND NULL",
        "CREATE TABLE a(i INTEGER, t TEXT, u)",
        "INSERT INTO a VALUES (10, '10', '10')",
        "SELECT count(*) FROM a WHERE i IN ('10')",
        "SELECT count(*) FROM a WHERE t IN (10)",
        "SELECT count(*) FROM a WHERE i BETWEEN '9' AND '11'",
        "SELECT count(*) FROM a WHERE i IN (SELECT '10')",
        "SELECT count(*) FROM a WHERE u IN (10)",
        "SELECT count(*) FROM a WHERE u IN (SELECT i FROM a)",
        "SELECT count(*) FROM a WHERE t BETWEEN 9 AND 11",
        "CREATE TABLE s(b TEXT)",
        "INSERT INTO s VALUES (''), ('1'), ('2.5')",
        "SELECT count(*) FROM s WHERE b IN (NULL, 1, 2.5, '')",
        "SELECT count(*) FROM s WHERE b IN (1, 2.5)",
        "SELECT count(*) FROM s WHERE b BETWEEN 1 AND 1",
        "CREATE TABLE ix(id INTEGER PRIMARY KEY, d)",
        "CREATE TABLE iy(id INTEGER PRIMARY KEY, a INTEGER, c REAL)",
        "INSERT INTO ix VALUES (1, 1), (2, '1'), (3, 1.0), (4, '2.0')",
        "INSERT INTO iy VALUES (1, 1, 2.0)",
        "SELECT ix.id FROM ix WHERE d IN (SELECT a FROM iy) ORDER BY 1",
        "SELECT ix.id FROM ix WHERE d IN (SELECT iy.a FROM iy AS iy) ORDER BY 1",
    ],
    # CAST(x AS type) has the affinity of a column of that type.
    [
        "SELECT 5 > CAST('4' AS TEXT), CAST('10' AS INTEGER) = '10', CAST(3 AS TEXT) = 3, CAST(1 AS BLOB) = 1, CAST('4' AS TEXT) < 5",
    ],
    # The rowid of the row an outer join makes up is NULL.
    [
        "CREATE TABLE a(v)",
        "CREATE TABLE b(v)",
        "CREATE TABLE c(id INTEGER PRIMARY KEY, v)",
        "INSERT INTO a VALUES (1)",
        "SELECT b.rowid, b.rowid IS NULL, c.rowid, c.id, c.oid FROM a LEFT JOIN b ON 0 LEFT JOIN c ON 0",
        "SELECT count(*) FROM a LEFT JOIN b ON 0 WHERE b.rowid IS NULL",
    ],
    # A join keeps the same rows with an index as without: a column without a
    # type has BLOB's affinity, which a TEXT column does not convert, and an
    # index is probed only where its key finds every row (S-8).
    [
        "CREATE TABLE x(d)",
        "CREATE TABLE y(a INTEGER, e TEXT)",
        "INSERT INTO x VALUES ('1'), (1)",
        "INSERT INTO y VALUES (1, '1')",
        "SELECT x.rowid FROM x JOIN y ON x.d = y.a ORDER BY 1",
        "SELECT x.rowid FROM x JOIN y ON y.e = x.d ORDER BY 1",
        "CREATE INDEX y_a ON y(a)",
        "CREATE INDEX y_e ON y(e)",
        "SELECT x.rowid FROM x JOIN y ON x.d = y.a ORDER BY 1",
        "SELECT x.rowid FROM x JOIN y ON y.e = x.d ORDER BY 1",
    ],
    [
        "CREATE TABLE x(b TEXT)",
        "CREATE TABLE y(c REAL)",
        "INSERT INTO x VALUES ('2'), ('2.0'), ('a')",
        "INSERT INTO y VALUES (2.0)",
        "SELECT x.rowid, y.rowid FROM x JOIN y ON x.b = y.c ORDER BY 1",
        "SELECT x.rowid, y.rowid FROM x LEFT JOIN y ON x.b = y.c ORDER BY 1",
        "CREATE INDEX x_b ON x(b)",
        "CREATE INDEX y_c ON y(c)",
        "SELECT x.rowid, y.rowid FROM x JOIN y ON x.b = y.c ORDER BY 1",
        "SELECT x.rowid, y.rowid FROM x LEFT JOIN y ON x.b = y.c ORDER BY 1",
        "SELECT y.rowid, x.rowid FROM y LEFT JOIN x ON x.b = y.c ORDER BY 1, 2",
        "SELECT count(*) FROM x WHERE b IN (SELECT c FROM y)",
    ],
    [
        "CREATE TABLE ix(id INTEGER PRIMARY KEY, d)",
        "CREATE TABLE iy(id INTEGER PRIMARY KEY, a INTEGER)",
        "INSERT INTO ix VALUES (1, 1), (2, '1'), (3, 1.0)",
        "INSERT INTO iy VALUES (1, 1)",
        "SELECT ix.id FROM ix JOIN iy ON ix.d = iy.a ORDER BY 1",
        "CREATE INDEX ix_d ON ix(d)",
        "SELECT ix.id FROM ix JOIN iy ON ix.d = iy.a ORDER BY 1",
        "SELECT ix.id FROM ix WHERE d = 1 ORDER BY 1",
        "SELECT ix.id FROM ix WHERE d IN (SELECT a FROM iy) ORDER BY 1",
    ],
    # GROUP BY n groups by the n-th column, as ORDER BY n sorts by it (S-10).
    [
        "CREATE TABLE w(id INTEGER PRIMARY KEY, g TEXT, v INTEGER)",
        "INSERT INTO w(g, v) VALUES ('a', 1), ('a', 2), ('b', 2), ('b', 3), ('b', NULL)",
        "SELECT v, count(*) FROM w GROUP BY 1 ORDER BY 1",
        "SELECT g, count(*) FROM w GROUP BY 1 ORDER BY 1",
        "SELECT v % 2, count(*) FROM w GROUP BY 1 ORDER BY 1",
        "SELECT g, count(*) FROM w GROUP BY 1 HAVING count(*) > 2",
        "SELECT * FROM w GROUP BY 2 ORDER BY 2",
        "SELECT g, sum(v) FROM w GROUP BY 1, 2",
        "SELECT g FROM w GROUP BY sum(v)",
        "SELECT g FROM w GROUP BY 3",
        "SELECT * FROM w GROUP BY 4",
    ],
    # The math functions answer NULL where there is no number, mod is the real
    # remainder, and iif and IS TRUE read truth as SQLite does (AUDIT-16
    # SQL-4, SQL-5, SQL-18).
    [
        "SELECT sqrt(-1), mod(5, 0), mod(5.5, 2), mod(-7, 3), typeof(mod(7, 3)), mod('7', '3'), power(-8, 0.5), pow(0, -1), acos(2), asin(-2), ln(0), log(-1)",
        "SELECT iif('0', 'yes', 'no'), iif('1x', 'yes', 'no'), 5 IS TRUE, 'abc' IS FALSE, NULL IS NOT TRUE",
    ],
    # round as SQLite rounds (S-11).
    [
        "SELECT round(1234.5678, -2), round(9.95, 1), round(2.5), round(-2.5), round(0.125, 2), round(1.005, 2), round('2.5'), round(5, 1), typeof(round(5)), round(1e300, 2), round(3.14159, 40), round(2.675, 2), round(-0.4)",
    ],
    # ntile's buckets and nth_value's default frame (S-12).
    [
        "CREATE TABLE w(id INTEGER PRIMARY KEY, g TEXT, v INTEGER)",
        "INSERT INTO w(g, v) VALUES ('a', 1), ('a', 2), ('b', 2), ('b', 3), ('b', NULL)",
        "SELECT id, ntile(4) OVER (PARTITION BY g ORDER BY id) FROM w ORDER BY id",
        "SELECT id, ntile(2) OVER (ORDER BY id) FROM w ORDER BY id",
        "SELECT id, ntile(3) OVER (ORDER BY id) FROM w ORDER BY id",
        "SELECT id, ntile(7) OVER () FROM w ORDER BY id",
        "SELECT id, nth_value(v, 2) OVER (PARTITION BY g ORDER BY id) FROM w ORDER BY id",
        "SELECT id, nth_value(v, 2) OVER (ORDER BY id) FROM w ORDER BY id",
        "SELECT id, nth_value(v, 2) OVER (ORDER BY v) FROM w ORDER BY id",
        "SELECT id, nth_value(v, 2) OVER (PARTITION BY g) FROM w ORDER BY id",
    ],
    # UNION, EXCEPT and INTERSECT take two rows as one by each column's
    # collation, the leftmost term's (S-13).
    [
        "CREATE TABLE c(n TEXT COLLATE NOCASE, b TEXT)",
        "INSERT INTO c VALUES ('ABC', 'ABC'), ('a', 'a'), ('[', '[')",
        "SELECT n FROM c UNION SELECT 'abc' ORDER BY 1",
        "SELECT n FROM c UNION SELECT 'abc'",
        "SELECT n FROM c EXCEPT SELECT 'abc'",
        "SELECT 'x' COLLATE NOCASE EXCEPT SELECT 'X'",
        "SELECT 'abc' UNION SELECT n FROM c",
        "SELECT n FROM c INTERSECT SELECT 'abc'",
        "SELECT b FROM c UNION SELECT 'abc' ORDER BY 1",
    ],
    # A derived table, a CTE and a view keep their columns' collations.
    [
        "CREATE TABLE ro(b TEXT COLLATE NOCASE)",
        "INSERT INTO ro VALUES ('Abc')",
        "CREATE VIEW v AS SELECT b FROM ro",
        "SELECT count(DISTINCT b) FROM (SELECT b FROM ro UNION ALL SELECT 'ABC')",
        "SELECT b FROM (SELECT b FROM ro) WHERE b = 'abc'",
        "SELECT DISTINCT b FROM (SELECT b FROM ro UNION ALL SELECT 'ABC')",
        "SELECT b FROM v WHERE b = 'ABC'",
        "WITH c AS (SELECT b FROM ro) SELECT b FROM c WHERE b = 'aBc'",
    ],
    # The grammar the migrators write (DE-80): an upsert's DO UPDATE ... WHERE
    # and an INSERT ... SELECT with ON CONFLICT, DEFAULT VALUES, a negative
    # slot after ->>, joins in parentheses, and foreign keys that SET NULL or
    # SET DEFAULT (DE-82), declared and listed.
    [
        "CREATE TABLE up(k INTEGER PRIMARY KEY, v INT, n INT DEFAULT 0)",
        "INSERT INTO up VALUES (1, 10, 0)",
        "INSERT INTO up VALUES (1, 20, 0) ON CONFLICT (k) DO UPDATE SET v = excluded.v, n = n + 1 WHERE excluded.v > v",
        "INSERT INTO up VALUES (1, 5, 0) ON CONFLICT (k) DO UPDATE SET v = excluded.v, n = n + 1 WHERE excluded.v > v",
        "SELECT k, v, n FROM up",
        "INSERT INTO up SELECT 1, 30, 0 WHERE true ON CONFLICT (k) DO UPDATE SET v = excluded.v",
        "INSERT INTO up SELECT 2, 40, 0 WHERE true ON CONFLICT DO NOTHING",
        "SELECT k, v, n FROM up ORDER BY k",
        "CREATE TABLE dv(a INTEGER PRIMARY KEY, b TEXT DEFAULT 'x', c INT DEFAULT 7)",
        "INSERT INTO dv DEFAULT VALUES",
        "INSERT INTO dv DEFAULT VALUES",
        "SELECT a, b, c FROM dv ORDER BY a",
        "SELECT '[1,2,3]' ->> -1, '[1,2,3]' -> -2, '{\"a\":[4,5]}' -> '$.a' ->> -1, '[1,2,3]' ->> -4",
        "CREATE TABLE ja(x INT)",
        "CREATE TABLE jb(x INT, y INT)",
        "CREATE TABLE jc(y INT, z INT)",
        "INSERT INTO ja VALUES (1), (2)",
        "INSERT INTO jb VALUES (1, 10), (2, 20)",
        "INSERT INTO jc VALUES (10, 100)",
        "SELECT ja.x, jc.z FROM (ja JOIN jb ON ja.x = jb.x) JOIN jc ON jc.y = jb.y",
        "SELECT ja.x FROM ja JOIN (jb JOIN jc ON jb.y = jc.y) ON ja.x = jb.x",
        "SELECT count(*) FROM ((ja JOIN jb ON ja.x = jb.x))",
        "SELECT count(*) FROM ((SELECT x FROM ja))",
        "CREATE TABLE par(id INTEGER PRIMARY KEY)",
        "CREATE TABLE kid(p INT REFERENCES par(id) ON DELETE SET NULL ON UPDATE SET DEFAULT, q INT REFERENCES par(id) ON DELETE NO ACTION)",
        "SELECT id, seq, \"table\", \"from\", \"to\", on_update, on_delete, \"match\" FROM pragma_foreign_key_list('kid') ORDER BY id",
        "SELECT sql FROM sqlite_master WHERE name = 'kid'",
    ],
    # The rest of DE-80: several ON CONFLICT clauses, tried in order; EXCLUDE
    # in a window frame; a negative LIMIT or OFFSET; WITH inside a subquery;
    # a group of joins after a LEFT JOIN.
    [
        "CREATE TABLE mu(a INTEGER PRIMARY KEY, b TEXT UNIQUE, n INT)",
        "INSERT INTO mu VALUES (1, 'x', 0), (2, 'y', 0)",
        "INSERT INTO mu VALUES (1, 'z', 5), (3, 'y', 7), (4, 'w', 9) ON CONFLICT(a) DO UPDATE SET n = n + 100 ON CONFLICT(b) DO UPDATE SET n = n + 1000 ON CONFLICT DO NOTHING",
        "SELECT a, b, n FROM mu ORDER BY a",
        "INSERT INTO mu VALUES (1, 'y', 5) ON CONFLICT(b) DO UPDATE SET n = n + 1 ON CONFLICT(a) DO UPDATE SET n = n + 2",
        "SELECT a, b, n FROM mu ORDER BY a",
        "INSERT INTO mu VALUES (9, 'y', 5) ON CONFLICT(a) DO NOTHING",
        "INSERT INTO mu VALUES (9, 'y', 5) ON CONFLICT DO NOTHING ON CONFLICT(a) DO NOTHING",
        "CREATE TABLE wx(x INT)",
        "INSERT INTO wx VALUES (1), (2), (2), (3)",
        "SELECT x, sum(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW), sum(x) OVER (ORDER BY x RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW EXCLUDE GROUP) FROM wx",
        "SELECT x, sum(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE TIES), count(*) OVER (ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE NO OTHERS) FROM wx",
        "SELECT x, first_value(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW), count(*) OVER (ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE GROUP) FROM wx",
        "SELECT x FROM wx LIMIT -1",
        "SELECT x FROM wx LIMIT -5 OFFSET 1",
        "SELECT x FROM wx LIMIT 1 OFFSET -3",
        "SELECT * FROM (WITH w AS (SELECT 5 AS q) SELECT q FROM w)",
        "SELECT (WITH c AS (SELECT max(x) AS m FROM wx) SELECT m FROM c), x FROM wx WHERE x IN (WITH d AS (SELECT 2) SELECT * FROM d)",
        "WITH w AS (SELECT 1 AS a) SELECT * FROM (WITH w AS (SELECT 2 AS a) SELECT a FROM w), w",
        "INSERT INTO wx SELECT i FROM (WITH RECURSIVE n(i) AS (SELECT 10 UNION ALL SELECT i + 1 FROM n WHERE i < 12) SELECT i FROM n)",
        "SELECT count(*), sum(x) FROM wx",
        "CREATE TABLE gp(id INT, k INT)",
        "CREATE TABLE gq(id INT, k INT)",
        "CREATE TABLE gr(id INT, k INT)",
        "INSERT INTO gp VALUES (1, 1), (2, 2), (3, 3), (4, 1)",
        "INSERT INTO gq VALUES (1, 1), (2, 3), (5, 1)",
        "INSERT INTO gr VALUES (1, 1), (3, 3), (4, 1)",
        "SELECT gp.id, gq.id, gr.id FROM gp LEFT JOIN (gq JOIN gr ON gq.k = gr.k) ON gp.k = gq.k ORDER BY 1, 2, 3",
        "SELECT gp.id, gq.id, gr.id FROM gp LEFT JOIN (gq JOIN gr ON gq.k = gr.k AND gr.id > 1) ON gp.k = gq.k AND gq.id < 5",
        "SELECT gp.id, gq.id, gr.id FROM gp LEFT JOIN (gq JOIN gr ON gq.k = gr.k) ON gp.k = gq.k WHERE gr.id IS NULL",
    ],
    # dflt_value is the DEFAULT as written: a string with its quotes, an
    # expression without its parentheses, a keyword as spelled (DE-96).
    [
        "CREATE TABLE dv(a TEXT DEFAULT 'it''s', b INT DEFAULT 5, c INT DEFAULT (1 + 2), d TEXT DEFAULT CURRENT_TIMESTAMP, e REAL DEFAULT -1.5, f BLOB DEFAULT x'ab', g DEFAULT NULL, h DEFAULT +7, i DEFAULT TRUE, j TEXT DEFAULT '', k TEXT NOT NULL DEFAULT 'x' CHECK (k <> 'DEFAULT 9'), l INT DEFAULT(4), m TEXT CHECK (m <> 'a') DEFAULT 'z', n INT DEFAULT - 2)",
        "SELECT name, dflt_value FROM pragma_table_info('dv') ORDER BY cid",
    ],
    # ADD COLUMN reads a signed number as the literal it is.
    [
        "CREATE TABLE ac(a)",
        "INSERT INTO ac VALUES (1)",
        "ALTER TABLE ac ADD COLUMN b INT DEFAULT -3",
        "ALTER TABLE ac ADD COLUMN c REAL DEFAULT +2.5",
        "ALTER TABLE ac ADD COLUMN d INT DEFAULT (-4)",
        "ALTER TABLE ac ADD COLUMN e INT DEFAULT - 5",
        "SELECT * FROM ac",
        "SELECT name, dflt_value FROM pragma_table_info('ac') ORDER BY cid",
    ],
    # Tuning pragmas keep what a connection sets, as SQLite does (DE-87).
    # Each statement runs on a connection of its own here: the reads see the
    # defaults and the sets answer what they set;
    # test_tuning_pragmas_keep_what_a_connection_sets reads them back.
    [
        "PRAGMA cache_size",
        "PRAGMA cache_size = -4000",
        "PRAGMA mmap_size",
        "PRAGMA mmap_size = 1048576",
        "PRAGMA temp_store",
        "PRAGMA temp_store = MEMORY",
        "PRAGMA journal_size_limit",
        "PRAGMA journal_size_limit = 1000",
        "PRAGMA journal_size_limit = -5",
        "PRAGMA wal_autocheckpoint",
        "PRAGMA wal_autocheckpoint = 500",
    ],
    # PRAGMA busy_timeout is the connection's wait (DE-86). Each statement
    # runs on a connection of its own here, which Python opens with 5000 ms.
    [
        "PRAGMA busy_timeout = 250",
        "PRAGMA busy_timeout",
    ],
    # NOCASE lowers ASCII letters only, in comparisons, keys, sorting and
    # grouping, as SQLite does (DE-44).
    [
        "CREATE TABLE u(n TEXT COLLATE NOCASE UNIQUE)",
        "INSERT INTO u VALUES ('É'), ('é'), ('Ä'), ('a'), ('B'), ('z')",
        "SELECT 'É' = 'é' COLLATE NOCASE, 'A' = 'a' COLLATE NOCASE, 'ÄB' = 'Äb' COLLATE NOCASE",
        "SELECT n FROM u ORDER BY n",
        "SELECT n FROM u WHERE n = 'É'",
        "SELECT count(*) FROM u WHERE n > 'Z'",
        "SELECT count(DISTINCT n COLLATE NOCASE) FROM (SELECT 'É' AS n UNION ALL SELECT 'é')",
        "SELECT n COLLATE NOCASE, count(*) FROM (SELECT n FROM u UNION ALL SELECT 'É') GROUP BY 1 ORDER BY 1",
    ],
    # lower(), upper() and LIKE fold ASCII letters only, as SQLite without ICU
    # does; the native format folds Unicode, as PostgreSQL does (DE-78).
    [
        "SELECT lower('ÉA'), upper('éa'), lower('ÄÖÜ ß'), upper('straße'), lower(char(916, 65)), upper(char(948, 97))",
        "SELECT 'É' LIKE 'é', 'é' LIKE 'É', 'A' LIKE 'a', 'ÉA' LIKE 'éa', 'éA' LIKE 'é_', 'ÄB' LIKE 'Äb%', 'x' || char(916) LIKE 'X' || char(948)",
        "SELECT like('é', 'É'), like('a', 'A'), like('%É%', 'xéx'), like('%é%', 'xéx')",
        "CREATE TABLE f(n TEXT, low TEXT AS (lower(n)), CHECK (upper(n) <> 'ÉCOLE'))",
        "CREATE INDEX f_lower ON f(lower(n))",
        "CREATE TABLE g(n TEXT)",
        "CREATE TRIGGER f_copy AFTER INSERT ON f BEGIN INSERT INTO g VALUES (upper(NEW.n)); END",
        "INSERT INTO f(n) VALUES ('École'), ('ÉCOLE'), ('éA')",
        "SELECT n, low FROM f ORDER BY rowid",
        "SELECT n FROM f WHERE lower(n) = 'École' ORDER BY rowid",
        "SELECT n FROM g ORDER BY rowid",
        "SELECT n FROM f WHERE n LIKE 'É%' ORDER BY rowid",
        "INSERT INTO f(n) VALUES ('école')",
    ],
    # Small functions as SQLite answers them (DE-83): date() and time() with no
    # argument are now, like() with an escape, a JSON path without its $, and
    # a compound whose leftmost term reads a subquery's column, which has a
    # collation (BINARY) a later COLLATE does not override; 24:00 is midnight
    # of the next day and a fraction past .999 is cut, as 3.54 answers.
    [
        "SELECT date() = date('now'), time() = time('now') OR time() > time('now', '-2 seconds'), datetime() IS NOT NULL",
        "SELECT like('a!%', 'a%', '!'), like('a!%', 'ab', '!'), like('%', 'x', '!')",
        "SELECT time('24:00'), datetime('2024-01-31 24:00:00'), time('23:59:60')",
        "SELECT strftime('%f', '2024-01-01 00:00:00.9999'), strftime('%S.%f', '2024-01-01 00:00:59.9999')",
        "SELECT json_extract('{\"a\":1}', 'a'), json_extract('{\"a\":1}', '$.a')",
        "SELECT x FROM (SELECT 'a' AS x UNION ALL SELECT 'B') INTERSECT SELECT 'A' COLLATE NOCASE UNION ALL SELECT 'b' ORDER BY 1",
        "SELECT 'a' COLLATE NOCASE INTERSECT SELECT 'A'",
        "SELECT 'a' INTERSECT SELECT 'A' COLLATE NOCASE",
        "SELECT x FROM (SELECT 'a' AS x) INTERSECT SELECT 'A' COLLATE NOCASE",
        "SELECT x FROM (SELECT 'a' COLLATE NOCASE AS x) INTERSECT SELECT 'A'",
        "CREATE TABLE ic(x TEXT, y TEXT COLLATE NOCASE)",
        "INSERT INTO ic VALUES ('a', 'a')",
        "SELECT x FROM ic INTERSECT SELECT 'A' COLLATE NOCASE",
        "SELECT CAST(x AS TEXT) FROM ic INTERSECT SELECT 'A' COLLATE NOCASE",
        "SELECT x || '' FROM ic INTERSECT SELECT 'A' COLLATE NOCASE",
        "SELECT y FROM ic INTERSECT SELECT 'A'",
        "SELECT 'A' UNION SELECT x FROM ic ORDER BY 1",
        "SELECT strftime('%Y') = strftime('%Y', 'now'), like('a_c', 'abc', '!'), like(NULL, 'x', '!')",
    ],
    # min() and max() compare under their argument's collation (S-13).
    [
        "CREATE TABLE c(n TEXT COLLATE NOCASE, b TEXT)",
        "INSERT INTO c VALUES ('ABC', 'ABC'), ('a', 'a'), ('[', '[')",
        "SELECT min(n), max(n), min(b), max(b), min(b COLLATE NOCASE) FROM c",
        "SELECT max(n) FROM c GROUP BY b = b",
        "SELECT min(n) OVER (), max(n) OVER () FROM c LIMIT 1",
    ],
    # Dates as SQLite reads them: whole fields, a time zone, nothing after,
    # months that run over, weekday N (S-14).
    [
        "SELECT time('23:59:59.9999'), date(''), date('2024-01-31', '+1 month'), date('2024-01-01', 'weekday 0'), date('2024-01-07', 'weekday 0'), date('2024-01-03', 'weekday 2')",
        "SELECT datetime('2024-01-01T10:00:00+02:00'), datetime('2024-01-01 10:00:00Z'), datetime('2024-01-01T10:00-05:30'), datetime('2024-01-01 10:00:00.5'), date('2024-01-01xyz'), date('24-01-01'), time('5:30'), date('2024-1-01')",
        "SELECT datetime('2024-02-29', '+1 year'), date('2023-01-31', '+1 month'), date('2024-03-31', '-1 month'), datetime('2024-01-01 12:00', '+1.5 month')",
        "SELECT date('2024-01-01 '), date(' 2024-01-01'), datetime('2024-01-01  10:00'), time('10:00:60'), date('2024-13-01'), datetime('2024-01-01T10:00:00.123+01:00')",
        "SELECT date('2024-01-01', ' +1 day'), date('2024-01-01', '+1 day '), date('2024-01-01', '+1 days'), date('2024-01-01', 'start of month '), date('2024-01-01', '+1 dayx'), date('2024-01-01', '+1   day'), datetime('2024-01-01', '+90 minutes'), datetime('2024-01-01', '-1.5 hours')",
    ],
    # hex of a number, LIKE's _ over a character, concat of a blob, length
    # before a NUL (S-15).
    [
        "SELECT hex(1.5), hex(255), hex(12), hex(NULL), hex(-3), hex(1e100)",
        "SELECT length('a' || char(0) || 'b'), length(123), length(1.5), length(x'00ff')",
        "SELECT char(233) LIKE '_', 'a' || char(233) LIKE 'a_', char(233) || 'x' LIKE '%x', char(233,233) LIKE '__', char(233,233) LIKE '___', 'a]' GLOB '*[]]', char(20320) LIKE '_'",
        "SELECT concat(1, x'41'), concat_ws(x'2d', 1, 2.5, x'42'), concat('a', NULL, 3)",
    ],
    # JSON numbers: an integer past 64 bits is a real, 1e400 is infinity, and
    # a real is written as SQLite writes it (S-16).
    [
        "SELECT json_extract('{\"a\":12345678901234567890}', '$.a'), json_extract('{\"a\":1e400}', '$.a'), json_extract('{\"a\":-12345678901234567890}', '$.a'), json_extract('[9223372036854775807]', '$[0]'), json_extract('[-9223372036854775808]', '$[0]')",
        "SELECT json_array(9223372036854775807), json_object('b', 1e20), json_array(1.5, 0.1, 1e-5, 100.0), json_array(-0.0), json_quote(1e20), json('1e400'), json_array(1e400)",
        "SELECT json_set('{}', '$.x', 9223372036854775807), json_type('[12345678901234567890]', '$[0]')",
    ],
    # JSON paths: a quoted key, and json_set creating what is missing and
    # leaving alone what it cannot reach (S-16).
    [
        "SELECT json_extract('{\"a b\":1}', '$.\"a b\"'), json_extract('{\"a.b\":2}', '$.\"a.b\"'), json_extract('{\"a\":{\"b c\":[5]}}', '$.a.\"b c\"[0]')",
        "SELECT json_set('{\"a\":1}', '$.b.c', 2), json_set('[1,2]', '$[5]', 9), json_set('[1,2]', '$[2]', 9), json_set('[1,2]', '$[#]', 9), json_insert('{}', '$.x[0]', 1)",
        "SELECT json_set('{\"a\":1}', '$.a.b', 2), json_set('{\"a\":1}', '$[0]', 2), json_set('{}', '$.b[3]', 1), json_replace('{\"a\":1}', '$.b', 2), json_insert('{\"a\":1}', '$.a', 2), json_set('{\"A\":1}', '$.a', 2), json_set('{\"a\":1}', '$', 5)",
        "SELECT json_remove('{\"a\":1,\"A\":2}', '$.a'), json_remove('[1,2,3]', '$[#-1]'), json_remove('{\"a b\":1}', '$.\"a b\"')",
    ],
    # integrity_check reads a partial index and a NULL key as a write does
    # (S-17).
    [
        "CREATE TABLE ro(id INTEGER PRIMARY KEY, f, g)",
        "CREATE UNIQUE INDEX ro_u ON ro(f) WHERE f IS NOT NULL",
        "CREATE UNIQUE INDEX ro_g ON ro(g)",
        "CREATE INDEX ro_p ON ro(g) WHERE g > 5",
        "INSERT INTO ro(f, g) VALUES (1, NULL), (NULL, NULL), (NULL, 7)",
        "PRAGMA integrity_check",
        "INSERT INTO ro(f) VALUES (1)",
        "SELECT count(*) FROM ro",
    ],
    # A subquery that reads nothing of the row runs once for the statement;
    # a correlated one sees the rows the statement already changed, and a
    # trigger's statement runs its own each time (DE-29).
    [
        "CREATE TABLE n(id INTEGER PRIMARY KEY, a INTEGER)",
        "INSERT INTO n(a) VALUES (1), (2), (3)",
        "UPDATE n SET a = (SELECT max(a) FROM n) + a",
        "SELECT a FROM n ORDER BY id",
        "UPDATE n SET a = (SELECT sum(a) FROM n AS m WHERE m.id <= n.id)",
        "SELECT a FROM n ORDER BY id",
        "UPDATE n SET a = a + (SELECT count(*) FROM n WHERE a > 10)",
        "SELECT a FROM n ORDER BY id",
        "CREATE TABLE log(v)",
        "CREATE TRIGGER tg AFTER UPDATE ON n BEGIN INSERT INTO log VALUES ((SELECT max(a) FROM n)); END",
        "UPDATE n SET a = (SELECT min(a) FROM n) - 1",
        "SELECT a FROM n ORDER BY id",
        "SELECT v FROM log ORDER BY rowid",
        "DELETE FROM n WHERE a IN (SELECT a FROM n LIMIT 1) RETURNING a",
    ],
    # Generated columns in the file (DE-112): SQLite's record holds no VIRTUAL
    # column, and the facade read every column after one shifted, then wrote
    # the shifted values back. SQLite writes, the facade reads and writes
    # (an insert and an update patch the file, an index rewrites it), and
    # SQLite reads.
    [
        "@sqlite CREATE TABLE g (a INTEGER, b INTEGER GENERATED ALWAYS AS (a * 2) VIRTUAL, c TEXT AS (upper(d)) STORED, d TEXT)",
        "@sqlite INSERT INTO g (a, d) VALUES (1, 'x'), (2, 'y')",
        "SELECT a, b, c, d FROM g ORDER BY a",
        "PRAGMA table_xinfo(g)",
        "INSERT INTO g (a, d) VALUES (3, 'z')",
        "UPDATE g SET a = 10, d = 'q' WHERE a = 1",
        "@sqlite SELECT a, b, c, d FROM g ORDER BY a",
        "@sqlite PRAGMA integrity_check",
        "SELECT sql FROM sqlite_master WHERE name = 'g'",
        "CREATE INDEX gb ON g(b)",
        "@sqlite SELECT a, b FROM g WHERE b > 5 ORDER BY a",
        "@sqlite PRAGMA integrity_check",
        "@sqlite INSERT INTO g (a, d) VALUES (4, 'w')",
        "SELECT a, b, c, d FROM g WHERE b = 8",
        "DELETE FROM g WHERE a = 2",
        "@sqlite SELECT a, b, c, d FROM g ORDER BY a",
        "INSERT INTO g (a, b, d) VALUES (5, 1, 'v')",
        "@sqlite ALTER TABLE g ADD COLUMN e INTEGER AS (a + 100)",
        "SELECT a, b, c, d, e FROM g ORDER BY a",
        "INSERT INTO g (a, d) VALUES (6, 'u')",
        "@sqlite SELECT a, b, c, d, e FROM g ORDER BY a",
        "@sqlite PRAGMA integrity_check",
    ],
    # A table the facade makes keeps its generated columns after a reopen: the
    # text was not kept, so a reopen read plain columns that no insert computed.
    [
        "CREATE TABLE h (id INTEGER PRIMARY KEY, a INT, v INT AS (a + 1), s INT GENERATED ALWAYS AS (a * 10) STORED, z TEXT)",
        "INSERT INTO h (a, z) VALUES (1, 'p'), (2, 'q')",
        "PRAGMA table_xinfo(h)",
        "INSERT INTO h (a) VALUES (3)",
        "SELECT * FROM h ORDER BY id",
        "@sqlite SELECT * FROM h ORDER BY id",
        "@sqlite PRAGMA integrity_check",
        "@sqlite INSERT INTO h (a, z) VALUES (4, 'r')",
        "SELECT id, v, s, z FROM h ORDER BY id",
        "INSERT INTO h (v) VALUES (1)",
        "UPDATE h SET a = a + 1 WHERE id = 4",
        "@sqlite SELECT * FROM h ORDER BY id",
    ],
    # WITHOUT ROWID, and a rowid table whose key is a group: the record order
    # leaves the VIRTUAL columns out there too.
    [
        "@sqlite CREATE TABLE w (k TEXT PRIMARY KEY, a INT, v INT AS (a * 3), s TEXT AS (k || '!') STORED, e INT) WITHOUT ROWID",
        "@sqlite INSERT INTO w (k, a, e) VALUES ('b', 2, 20), ('a', 1, 10)",
        "SELECT * FROM w ORDER BY k",
        "INSERT INTO w (k, a, e) VALUES ('c', 3, 30)",
        "@sqlite SELECT * FROM w ORDER BY k",
        "@sqlite PRAGMA integrity_check",
        "@sqlite CREATE TABLE p (a INT, v INT AS (a * 2), b INT, c TEXT, PRIMARY KEY (c, a))",
        "@sqlite INSERT INTO p (a, b, c) VALUES (1, 2, 'x'), (3, 4, 'y')",
        "SELECT a, v, b, c FROM p ORDER BY a",
        "INSERT INTO p (a, b, c) VALUES (5, 6, 'z')",
        "@sqlite SELECT a, v, b, c FROM p ORDER BY a",
        "@sqlite PRAGMA integrity_check",
        # An AS inside a DEFAULT or a CHECK does not make a column generated.
        "@sqlite CREATE TABLE k (a INT, b TEXT DEFAULT (CAST(7 AS TEXT)), c INT CHECK (CAST(a AS INT) >= 0), d TEXT)",
        "@sqlite INSERT INTO k (a, c, d) VALUES (1, 2, 'x')",
        "SELECT a, b, c, d FROM k",
        "CREATE TABLE q (k INT PRIMARY KEY, v INT AS (k * 7), t TEXT) WITHOUT ROWID",
        "INSERT INTO q (k, t) VALUES (2, 'b'), (1, 'a')",
        "SELECT * FROM q ORDER BY k",
        "@sqlite SELECT * FROM q ORDER BY k",
        "@sqlite PRAGMA integrity_check",
    ],
    # What the drivers found (DE-116): the rowid of a table with an INTEGER
    # PRIMARY KEY is named by the key; `x AND 0` and `x OR 1` do not evaluate x
    # (abs() of the smallest integer overflows when it runs).
    [
        "CREATE TABLE r (a INTEGER PRIMARY KEY, b)",
        "INSERT INTO r VALUES (1, 2)",
        "@names SELECT rowid, * FROM r",
        "@names SELECT _rowid_, oid, r.rowid, rowid AS x FROM r",
        "@names SELECT r.rowid FROM r JOIN r AS s ON s.a = r.a",
        # A subquery beside a table has no rowid: the table's answers (DE-119).
        "@names SELECT rowid, k FROM r, (SELECT 1 AS k)",
        "SELECT rowid, k FROM (SELECT 2 AS k), r",
        "WITH w AS (SELECT 3 AS k) SELECT rowid, k FROM r JOIN w",
        "WITH RECURSIVE w(k) AS (SELECT 1 UNION ALL SELECT k + 1 FROM w WHERE k < 2) SELECT rowid, k FROM r JOIN w ORDER BY k",
        "CREATE TABLE r3 (a INTEGER PRIMARY KEY, oid)",
        "INSERT INTO r3 VALUES (1, 7)",
        "@names SELECT oid, rowid FROM r3",
        "CREATE TABLE r2 (x, rowid)",
        "INSERT INTO r2 VALUES (5, 6)",
        "@names SELECT rowid, oid FROM r2",
        "SELECT abs(-9223372036854775807 - a) AND 0, 0 AND abs(-9223372036854775807 - a), abs(-9223372036854775807 - a) OR 1, 2 OR abs(-9223372036854775807 - a) FROM r",
        "SELECT (abs(-9223372036854775807 - a) AND 0) AND abs(-9223372036854775807 - a), (1 OR b) OR abs(-9223372036854775807 - a) FROM r",
        "SELECT (1 AND 2) OR abs(-9223372036854775807 - a), (0 OR 0) AND abs(-9223372036854775807 - a) FROM r",
        "SELECT abs(-9223372036854775807 - a) AND 1 FROM r",
        "SELECT abs(-9223372036854775807 - a) AND NULL FROM r",
        "SELECT count(*) FROM r WHERE abs(-9223372036854775807 - a) AND 0",
        "SELECT count(*) FROM r WHERE b = 2 OR abs(-9223372036854775807 - a) OR 1",
        "@message UPDATE r AS z SET b = 3 RETURNING z.b",
        "@message DELETE FROM r AS z WHERE a = 0 RETURNING z.a",
    ],
]

RUNNER = r'''
import json, math, os, sqlite3, sys

def cell(v):
    if isinstance(v, bytes):
        return ["blob", v.hex()]
    if isinstance(v, float):
        return ["real", repr(v)]
    if isinstance(v, int):
        return ["integer", v]
    if v is None:
        return ["null"]
    return ["text", v]

ON_SQLITE = r"""
import json, sqlite3, sys
def cell(v):
    if isinstance(v, bytes):
        return ["blob", v.hex()]
    if isinstance(v, float):
        return ["real", repr(v)]
    if isinstance(v, int):
        return ["integer", v]
    if v is None:
        return ["null"]
    return ["text", v]
try:
    connection = sqlite3.connect(sys.argv[1], isolation_level=None)
    answer = [[cell(v) for v in row] for row in connection.execute(sys.argv[2]).fetchall()]
    connection.close()
except sqlite3.Error as error:
    answer = "error: " + str(error)
print(json.dumps(answer))
"""

def on_sqlite(path, statement):
    import subprocess
    env = dict(os.environ, PYTHONPATH=sys.argv[3], PYTHONIOENCODING="utf-8")
    if os.name != "nt":
        env["LD_LIBRARY_PATH"] = sys.argv[3]
    done = subprocess.run([sys.executable, "-c", ON_SQLITE, path, statement], env=env,
                          capture_output=True, text=True, encoding="utf-8", timeout=120)
    if done.returncode != 0:
        return "error: SQLite exited with %d: %s" % (done.returncode, done.stderr[-300:])
    return json.loads(done.stdout)

blocks = json.load(open(sys.argv[1], encoding="utf-8"))
out = []
for index, block in enumerate(blocks):
    path = os.path.join(sys.argv[2], f"b{index}.sqlite")
    answers = []
    for statement in block:
        if statement.startswith("@sqlite "):
            answers.append(on_sqlite(path, statement[len("@sqlite "):]))
            continue
        names = statement.startswith("@names ")
        if names:
            statement = statement[len("@names "):]
        message = statement.startswith("@message ")
        if message:
            statement = statement[len("@message "):]
        connection = None
        try:
            connection = sqlite3.connect(path, isolation_level=None)
            cursor = connection.execute(statement)
            rows = [[cell(v) for v in row] for row in cursor.fetchall()]
            if names:
                rows.insert(0, [["text", d[0]] for d in cursor.description or []])
            answers.append(rows)
        except sqlite3.Error as error:
            answers.append([[["text", str(error)]]] if message else "error: " + str(error))
        finally:
            if connection is not None:
                connection.close()
    out.append(answers)
print(json.dumps(out))
'''


def run_blocks(directory: str, library_directory: str | None, side: str, reference: str) -> list:
    blocks = os.path.join(directory, "blocks.json")
    runner = os.path.join(directory, "runner.py")
    # Each side its own files: the two used one directory once both staged a
    # library, and the second found the first one's tables.
    work = os.path.join(directory, side)
    os.makedirs(work, exist_ok=True)
    env = dict(os.environ, PYTHONIOENCODING="utf-8")
    if library_directory:
        env["PYTHONPATH"] = library_directory + os.pathsep + env.get("PYTHONPATH", "")
        if os.name != "nt":
            env["LD_LIBRARY_PATH"] = library_directory + os.pathsep + env.get("LD_LIBRARY_PATH", "")
    done = subprocess.run(
        [sys.executable, runner, blocks, work, reference], cwd=work, env=env,
        capture_output=True, text=True, encoding="utf-8", timeout=600,
    )
    if done.returncode != 0:
        raise RuntimeError(f"{side} runner exited with {done.returncode}: {done.stderr[-500:]}")
    return json.loads(done.stdout)


def same(mine, theirs) -> bool:
    if isinstance(mine, str) or isinstance(theirs, str):
        # A refusal matches a refusal; the messages may differ.
        return isinstance(mine, str) and isinstance(theirs, str)
    if len(mine) != len(theirs):
        return False
    for left_row, right_row in zip(mine, theirs):
        if len(left_row) != len(right_row):
            return False
        for left, right in zip(left_row, right_row):
            if left[0] != right[0]:
                return False
            if left[0] == "real":
                a, b = float(left[1]), float(right[1])
                if not (a == b or math.isclose(a, b, rel_tol=1e-15)):
                    return False
            elif left != right:
                return False
    return True


def main() -> int:
    facade = sys.argv[1] if len(sys.argv) > 1 else os.path.join("bin", "sqlite3_miraidb.dll" if os.name == "nt" else "sqlite3_miraidb.so")
    if not os.path.exists(facade):
        print(f"sqlite face: no facade at {facade}")
        return 1
    with tempfile.TemporaryDirectory() as directory:
        library = os.path.join(directory, "lib")
        os.makedirs(library)
        stage(os.path.abspath(facade), library)
        reference = os.path.join(directory, "reference")
        os.makedirs(reference)
        stage(reference_library(), reference)
        # A last block, not compared, names the library each side loaded: the
        # gate passed when both sides were SQLite itself (AUDIT-16 QA-3).
        with open(os.path.join(directory, "blocks.json"), "w", encoding="utf-8") as handle:
            json.dump(BLOCKS + [["SELECT sqlite_source_id()"]], handle)
        with open(os.path.join(directory, "runner.py"), "w", encoding="utf-8") as handle:
            handle.write(RUNNER)
        theirs = run_blocks(directory, reference, "sqlite", reference)
        mine = run_blocks(directory, library, "facade", reference)
    failures: list[str] = []
    if len(theirs) != len(BLOCKS) + 1 or len(mine) != len(BLOCKS) + 1 or theirs[-1] == mine[-1]:
        print(f"sqlite face: the facade side did not load the facade ({json.dumps(mine[-1:])})")
        return 1
    compared = 0
    for block, their_block, my_block in zip(BLOCKS, theirs, mine):
        for statement, their_answer, my_answer in zip(block, their_block, my_block):
            compared += 1
            if not same(my_answer, their_answer):
                failures.append(f"{statement}\n     sqlite: {json.dumps(their_answer)}\n     facade: {json.dumps(my_answer)}")
    for failure in failures:
        print(f"FAIL {failure}")
    print(f"sqlite face: {compared - len(failures)} of {compared} statements answer as SQLite does")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
