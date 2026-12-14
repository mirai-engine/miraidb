#!/usr/bin/env python3
"""SQLite files with virtual tables, opened and written by the facade (DE-80, DE-89).

SQLite writes a file with an FTS5 table, an R*Tree and a plain table. The
facade opens it (a virtual table's row in sqlite_master has no b-tree: its
rootpage is 0, and reading page 0 as a tree refused every such file), writes
the plain table, and copies the database with VACUUM INTO, which through the
SQLite face writes a SQLite file. SQLite then opens the file and the copy:
integrity_check holds, the FTS5 table answers MATCH, the R*Tree answers a box
query, and the plain table holds what the facade wrote.

The facade does not run the FTS5 and R*Tree modules on these tables yet: their
rows live in their shadow tables, which it keeps as plain tables, so a write to
the virtual table itself is SQLite's to do (DE-91).

    python scripts/sqlite_virtual_files.py [path/to/sqlite3_miraidb.dll]

Exit code 0 means every check held.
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
out = {"rows": []}
try:
    c = sqlite3.connect(path, isolation_level=None)
    for sql in statements:
        out["rows"].append([list(r) for r in c.execute(sql).fetchall()])
    c.close()
except Exception as error:
    out["err"] = type(error).__name__ + ": " + str(error)[:300]
print(json.dumps(out))
"""


def run(path: str, statements: list[str], env: dict, cwd: str) -> dict:
    done = subprocess.run([sys.executable, "-c", CHILD, path, json.dumps(statements)], env=env, cwd=cwd,
                          capture_output=True, text=True, timeout=120)
    lines = done.stdout.strip().splitlines()
    if done.returncode != 0 or not lines:
        return {"err": f"exit {done.returncode}: {done.stderr.strip()[-300:]}"}
    return json.loads(lines[-1])


def sqlite_checks(failures: list[str], label: str, path: str, plain_rows: int) -> None:
    try:
        cx = sqlite3.connect(path)
        integrity = [r[0] for r in cx.execute("PRAGMA integrity_check").fetchall()]
        matched = cx.execute("SELECT rowid FROM ft WHERE ft MATCH 'hello' ORDER BY rowid").fetchall()
        boxes = cx.execute("SELECT id FROM rt WHERE x0 <= 3 AND x1 >= 3 ORDER BY id").fetchall()
        plain = cx.execute("SELECT count(*) FROM plain").fetchone()[0]
        fts_integrity = cx.execute("INSERT INTO ft(ft) VALUES ('integrity-check')").rowcount
        cx.close()
    except Exception as error:
        failures.append(f"{label}: SQLite cannot use the file: {type(error).__name__}: {error}")
        return
    if integrity != ["ok"]:
        failures.append(f"{label}: integrity_check {integrity[:3]}")
    if matched != [(1,), (3,)]:
        failures.append(f"{label}: FTS5 MATCH answered {matched}")
    if boxes != [(1,), (2,)]:
        failures.append(f"{label}: the R*Tree answered {boxes}")
    if plain != plain_rows:
        failures.append(f"{label}: plain holds {plain} rows, the facade wrote {plain_rows}")
    del fts_integrity


def main() -> int:
    facade = sys.argv[1] if len(sys.argv) > 1 else os.path.join("bin", "sqlite3_miraidb.dll")
    if not os.path.exists(facade):
        print(f"sqlite virtual files: no facade at {facade}")
        return 1
    failures: list[str] = []
    with tempfile.TemporaryDirectory() as staged, tempfile.TemporaryDirectory() as work:
        stage(os.path.abspath(facade), staged)
        on_facade = dict(os.environ, PYTHONPATH=staged + os.pathsep + os.environ.get("PYTHONPATH", ""))
        path = os.path.join(work, "virtual.db")
        copy = os.path.join(work, "copy.db")
        cx = sqlite3.connect(path)
        cx.execute("CREATE TABLE plain (id INTEGER PRIMARY KEY, v TEXT)")
        cx.execute("INSERT INTO plain (v) VALUES ('a'), ('b')")
        cx.execute("CREATE VIRTUAL TABLE ft USING fts5(body)")
        cx.executemany("INSERT INTO ft (rowid, body) VALUES (?, ?)", [(1, "hello world"), (2, "other words"), (3, "hello again")])
        cx.execute("CREATE VIRTUAL TABLE rt USING rtree(id, x0, x1)")
        cx.executemany("INSERT INTO rt VALUES (?, ?, ?)", [(1, 0, 5), (2, 2, 4), (3, 7, 9)])
        cx.commit()
        cx.close()
        got = run(path, [
            "SELECT count(*) FROM plain",
            "INSERT INTO plain (v) VALUES ('from the facade')",
            "UPDATE plain SET v = v || '!' WHERE id = 1",
            "SELECT type, name, rootpage FROM sqlite_master WHERE name IN ('ft', 'rt') ORDER BY name",
            f"VACUUM INTO '{copy}'",
        ], on_facade, staged)
        if "err" in got:
            failures.append(f"the facade: {got['err']}")
        else:
            if got["rows"][0] != [[2]]:
                failures.append(f"the facade read {got['rows'][0]} rows of plain, want 2")
            if got["rows"][3] != [["table", "ft", 0], ["table", "rt", 0]]:
                failures.append(f"the facade lists the virtual tables as {got['rows'][3]}")
        sqlite_checks(failures, "the file the facade wrote", path, 3)
        if not os.path.isfile(copy):
            failures.append("VACUUM INTO through the facade wrote no file")
        else:
            with open(copy, "rb") as f:
                if f.read(16) != b"SQLite format 3\x00":
                    failures.append("VACUUM INTO through the facade wrote something that is not a SQLite file")
            sqlite_checks(failures, "the VACUUM INTO copy", copy, 3)
        refused = run(path, [f"VACUUM INTO '{copy}'"], on_facade, staged)
        if "err" not in refused or "already exists" not in refused["err"]:
            failures.append(f"VACUUM INTO over an existing file answered {refused}")
    for line in failures:
        print(line)
    print(f"sqlite virtual files: FTS5 and R*Tree through the facade and VACUUM INTO; {len(failures)} problem(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
