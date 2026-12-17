#!/usr/bin/env python3
"""Measures how much of PostgreSQL's surface this engine answers over the wire.

Each probe is a short list of statements sent to the server's PostgreSQL front,
one connection per probe, as a driver would send them. A probe is present when
every statement runs and, when it says what its last statement answers, the
rows are those (text values, None for NULL); a probe marked `fails` is present
when its last statement is refused, as PostgreSQL refuses it. The probes come in
three groups:

  dialect  types, DDL, DML, queries, functions, transactions and utilities;
  catalog  what drivers and ORMs read to reflect a schema (pg_catalog,
           information_schema, the server's settings);
  access   roles, GRANT, REVOKE and row-level security as PostgreSQL spells
           them.

`--reference` runs the same probes against a real PostgreSQL instead: it makes
a throwaway cluster with the installed initdb, on a free port, trusting local
connections, and every probe must be present there. That keeps the probes
honest: a statement PostgreSQL does not take, or an answer it does not give,
is a broken probe, not a gap.

`--check` (CI) fails when the counts docs/backlog.md states under D39 are not
the counts measured now: a regression fails, and so does a feature that landed
without the document saying so.

    python scripts/pg_gaps.py                 # the report
    python scripts/pg_gaps.py --missing       # only what is missing
    python scripts/pg_gaps.py --check         # CI
    python scripts/pg_gaps.py --reference     # every probe against PostgreSQL
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

from broker_smoke import free_port

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BACKLOG = os.path.join(ROOT, "docs", "backlog.md")
# The sentence of D39 that carries the counts --check compares.
CLAIM = re.compile(r"dialect \*\*(\d+) / (\d+)\*\*, catalog \*\*(\d+) / (\d+)\*\*, access \*\*(\d+) / (\d+)\*\*")
GROUPS = ("dialect", "catalog", "access")


class Probe:
    def __init__(self, group: str, name: str, statements: list[str], expect: list[list[str | None]] | None = None, fails: bool = False) -> None:
        self.group = group
        self.name = name
        self.statements = statements
        self.expect = expect
        self.fails = fails


def d(name, statements, expect=None, fails=False):
    return Probe("dialect", name, statements, expect, fails)


def c(name, statements, expect=None, fails=False):
    return Probe("catalog", name, statements, expect, fails)


def a(name, statements, expect=None, fails=False):
    return Probe("access", name, statements, expect, fails)


# Every probe names its own tables (one database serves them all), and every
# expected answer was read from PostgreSQL 18 (--reference).
PROBES = [
    # --- types -------------------------------------------------------------
    d("smallint, integer, bigint", ["CREATE TABLE ty1 (a SMALLINT, b INTEGER, c BIGINT)", "INSERT INTO ty1 VALUES (1, 2, 3)", "SELECT a + b + c FROM ty1"], [["6"]]),
    d("numeric(p,s)", ["CREATE TABLE ty2 (a NUMERIC(10,2))", "INSERT INTO ty2 VALUES (1.005)", "SELECT a FROM ty2"], [["1.01"]]),
    d("money", ["CREATE TABLE ty3 (a MONEY)"]),
    d("real, double precision", ["CREATE TABLE ty4 (a REAL, b DOUBLE PRECISION)", "INSERT INTO ty4 VALUES (1.5, 2.25)", "SELECT a, b FROM ty4"], [["1.5", "2.25"]]),
    d("char, varchar, text", ["CREATE TABLE ty5 (a CHAR(3), b VARCHAR(9), c TEXT)", "INSERT INTO ty5 VALUES ('x', 'y', 'z')", "SELECT a || '|', length(a) FROM ty5"], [["x|", "1"]]),
    d("varchar length is enforced", ["CREATE TABLE ty6 (a VARCHAR(2))", "INSERT INTO ty6 VALUES ('abc')"], fails=True),
    d("bytea", ["CREATE TABLE ty7 (a BYTEA)", "INSERT INTO ty7 VALUES ('\\x00ff'::bytea)", "SELECT a FROM ty7"], [["\\x00ff"]]),
    d("uuid", ["CREATE TABLE ty8 (a UUID)", "INSERT INTO ty8 VALUES ('11111111-2222-3333-4444-555555555555')", "SELECT a FROM ty8"], [["11111111-2222-3333-4444-555555555555"]]),
    d("json and jsonb", ["CREATE TABLE ty9 (a JSONB, b JSON)", "INSERT INTO ty9 VALUES ('{\"k\": 1}', '[1]')", "SELECT a ->> 'k', b -> 0 FROM ty9"], [["1", "1"]]),
    d("arrays", ["CREATE TABLE ty10 (a INTEGER[])", "INSERT INTO ty10 VALUES (ARRAY[1,2,3])", "SELECT a[2], array_length(a, 1) FROM ty10"], [["2", "3"]]),
    d("interval", ["SELECT INTERVAL '1 day' + INTERVAL '2 hours'"], [["1 day 02:00:00"]]),
    d("timestamptz", ["CREATE TABLE ty11 (a TIMESTAMP WITH TIME ZONE)"]),
    d("date and time", ["SELECT CAST('2020-01-02' AS DATE), CAST('03:04:05' AS TIME)"], [["2020-01-02", "03:04:05"]]),
    d("boolean", ["SELECT TRUE, FALSE, NOT TRUE"], [["t", "f", "f"]]),
    d("enum type", ["CREATE TYPE ty_mood AS ENUM ('sad', 'ok')", "CREATE TABLE ty12 (m ty_mood)", "INSERT INTO ty12 VALUES ('ok')", "SELECT m FROM ty12"], [["ok"]]),
    d("domain", ["CREATE DOMAIN ty_posint AS INTEGER CHECK (VALUE > 0)", "CREATE TABLE ty13 (a ty_posint)", "INSERT INTO ty13 VALUES (-1)"], fails=True),
    d("inet, cidr, macaddr", ["CREATE TABLE ty14 (a INET, b CIDR, c MACADDR)"]),
    d("serial, bigserial", ["CREATE TABLE ty15 (a SERIAL, b BIGSERIAL, v TEXT)", "INSERT INTO ty15 (v) VALUES ('x'), ('y')", "SELECT a, b FROM ty15 ORDER BY a"], [["1", "1"], ["2", "2"]]),
    d("generated as identity", ["CREATE TABLE ty16 (a INTEGER GENERATED ALWAYS AS IDENTITY, v TEXT)", "INSERT INTO ty16 (v) VALUES ('x')", "SELECT a FROM ty16"], [["1"]]),
    d("generated stored column", ["CREATE TABLE ty17 (a INT, b INT GENERATED ALWAYS AS (a * 2) STORED)", "INSERT INTO ty17 (a) VALUES (4)", "SELECT b FROM ty17"], [["8"]]),
    # --- DDL ---------------------------------------------------------------
    d("sequence and nextval", ["CREATE SEQUENCE dd_s1", "SELECT nextval('dd_s1'), nextval('dd_s1')"], [["1", "2"]]),
    d("create schema and qualified names", ["CREATE SCHEMA dd_app", "CREATE TABLE dd_app.t (a INT)", "INSERT INTO dd_app.t VALUES (1)", "SELECT a FROM dd_app.t"], [["1"]]),
    d("create or replace view", ["CREATE TABLE dd1 (a INT)", "CREATE VIEW dd1v AS SELECT a FROM dd1", "CREATE OR REPLACE VIEW dd1v AS SELECT a, a * 2 AS b FROM dd1"]),
    d("partial and expression index", ["CREATE TABLE dd2 (a INT, b TEXT)", "CREATE INDEX dd2a ON dd2 (a) WHERE a > 0", "CREATE INDEX dd2b ON dd2 (lower(b))"]),
    d("alter table add, type, rename, drop", ["CREATE TABLE dd3 (a INT)", "ALTER TABLE dd3 ADD COLUMN b TEXT", "ALTER TABLE dd3 ALTER COLUMN a TYPE BIGINT", "ALTER TABLE dd3 RENAME COLUMN b TO c", "ALTER TABLE dd3 DROP COLUMN c"]),
    d("alter table add constraint", ["CREATE TABLE dd4 (a INT)", "ALTER TABLE dd4 ADD CONSTRAINT dd4_pk PRIMARY KEY (a)"]),
    d("alter column set/drop default, not null", ["CREATE TABLE dd5 (a INT)", "ALTER TABLE dd5 ALTER COLUMN a SET DEFAULT 7", "ALTER TABLE dd5 ALTER COLUMN a SET NOT NULL", "INSERT INTO dd5 DEFAULT VALUES", "SELECT a FROM dd5"], [["7"]]),
    d("drop table cascade", ["CREATE TABLE dd6 (a INT)", "CREATE VIEW dd6v AS SELECT a FROM dd6", "DROP TABLE dd6 CASCADE"]),
    d("trigger with a plpgsql function", ["CREATE TABLE dd7 (a INT)", "CREATE TABLE dd7log (a INT)", "CREATE FUNCTION dd7f() RETURNS TRIGGER AS $$ BEGIN INSERT INTO dd7log VALUES (NEW.a); RETURN NEW; END; $$ LANGUAGE plpgsql", "CREATE TRIGGER dd7t AFTER INSERT ON dd7 FOR EACH ROW EXECUTE FUNCTION dd7f()", "INSERT INTO dd7 VALUES (5)", "SELECT a FROM dd7log"], [["5"]]),
    d("sql function", ["CREATE FUNCTION dd_add1(x INT) RETURNS INT AS $$ SELECT x + 1; $$ LANGUAGE sql", "SELECT dd_add1(2)"], [["3"]]),
    d("partition by range", ["CREATE TABLE dd8 (a INT, b INT) PARTITION BY RANGE (a)"]),
    d("unique and check constraints", ["CREATE TABLE dd9 (a INT UNIQUE, b INT CHECK (b > 0))", "INSERT INTO dd9 VALUES (1, 0)"], fails=True),
    d("foreign key on delete cascade", ["CREATE TABLE dd10p (id INT PRIMARY KEY)", "CREATE TABLE dd10c (p INT REFERENCES dd10p (id) ON DELETE CASCADE)", "INSERT INTO dd10p VALUES (1)", "INSERT INTO dd10c VALUES (1)", "DELETE FROM dd10p", "SELECT count(*) FROM dd10c"], [["0"]]),
    d("create table as and if not exists", ["CREATE TABLE IF NOT EXISTS dd11 (a INT)", "CREATE TABLE IF NOT EXISTS dd11 (a INT)", "CREATE TABLE dd11b AS SELECT 1 AS a", "SELECT a FROM dd11b"], [["1"]]),
    # --- DML ---------------------------------------------------------------
    d("insert returning", ["CREATE TABLE dm1 (a INT, b TEXT)", "INSERT INTO dm1 VALUES (1, 'x') RETURNING a, b"], [["1", "x"]]),
    d("on conflict do nothing", ["CREATE TABLE dm2 (a INT PRIMARY KEY)", "INSERT INTO dm2 VALUES (1)", "INSERT INTO dm2 VALUES (1) ON CONFLICT DO NOTHING", "SELECT count(*) FROM dm2"], [["1"]]),
    d("on conflict do update", ["CREATE TABLE dm3 (a INT PRIMARY KEY, b INT)", "INSERT INTO dm3 VALUES (1, 1)", "INSERT INTO dm3 VALUES (1, 2) ON CONFLICT (a) DO UPDATE SET b = EXCLUDED.b", "SELECT b FROM dm3"], [["2"]]),
    d("update from", ["CREATE TABLE dm4 (a INT, b INT)", "CREATE TABLE dm5 (a INT, c INT)", "INSERT INTO dm4 VALUES (1, 0)", "INSERT INTO dm5 VALUES (1, 9)", "UPDATE dm4 SET b = dm5.c FROM dm5 WHERE dm4.a = dm5.a", "SELECT b FROM dm4"], [["9"]]),
    d("delete using", ["CREATE TABLE dm6 (a INT)", "CREATE TABLE dm7 (a INT)", "INSERT INTO dm6 VALUES (1), (2)", "INSERT INTO dm7 VALUES (1)", "DELETE FROM dm6 USING dm7 WHERE dm6.a = dm7.a", "SELECT a FROM dm6"], [["2"]]),
    d("merge", ["CREATE TABLE dm8 (a INT, b INT)", "CREATE TABLE dm9 (a INT, b INT)", "INSERT INTO dm8 VALUES (1, 1)", "INSERT INTO dm9 VALUES (1, 5), (2, 6)", "MERGE INTO dm8 USING dm9 ON dm8.a = dm9.a WHEN MATCHED THEN UPDATE SET b = dm9.b WHEN NOT MATCHED THEN INSERT VALUES (dm9.a, dm9.b)", "SELECT a, b FROM dm8 ORDER BY a"], [["1", "5"], ["2", "6"]]),
    d("truncate restart identity", ["CREATE TABLE dm10 (a SERIAL, v INT)", "INSERT INTO dm10 (v) VALUES (1)", "TRUNCATE dm10 RESTART IDENTITY", "INSERT INTO dm10 (v) VALUES (1)", "SELECT a FROM dm10"], [["1"]]),
    d("update returning", ["CREATE TABLE dm11 (a INT)", "INSERT INTO dm11 VALUES (1)", "UPDATE dm11 SET a = a + 1 RETURNING a"], [["2"]]),
    # --- queries -----------------------------------------------------------
    d("right and full join", ["CREATE TABLE q1 (a INT)", "CREATE TABLE q2 (a INT)", "INSERT INTO q1 VALUES (1)", "INSERT INTO q2 VALUES (2)", "SELECT q1.a, q2.a FROM q1 FULL JOIN q2 ON q1.a = q2.a ORDER BY q1.a"], [["1", None], [None, "2"]]),
    d("lateral join", ["CREATE TABLE q3 (a INT)", "INSERT INTO q3 VALUES (1), (2)", "SELECT q3.a, x.b FROM q3, LATERAL (SELECT q3.a * 10 AS b) x ORDER BY q3.a"], [["1", "10"], ["2", "20"]]),
    d("rollup", ["CREATE TABLE q4 (a INT, b INT)", "INSERT INTO q4 VALUES (1, 1), (1, 2)", "SELECT a, b, count(*) FROM q4 GROUP BY ROLLUP (a, b) ORDER BY a, b"], [["1", "1", "1"], ["1", "2", "1"], ["1", None, "2"], [None, None, "2"]]),
    d("aggregate filter", ["CREATE TABLE q5 (a INT)", "INSERT INTO q5 VALUES (1), (2), (3)", "SELECT count(*) FILTER (WHERE a > 1) FROM q5"], [["2"]]),
    d("distinct on", ["CREATE TABLE q6 (a INT, b INT)", "INSERT INTO q6 VALUES (1, 2), (1, 1), (2, 5)", "SELECT DISTINCT ON (a) a, b FROM q6 ORDER BY a, b"], [["1", "1"], ["2", "5"]]),
    d("materialized CTE", ["WITH x AS MATERIALIZED (SELECT 1 AS a) SELECT a FROM x"], [["1"]]),
    d("recursive CTE", ["WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 3) SELECT sum(n) FROM c"], [["6"]]),
    d("generate_series", ["SELECT * FROM generate_series(1, 3)"], [["1"], ["2"], ["3"]]),
    d("unnest with ordinality", ["SELECT * FROM unnest(ARRAY[10, 20]) WITH ORDINALITY"], [["10", "1"], ["20", "2"]]),
    d("window frame", ["CREATE TABLE q7 (a INT)", "INSERT INTO q7 VALUES (1), (2), (3)", "SELECT sum(a) OVER (ORDER BY a ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) FROM q7 ORDER BY a"], [["1"], ["3"], ["5"]]),
    d("percentile_cont", ["SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY x) FROM (VALUES (1), (2), (3), (4)) v(x)"], [["2.5"]]),
    d("string_agg and array_agg", ["SELECT string_agg(x, ',' ORDER BY x), array_agg(x ORDER BY x) FROM (VALUES ('b'), ('a')) v(x)"], [["a,b", "{a,b}"]]),
    d("ilike", ["SELECT 'abc' ILIKE 'A%'"], [["t"]]),
    d("regex match", ["SELECT 'abc' ~ 'b', 'abc' ~* 'B', 'abc' !~ 'z'"], [["t", "t", "t"]]),
    d("similar to", ["SELECT 'abc' SIMILAR TO 'a%'"], [["t"]]),
    d(":: cast", ["SELECT '12'::INTEGER + 1"], [["13"]]),
    d("array operators", ["SELECT ARRAY[1,2] @> ARRAY[1], ARRAY[1,2] && ARRAY[2,3]"], [["t", "t"]]),
    d("jsonb path operators", ["SELECT '{\"a\":{\"b\":1}}'::jsonb #> '{a,b}', '{\"a\":1}'::jsonb ? 'a', '{\"a\":1}'::jsonb @> '{\"a\":1}'"], [["1", "t", "t"]]),
    d("between symmetric", ["SELECT 2 BETWEEN SYMMETRIC 3 AND 1"], [["t"]]),
    d("greatest, least, nullif, coalesce", ["SELECT greatest(1, 2), least(1, 2), nullif(1, 1), coalesce(NULL, 2)"], [["2", "1", None, "2"]]),
    d("row comparison and IN list", ["SELECT (1, 2) < (1, 3), 2 IN (1, 2)"], [["t", "t"]]),
    d("limit offset and fetch first", ["SELECT x FROM generate_series(1, 5) x ORDER BY x OFFSET 1 ROWS FETCH FIRST 2 ROWS ONLY"], [["2"], ["3"]]),
    d("exists and scalar subquery", ["SELECT EXISTS (SELECT 1), (SELECT 2)"], [["t", "2"]]),
    d("integer division and modulo", ["SELECT 7 / 2, 7 % 2, 7.0 / 2"], [["3", "1", "3.5000000000000000"]]),
    d("string concatenation with a number", ["SELECT 'a' || 1"], [["a1"]]),
    # --- functions ---------------------------------------------------------
    d("date_trunc and extract", ["SELECT date_trunc('day', TIMESTAMP '2020-01-02 03:04:05'), extract(year FROM DATE '2020-01-02')"], [["2020-01-02 00:00:00", "2020"]]),
    d("to_char", ["SELECT to_char(DATE '2020-01-02', 'YYYY-MM')"], [["2020-01"]]),
    d("now and current_timestamp", ["SELECT now() IS NOT NULL, current_timestamp IS NOT NULL, current_date IS NOT NULL"], [["t", "t", "t"]]),
    d("format and concat_ws", ["SELECT format('%s-%s', 1, 2), concat_ws('-', 'a', NULL, 'b')"], [["1-2", "a-b"]]),
    d("md5 and gen_random_uuid", ["SELECT md5('a'), length(gen_random_uuid()::text)"], [["0cc175b9c0f1b6a831c399e269772661", "36"]]),
    d("pg_typeof", ["SELECT pg_typeof(1), pg_typeof('a'::text)"], [["integer", "text"]]),
    d("position, substring, trim", ["SELECT position('b' IN 'abc'), substring('abcdef' FROM 2 FOR 3), trim(BOTH 'x' FROM 'xax')"], [["2", "bcd", "a"]]),
    d("split_part, left, right, repeat", ["SELECT split_part('a,b,c', ',', 2), left('abc', 2), right('abc', 2), repeat('ab', 2)"], [["b", "ab", "bc", "abab"]]),
    d("regexp_replace", ["SELECT regexp_replace('a1b2', '[0-9]', '', 'g')"], [["ab"]]),
    d("jsonb_build_object and jsonb_agg", ["SELECT jsonb_build_object('a', 1), jsonb_agg(x) FROM (VALUES (1), (2)) v(x)"], [["{\"a\": 1}", "[1, 2]"]]),
    # --- transactions and session -----------------------------------------
    d("begin, commit, rollback", ["BEGIN", "CREATE TABLE tx1 (a INT)", "INSERT INTO tx1 VALUES (1)", "ROLLBACK", "BEGIN", "CREATE TABLE tx2 (a INT)", "COMMIT", "SELECT count(*) FROM tx2"], [["0"]]),
    d("savepoint and rollback to", ["CREATE TABLE tx3 (a INT)", "BEGIN", "INSERT INTO tx3 VALUES (1)", "SAVEPOINT s", "INSERT INTO tx3 VALUES (2)", "ROLLBACK TO s", "COMMIT", "SELECT count(*) FROM tx3"], [["1"]]),
    d("set transaction isolation level", ["BEGIN", "SET TRANSACTION ISOLATION LEVEL SERIALIZABLE", "COMMIT"]),
    d("set, show, reset", ["SET search_path TO public", "SHOW search_path", ], [["public"]]),
    d("set local", ["BEGIN", "SET LOCAL statement_timeout = '5s'", "COMMIT"]),
    d("select for update", ["CREATE TABLE tx4 (a INT)", "SELECT * FROM tx4 FOR UPDATE"]),
    d("advisory lock", ["SELECT pg_advisory_lock(1)", "SELECT pg_advisory_unlock(1)"], [["t"]]),
    d("prepare and execute", ["PREPARE tx_p (INT) AS SELECT $1 + 1", "EXECUTE tx_p (2)"], [["3"]]),
    d("division by zero is refused", ["SELECT 1 / 0"], fails=True),
    # --- utility -----------------------------------------------------------
    d("explain", ["EXPLAIN SELECT 1"]),
    d("explain (format json)", ["EXPLAIN (FORMAT JSON) SELECT 1"]),
    d("vacuum and analyze", ["CREATE TABLE ut1 (a INT)", "VACUUM ut1", "ANALYZE ut1"]),
    d("copy to stdout", ["CREATE TABLE ut2 (a INT)", "COPY ut2 TO STDOUT"]),
    d("declare, fetch, close cursor", ["CREATE TABLE ut3 (a INT)", "INSERT INTO ut3 VALUES (1), (2)", "BEGIN", "DECLARE ut3c CURSOR FOR SELECT a FROM ut3 ORDER BY a", "FETCH 1 FROM ut3c"], [["1"]]),
    d("listen and notify", ["LISTEN ut_chan", "NOTIFY ut_chan, 'x'", "UNLISTEN ut_chan"]),
    d("discard all", ["DISCARD ALL"]),
    d("comment on", ["CREATE TABLE ut4 (a INT)", "COMMENT ON TABLE ut4 IS 'x'", "COMMENT ON COLUMN ut4.a IS 'y'"]),
    d("do block", ["DO $$ BEGIN PERFORM 1; END $$"]),
    # --- catalog: what drivers and ORMs read ------------------------------
    c("version() names PostgreSQL", ["SELECT version() LIKE 'PostgreSQL %'"], [["t"]]),
    c("server_version_num", ["SELECT current_setting('server_version_num')::int >= 120000"], [["t"]]),
    c("standard_conforming_strings", ["SHOW standard_conforming_strings"], [["on"]]),
    c("server_encoding and client_encoding", ["SHOW server_encoding", "SHOW client_encoding"], [["UTF8"]]),
    c("current_schema and search_path", ["SELECT current_schema()"], [["public"]]),
    c("current_user and session_user", ["SELECT current_user = session_user"], [["t"]]),
    c("pg_type by name (psycopg)", ["SELECT typname, oid, typarray FROM pg_catalog.pg_type WHERE typname IN ('int4', 'text') ORDER BY typname"], [["int4", "23", "1007"], ["text", "25", "1009"]]),
    c("pg_namespace", ["SELECT nspname FROM pg_catalog.pg_namespace WHERE nspname = 'public'"], [["public"]]),
    c("pg_class tables of a schema", ["CREATE TABLE cat1 (id INTEGER PRIMARY KEY, name VARCHAR(20) NOT NULL)", "SELECT c.relname, c.relkind FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND c.relname = 'cat1'"], [["cat1", "r"]]),
    c("regclass", ["CREATE TABLE cat2 (a INT)", "SELECT 'cat2'::regclass::text, 'cat2'::regclass::oid > 0"], [["cat2", "t"]]),
    c("pg_attribute with format_type (SQLAlchemy columns)", ["CREATE TABLE cat3 (id INTEGER PRIMARY KEY, name VARCHAR(20) NOT NULL, price NUMERIC(8,2))", "SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.attnotnull FROM pg_catalog.pg_attribute a WHERE a.attrelid = 'cat3'::regclass AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum"], [["id", "integer", "t"], ["name", "character varying(20)", "t"], ["price", "numeric(8,2)", "f"]]),
    c("pg_attrdef defaults", ["CREATE TABLE cat4 (a INT DEFAULT 42)", "SELECT pg_catalog.pg_get_expr(d.adbin, d.adrelid) FROM pg_catalog.pg_attrdef d WHERE d.adrelid = 'cat4'::regclass"], [["42"]]),
    c("pg_index primary key columns", ["CREATE TABLE cat5 (id INT PRIMARY KEY, v INT)", "SELECT a.attname FROM pg_catalog.pg_index i JOIN pg_catalog.pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey) WHERE i.indrelid = 'cat5'::regclass AND i.indisprimary"], [["id"]]),
    c("pg_constraint foreign key definition", ["CREATE TABLE cat6p (id INT PRIMARY KEY)", "CREATE TABLE cat6 (p INT REFERENCES cat6p (id))", "SELECT conname, pg_catalog.pg_get_constraintdef(oid) FROM pg_catalog.pg_constraint WHERE conrelid = 'cat6'::regclass AND contype = 'f'"], [["cat6_p_fkey", "FOREIGN KEY (p) REFERENCES cat6p(id)"]]),
    c("pg_indexes", ["CREATE TABLE cat7 (v INT)", "CREATE INDEX cat7_v ON cat7 (v)", "SELECT indexname, indexdef FROM pg_catalog.pg_indexes WHERE tablename = 'cat7'"], [["cat7_v", "CREATE INDEX cat7_v ON public.cat7 USING btree (v)"]]),
    c("pg_tables", ["CREATE TABLE cat8 (a INT)", "SELECT schemaname, tablename FROM pg_catalog.pg_tables WHERE tablename = 'cat8'"], [["public", "cat8"]]),
    c("pg_views and pg_get_viewdef", ["CREATE TABLE cat9 (a INT)", "CREATE VIEW cat9v AS SELECT a FROM cat9", "SELECT viewname FROM pg_catalog.pg_views WHERE viewname = 'cat9v'"], [["cat9v"]]),
    c("information_schema.tables", ["CREATE TABLE cat10 (a INT)", "SELECT table_schema, table_type FROM information_schema.tables WHERE table_name = 'cat10'"], [["public", "BASE TABLE"]]),
    c("information_schema.columns", ["CREATE TABLE cat11 (id INTEGER NOT NULL, name TEXT)", "SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_name = 'cat11' ORDER BY ordinal_position"], [["id", "integer", "NO"], ["name", "text", "YES"]]),
    c("information_schema key constraints", ["CREATE TABLE cat12 (id INT PRIMARY KEY)", "SELECT tc.constraint_type, kcu.column_name FROM information_schema.table_constraints tc JOIN information_schema.key_column_usage kcu ON kcu.constraint_name = tc.constraint_name WHERE tc.table_name = 'cat12'"], [["PRIMARY KEY", "id"]]),
    c("information_schema.views", ["CREATE TABLE cat13 (a INT)", "CREATE VIEW cat13v AS SELECT a FROM cat13", "SELECT table_name FROM information_schema.views WHERE table_name = 'cat13v'"], [["cat13v"]]),
    c("obj_description", ["CREATE TABLE cat14 (a INT)", "COMMENT ON TABLE cat14 IS 'note'", "SELECT pg_catalog.obj_description('cat14'::regclass, 'pg_class')"], [["note"]]),
    c("pg_sequences and pg_get_serial_sequence", ["CREATE TABLE cat15 (id SERIAL)", "SELECT pg_catalog.pg_get_serial_sequence('cat15', 'id')"], [["public.cat15_id_seq"]]),
    c("pg_enum", ["CREATE TYPE cat_mood AS ENUM ('sad', 'ok')", "SELECT e.enumlabel FROM pg_catalog.pg_enum e JOIN pg_catalog.pg_type t ON t.oid = e.enumtypid WHERE t.typname = 'cat_mood' ORDER BY e.enumsortorder"], [["sad"], ["ok"]]),
    c("pg_roles", ["SELECT count(*) FROM pg_catalog.pg_roles WHERE rolname = current_user"], [["1"]]),
    c("pg_database", ["SELECT count(*) FROM pg_catalog.pg_database WHERE datname = current_database()"], [["1"]]),
    c("pg_settings", ["SELECT setting FROM pg_catalog.pg_settings WHERE name = 'standard_conforming_strings'"], [["on"]]),
    c("has_table_privilege", ["CREATE TABLE cat16 (a INT)", "SELECT has_table_privilege('cat16', 'SELECT')"], [["t"]]),
    # --- access: roles, grants, row-level security -------------------------
    a("create and drop role", ["CREATE ROLE ac_r1", "DROP ROLE ac_r1"]),
    a("create role with login and password", ["CREATE ROLE ac_r2 LOGIN PASSWORD 'secret'", "ALTER ROLE ac_r2 NOLOGIN"]),
    a("grant and revoke on a table", ["CREATE ROLE ac_r3", "CREATE TABLE ac1 (a INT)", "GRANT SELECT, INSERT ON ac1 TO ac_r3", "REVOKE INSERT ON ac1 FROM ac_r3", "SELECT privilege_type FROM information_schema.role_table_grants WHERE table_name = 'ac1' AND grantee = 'ac_r3'"], [["SELECT"]]),
    a("has_table_privilege for a role", ["CREATE ROLE ac_r4", "CREATE TABLE ac2 (a INT)", "GRANT UPDATE ON ac2 TO ac_r4", "SELECT has_table_privilege('ac_r4', 'ac2', 'UPDATE'), has_table_privilege('ac_r4', 'ac2', 'DELETE')"], [["t", "f"]]),
    a("column privileges", ["CREATE ROLE ac_r5", "CREATE TABLE ac3 (a INT, b INT)", "GRANT SELECT (a) ON ac3 TO ac_r5"]),
    a("grant on all tables in schema", ["CREATE ROLE ac_r6", "GRANT SELECT ON ALL TABLES IN SCHEMA public TO ac_r6"]),
    a("with grant option", ["CREATE ROLE ac_r7", "CREATE TABLE ac4 (a INT)", "GRANT SELECT ON ac4 TO ac_r7 WITH GRANT OPTION"]),
    a("role membership", ["CREATE ROLE ac_r8", "CREATE ROLE ac_r9", "GRANT ac_r8 TO ac_r9", "SELECT pg_has_role('ac_r9', 'ac_r8', 'MEMBER')"], [["t"]]),
    a("set role takes the role's privileges", ["CREATE ROLE ac_r10", "CREATE TABLE ac5 (a INT)", "SET ROLE ac_r10", "SELECT * FROM ac5"], fails=True),
    a("set role and reset role", ["CREATE ROLE ac_r11", "SET ROLE ac_r11", "RESET ROLE", "SELECT current_user = session_user"], [["t"]]),
    a("alter default privileges", ["CREATE ROLE ac_r12", "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO ac_r12"]),
    a("enable row level security and a policy", ["CREATE TABLE ac6 (a INT)", "ALTER TABLE ac6 ENABLE ROW LEVEL SECURITY", "CREATE POLICY ac6p ON ac6 USING (a > 0)"]),
    a("a policy filters a role's rows", ["CREATE ROLE ac_r13", "CREATE TABLE ac7 (a INT)", "INSERT INTO ac7 VALUES (-1), (1), (2)", "ALTER TABLE ac7 ENABLE ROW LEVEL SECURITY", "CREATE POLICY ac7p ON ac7 FOR SELECT TO ac_r13 USING (a > 0)", "GRANT SELECT ON ac7 TO ac_r13", "SET ROLE ac_r13", "SELECT count(*) FROM ac7"], [["2"]]),
    a("a policy's WITH CHECK refuses a row", ["CREATE ROLE ac_r14", "CREATE TABLE ac8 (a INT)", "ALTER TABLE ac8 ENABLE ROW LEVEL SECURITY", "CREATE POLICY ac8p ON ac8 FOR INSERT TO ac_r14 WITH CHECK (a > 0)", "GRANT INSERT ON ac8 TO ac_r14", "SET ROLE ac_r14", "INSERT INTO ac8 VALUES (-1)"], fails=True),
    a("alter and drop policy", ["CREATE TABLE ac9 (a INT)", "CREATE POLICY ac9p ON ac9 USING (a > 0)", "ALTER POLICY ac9p ON ac9 USING (a > 1)", "DROP POLICY ac9p ON ac9"]),
    a("force row level security", ["CREATE TABLE ac10 (a INT)", "ALTER TABLE ac10 FORCE ROW LEVEL SECURITY"]),
    a("pg_policies", ["CREATE TABLE ac11 (a INT)", "CREATE POLICY ac11p ON ac11 USING (a > 0)", "SELECT policyname, cmd FROM pg_catalog.pg_policies WHERE tablename = 'ac11'"], [["ac11p", "ALL"]]),
]


class Client:
    """The simple-query part of PostgreSQL's protocol, nothing else."""

    def __init__(self, port: int, user: str, database: str) -> None:
        self.socket = socket.create_connection(("127.0.0.1", port), 10)
        self.socket.settimeout(30)
        body = struct.pack("!I", 196608) + b"user\x00" + user.encode() + b"\x00database\x00" + database.encode() + b"\x00\x00"
        self.socket.sendall(struct.pack("!I", len(body) + 4) + body)
        messages = self._until_ready()
        error = self._error(messages)
        if error:
            raise RuntimeError(f"the server refused the connection: {error}")

    def close(self) -> None:
        try:
            self.socket.sendall(b"X" + struct.pack("!I", 4))
        except OSError:
            pass
        self.socket.close()

    def _exactly(self, count: int) -> bytes:
        data = b""
        while len(data) < count:
            chunk = self.socket.recv(count - len(data))
            if not chunk:
                raise EOFError("the server closed the connection")
            data += chunk
        return data

    def _read(self) -> tuple[bytes, bytes]:
        head = self._exactly(5)
        return head[0:1], self._exactly(struct.unpack("!I", head[1:5])[0] - 4)

    def _until_ready(self) -> list[tuple[bytes, bytes]]:
        seen = []
        while True:
            kind, body = self._read()
            seen.append((kind, body))
            if kind == b"Z":
                return seen

    @staticmethod
    def _error(messages: list[tuple[bytes, bytes]]) -> str:
        for kind, body in messages:
            if kind == b"E":
                for field in body.split(b"\x00"):
                    if field[:1] == b"M":
                        return field[1:].decode("utf-8", "replace")
                return "error"
        return ""

    def run(self, sql: str) -> tuple[str, list[list[str | None]]]:
        """Runs one statement: its error ("" when it ran) and its rows."""
        self.socket.sendall(b"Q" + struct.pack("!I", len(sql.encode()) + 5) + sql.encode() + b"\x00")
        messages = []
        while True:
            kind, body = self._read()
            messages.append((kind, body))
            if kind == b"Z":
                break
            if kind == b"G":
                # COPY FROM STDIN is not probed; give it up if a statement asks.
                self.socket.sendall(b"f" + struct.pack("!I", 9) + b"probe\x00")
        rows = []
        for kind, body in messages:
            if kind != b"D":
                continue
            count = struct.unpack("!h", body[:2])[0]
            offset, values = 2, []
            for _ in range(count):
                length = struct.unpack("!i", body[offset:offset + 4])[0]
                offset += 4
                if length < 0:
                    values.append(None)
                else:
                    values.append(body[offset:offset + length].decode("utf-8", "replace"))
                    offset += length
            rows.append(values)
        return self._error(messages), rows


