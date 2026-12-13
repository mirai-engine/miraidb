#!/usr/bin/env python3
"""auto_vacuum files and files that start in WAL mode, written by the facade (R2.3).

A file with auto_vacuum keeps a pointer-map that SQLite checks and vacuums
by; the facade writes such a file whole with its map
(sqlite_autovacuum_layout). Each mode (FULL, INCREMENTAL) runs a workload in
turns: the facade writes (tables, an index, rows with overflow chains,
deletes), then SQLite checks the file, deletes, vacuums and writes, then the
facade writes again. After every turn SQLite's integrity_check holds, the
file keeps its mode, and both sides read the same rows. A file created with
PRAGMA auto_vacuum through the facade is checked the same way, and so is a
file whose header says WAL with no -wal beside it.

Exit code 0 means every check held.

    python scripts/sqlite_autovacuum.py [path/to/sqlite3_miraidb.dll]
"""

from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from python_sqlite3 import stage  # noqa: E402

CHILD = r"""
import json, sqlite3, sys
path, statements = sys.argv[1], json.loads(sys.argv[2])
out = {"version": sqlite3.sqlite_version}
try:
    c = sqlite3.connect(path, isolation_level=None)
    for sql in statements:
        c.execute(sql)
    out["auto_vacuum"] = c.execute("PRAGMA auto_vacuum").fetchone()[0]
    out["rows"] = c.execute("SELECT count(*), coalesce(sum(length(v)), 0) FROM t").fetchone()
    c.close()
except Exception as error:
    out["err"] = type(error).__name__ + ": " + str(error)[:200]
print(json.dumps(out))
"""

FACADE_TURN = [
    "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, v BLOB)",
    "CREATE INDEX IF NOT EXISTS t_v ON t (length(v))",
    "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 150) "
    "INSERT INTO t (v) SELECT randomblob(200 + (i % 7) * 900) FROM n",
    "DELETE FROM t WHERE id % 5 = 0",
    "UPDATE t SET v = randomblob(3000) WHERE id % 11 = 0",
]

SQLITE_TURN = [
    "DELETE FROM t WHERE id % 3 = 0",
    "PRAGMA incremental_vacuum",
    "INSERT INTO t (v) SELECT randomblob(1500) FROM t LIMIT 40",
]


def run(path: str, statements: list[str], env: dict, cwd: str) -> dict:
    done = subprocess.run([sys.executable, "-c", CHILD, path, json.dumps(statements)], env=env, cwd=cwd,
                          capture_output=True, text=True, timeout=120)
    lines = done.stdout.strip().splitlines()
    if done.returncode != 0 or not lines:
        return {"err": f"exit {done.returncode}: {done.stderr.strip()[-200:]}"}
    return json.loads(lines[-1])


def check(failures: list[str], label: str, path: str, mode: int, got: dict) -> None:
    if "err" in got:
        failures.append(f"{label}: {got['err']}")
        return
    cx = sqlite3.connect(path)
    try:
        integrity = [r[0] for r in cx.execute("PRAGMA integrity_check").fetchall()]
        kept = cx.execute("PRAGMA auto_vacuum").fetchone()[0]
        rows = list(cx.execute("SELECT count(*), coalesce(sum(length(v)), 0) FROM t").fetchone())
    finally:
        cx.close()
    if integrity != ["ok"]:
        failures.append(f"{label}: integrity_check {integrity[:3]}")
    if kept != mode or got.get("auto_vacuum") != mode:
        failures.append(f"{label}: auto_vacuum is {kept} in the file and {got.get('auto_vacuum')} on the side, want {mode}")
    if rows != list(got["rows"]):
        failures.append(f"{label}: SQLite reads {rows}, the side read {got['rows']}")


def main() -> int:
    facade = sys.argv[1] if len(sys.argv) > 1 else os.path.join("bin", "sqlite3_miraidb.dll")
    if not os.path.exists(facade):
        print(f"sqlite autovacuum: no facade at {facade}")
        return 1
    failures: list[str] = []
    turns = 0
    with tempfile.TemporaryDirectory() as staged, tempfile.TemporaryDirectory() as work:
        stage(os.path.abspath(facade), staged)
        on_facade = dict(os.environ, PYTHONPATH=staged + os.pathsep + os.environ.get("PYTHONPATH", ""))
        on_sqlite = dict(os.environ)
        for mode in (1, 2):
            # A file SQLite made with the mode, then turns.
            path = os.path.join(work, f"made_by_sqlite_{mode}.db")
            cx = sqlite3.connect(path)
            cx.execute(f"PRAGMA auto_vacuum = {mode}")
            cx.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v BLOB)")
            cx.commit()
            cx.close()
            for turn in range(3):
                check(failures, f"mode {mode}, facade turn {turn}", path, mode, run(path, FACADE_TURN, on_facade, staged))
                check(failures, f"mode {mode}, SQLite turn {turn}", path, mode, run(path, SQLITE_TURN, on_sqlite, work))
                turns += 2
            # A file the facade makes with the mode: the PRAGMA before the
            # first table, and one after it that SQLite ignores.
            path = os.path.join(work, f"made_by_facade_{mode}.db")
            made = run(path, [f"PRAGMA auto_vacuum = {mode}", *FACADE_TURN, "PRAGMA auto_vacuum = NONE"], on_facade, staged)
            check(failures, f"mode {mode}, made by the facade", path, mode, made)
            check(failures, f"mode {mode}, SQLite after the facade", path, mode, run(path, SQLITE_TURN, on_sqlite, work))
            turns += 2
        # A file whose header says WAL, with no -wal beside it: the facade
        # writes it, and SQLite opens it in WAL mode.
        path = os.path.join(work, "starts_in_wal.db")
        cx = sqlite3.connect(path)
        cx.execute("PRAGMA journal_mode = WAL")
        cx.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v BLOB)")
        cx.commit()
        cx.close()
        if os.path.exists(path + "-wal"):
            failures.append("the WAL file was left after SQLite closed")
        check(failures, "WAL header, facade turn", path, 0, run(path, FACADE_TURN, on_facade, staged))
        check(failures, "WAL header, SQLite turn", path, 0, run(path, SQLITE_TURN[:1] + SQLITE_TURN[2:], on_sqlite, work))
        turns += 2
    for line in failures:
        print(line)
    print(f"sqlite autovacuum: {turns} turns over FULL, INCREMENTAL and a WAL header; {len(failures)} problem(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