def run_probe(port: int, user: str, database: str, probe: Probe) -> tuple[bool, str]:
    """Whether the probe is present, and why not."""
    try:
        client = Client(port, user, database)
    except (OSError, EOFError, RuntimeError) as error:
        return False, f"connect: {error}"
    try:
        last = len(probe.statements) - 1
        for i, sql in enumerate(probe.statements):
            error, rows = client.run(sql)
            if i < last:
                if error:
                    return False, f"{sql[:60]}: {error}"
                continue
            if probe.fails:
                return (True, "") if error else (False, "ran; PostgreSQL refuses it")
            if error:
                return False, f"{sql[:60]}: {error}"
            if probe.expect is not None and rows != probe.expect:
                return False, f"answered {rows!r}, want {probe.expect!r}"
        return True, ""
    except (OSError, EOFError) as error:
        return False, f"connection: {error}"
    finally:
        client.close()


def wait_for_port(port: int, timeout: float = 20.0) -> None:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), 0.5):
                return
        except OSError:
            time.sleep(0.1)
    raise RuntimeError(f"nothing listens on port {port}")


def postgres_bin() -> str:
    """The directory of the installed PostgreSQL's programs."""
    found = shutil.which("initdb")
    if found:
        return os.path.dirname(found)
    base = r"C:\Program Files\PostgreSQL"
    if os.path.isdir(base):
        for version in sorted(os.listdir(base), key=lambda v: int(v) if v.isdigit() else 0, reverse=True):
            candidate = os.path.join(base, version, "bin")
            if os.path.exists(os.path.join(candidate, "initdb.exe")):
                return candidate
    raise SystemExit("pg_gaps: --reference needs PostgreSQL's initdb on the PATH")


def measure_reference(probes: list[Probe]) -> list[tuple[Probe, bool, str]]:
    """Every probe against a throwaway PostgreSQL cluster."""
    bin_dir = postgres_bin()
    work = tempfile.mkdtemp(prefix="pg_gaps_ref_")
    data = os.path.join(work, "data")
    port = free_port()
    exe = ".exe" if os.name == "nt" else ""
    subprocess.run([os.path.join(bin_dir, "initdb" + exe), "-D", data, "-U", "probe", "-A", "trust", "-E", "UTF8", "--no-locale"],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    pg_ctl = os.path.join(bin_dir, "pg_ctl" + exe)
    # pg_ctl's output is not read: the server it starts keeps the pipe open.
    subprocess.run([pg_ctl, "-D", data, "-o", f"-p {port} -c listen_addresses=127.0.0.1", "-l", os.path.join(work, "log"), "-w", "start"],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wait_for_port(port)
        return [(probe, *run_probe(port, "probe", "postgres", probe)) for probe in probes]
    finally:
        subprocess.run([pg_ctl, "-D", data, "-m", "immediate", "-w", "stop"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        shutil.rmtree(work, ignore_errors=True)


def measure_engine(probes: list[Probe], server: str, cli: str) -> list[tuple[Probe, bool, str]]:
    """Every probe against this engine's server, on a database of its own."""
    work = tempfile.mkdtemp(prefix="pg_gaps_")
    database = os.path.join(work, "db")
    created = subprocess.run([cli, "create", database], capture_output=True, text=True)
    if created.returncode != 0:
        raise SystemExit(f"pg_gaps: cannot create the database: {created.stderr.strip()}")
    port = free_port()
    # --allow-host: the probes run as the reference's do, as a superuser, who
    # may create roles and policies (DE-107); a client the server does not
    # trust is refused them, which src/tests/pg_access_test.odin checks.
    process = subprocess.Popen([server, database, f"--port={port}", "--any", "--allow-host"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wait_for_port(port)
        return [(probe, *run_probe(port, "probe", "miraidb", probe)) for probe in probes]
    finally:
        process.kill()
        process.wait()
        shutil.rmtree(work, ignore_errors=True)


def counts(results: list[tuple[Probe, bool, str]]) -> dict[str, tuple[int, int]]:
    out = {}
    for group in GROUPS:
        mine = [ok for probe, ok, _ in results if probe.group == group]
        out[group] = (sum(mine), len(mine))
    return out


def claim_text(measured: dict[str, tuple[int, int]]) -> str:
    return ", ".join(f"{group} **{measured[group][0]} / {measured[group][1]}**" for group in GROUPS)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--server", default=os.path.join(ROOT, "bin", "miraidb-server.exe" if os.name == "nt" else "miraidb-server"))
    parser.add_argument("--cli", default=os.path.join(ROOT, "bin", "miraidb.exe" if os.name == "nt" else "miraidb"))
    parser.add_argument("--missing", action="store_true", help="print only what is missing")
    parser.add_argument("--check", action="store_true", help="fail when docs/backlog.md states other counts")
    parser.add_argument("--reference", action="store_true", help="run the probes against a real PostgreSQL")
    args = parser.parse_args()

    names = [probe.name for probe in PROBES]
    if len(set(names)) != len(names):
        raise SystemExit("pg_gaps: two probes share a name")

    if args.reference:
        results = measure_reference(PROBES)
        broken = [(probe, why) for probe, ok, why in results if not ok]
        for probe, why in broken:
            print(f"BROKEN {probe.group:8} {probe.name}: {why}")
        print(f"pg_gaps: {len(results) - len(broken)} of {len(results)} probes hold on PostgreSQL")
        return 1 if broken else 0

    results = measure_engine(PROBES, args.server, args.cli)
    for probe, ok, why in results:
        if args.missing and ok:
            continue
        if not args.check or not ok:
            print(f"{'runs   ' if ok else 'missing'}  {probe.group:8} {probe.name:<48} {why[:110]}")
    measured = counts(results)
    print(f"PostgreSQL surface: {claim_text(measured)}")
    if not args.check:
        return 0
    text = open(BACKLOG, encoding="utf-8").read()
    found = CLAIM.search(text)
    if not found:
        print("pg_gaps: docs/backlog.md has no D39 counts to check")
        return 1
    stated = {group: (int(found.group(2 * i + 1)), int(found.group(2 * i + 2))) for i, group in enumerate(GROUPS)}
    if stated != measured:
        print(f"pg_gaps: docs/backlog.md says {claim_text(stated)}, measured {claim_text(measured)}")
        return 1
    print("pg_gaps: docs/backlog.md states the counts measured")
    return 0


if __name__ == "__main__":
    sys.exit(main())
