#!/usr/bin/env python3
"""Crashes and locks shared with SQLite on one file (R2.2, DE-59).

Each side is a child Python process on the facade (sqlite3_miraidb loaded as
CPython's SQLite) or on the SQLite the interpreter ships, as in
sqlite_processes.py. The checks:

  * the facade killed at points along a commit: SQLite opens the file whole
    (integrity_check) with all of the commit or none of it;
  * SQLite killed in a transaction that spilled its cache, so its journal has
    several headers: the facade reads and writes the file as it was before
    that transaction, and SQLite agrees afterwards;
  * a SQLite connection in WAL mode: the facade reads its commits and refuses
    to write the file ("database is locked") while the WAL is there;
  * a SQLite reader with an open transaction: the facade's commit waits its
    busy timeout and answers "database is locked", the reader keeps reading,
    and the commit goes through once the reader is done.

Exit code 0 means every check held.

    python scripts/sqlite_crash_cross.py [path/to/sqlite3_miraidb.dll]
"""

from __future__ import annotations

import os
import sqlite3
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from python_sqlite3 import stage  # noqa: E402
from sqlite_processes import Side, expect, facade_libversion  # noqa: E402

ROWS = 2000
KILLS = 12


def fill(path: str) -> None:
    for suffix in ("", "-journal", "-wal", "-shm"):
        if os.path.exists(path + suffix):
            os.remove(path + suffix)
    cx = sqlite3.connect(path)
    cx.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
    cx.executemany("INSERT INTO t VALUES (?, ?)", [(i, f"original {i} " + "x" * 300) for i in range(ROWS)])
    cx.commit()
    cx.close()


def look(path: str) -> tuple[str, int, int]:
    """integrity_check, rows still original, rows changed: as SQLite sees it."""
    cx = sqlite3.connect(path)
    try:
        check = cx.execute("PRAGMA integrity_check").fetchone()[0]
        original = cx.execute("SELECT count(*) FROM t WHERE v LIKE 'original%'").fetchone()[0]
        changed = cx.execute("SELECT count(*) FROM t WHERE v LIKE 'changed%'").fetchone()[0]
    finally:
        cx.close()
    return check, original, changed


def killed_facade(failures: list[str], work: str, staged: str) -> int:
    path = os.path.join(work, "killed_facade.db")
    fill(path)
    timer = Side("facade (timed)", path, staged)
    started = time.perf_counter()
    expect(failures, "facade times one commit", timer.run("UPDATE t SET v = 'changed ' || id"))
    took = time.perf_counter() - started
    timer.close()
    landed = torn = 0
    for k in range(KILLS):
        fill(path)
        side = Side("facade (killed)", path, staged)
        side.process.stdin.write('"UPDATE t SET v = \'changed \' || id"\n')
        side.process.stdin.flush()
        delay = 1.5 * took * k / KILLS
        time.sleep(delay)
        side.process.kill()
        side.process.wait(timeout=30)
        if os.path.exists(path + "-journal") and os.path.getsize(path + "-journal") > 0:
            torn += 1
        check, original, changed = look(path)
        if check != "ok" or (original, changed) not in ((ROWS, 0), (0, ROWS)):
            failures.append(f"facade killed after {delay:.3f}s: integrity {check}, {original} original rows, {changed} changed")
        if changed == ROWS:
            landed += 1
    if torn == 0:
        failures.append(f"no kill of the facade fell inside a commit (one takes {took:.3f}s)")
    return landed, torn


def killed_sqlite(failures: list[str], work: str, staged: str) -> int:
    path = os.path.join(work, "killed_sqlite.db")
    fill(path)
    side = Side("SQLite (killed)", path, None)
    expect(failures, "SQLite shrinks its cache", side.run("PRAGMA cache_size = 5"))
    expect(failures, "SQLite begins", side.run("BEGIN"))
    expect(failures, "SQLite updates past its cache", side.run("UPDATE t SET v = 'changed ' || id"))
    side.process.kill()
    side.process.wait(timeout=30)
    journal = open(path + "-journal", "rb").read() if os.path.exists(path + "-journal") else b""
    magic = bytes([0xD9, 0xD5, 0x05, 0xF9, 0x20, 0xA1, 0x63, 0xD7])
    headers = sum(1 for at in range(0, len(journal), 512) if journal[at:at + 8] == magic)
    if headers < 2:
        failures.append(f"SQLite killed: its journal has {headers} header(s); the check needs a cache spill")
    facade = Side("facade (after SQLite)", path, staged)
    expect(failures, "facade reads the file before the transaction",
           facade.run("SELECT count(*) FROM t WHERE v LIKE 'changed%'"), [[0]])
    expect(failures, "facade writes the file", facade.run(f"INSERT INTO t VALUES ({ROWS}, 'original after')"))
    facade.close()
    check, original, changed = look(path)
    if check != "ok" or original != ROWS + 1 or changed != 0:
        failures.append(f"SQLite killed, facade wrote: integrity {check}, {original} original rows, {changed} changed")
    return headers


def foreign_wal(failures: list[str], work: str, staged: str) -> None:
    path = os.path.join(work, "foreign_wal.db")
    fill(path)
    sqlite = Side("SQLite (WAL)", path, None)
    expect(failures, "SQLite turns to WAL", sqlite.run("PRAGMA journal_mode = WAL"), [["wal"]])
    expect(failures, "SQLite commits into its WAL", sqlite.run(f"INSERT INTO t VALUES ({ROWS}, 'original in the wal')"))
    facade = Side("facade (WAL beside)", path, staged)
    expect(failures, "facade reads the WAL's commit", facade.run("SELECT count(*) FROM t"), [[ROWS + 1]])
    expect(failures, "facade does not write under the WAL",
           facade.run(f"INSERT INTO t VALUES ({ROWS + 1}, 'original from the facade')"), error="database is locked")
    expect(failures, "SQLite still reads its rows", sqlite.run("SELECT count(*) FROM t"), [[ROWS + 1]])
    facade.close()
    sqlite.close()
    check, original, changed = look(path)
    if check != "ok" or original != ROWS + 1:
        failures.append(f"foreign WAL: integrity {check}, {original} original rows")


def open_reader(failures: list[str], work: str, staged: str) -> float:
    path = os.path.join(work, "open_reader.db")
    fill(path)
    reader = Side("SQLite (reader)", path, None)
    facade = Side("facade (writer)", path, staged, timeout=0.2)
    expect(failures, "reader begins", reader.run("BEGIN"))
    expect(failures, "reader reads", reader.run("SELECT count(*) FROM t"), [[ROWS]])
    started = time.perf_counter()
    expect(failures, "facade's commit waits out its busy timeout",
           facade.run(f"INSERT INTO t VALUES ({ROWS}, 'original late')"), error="database is locked")
    waited = time.perf_counter() - started
    if waited > 2.0:
        failures.append(f"open reader: the facade waited {waited:.2f}s for a 0.2s busy timeout")
    expect(failures, "reader keeps reading its snapshot", reader.run("SELECT count(*) FROM t"), [[ROWS]])
    expect(failures, "reader's file is whole", reader.run("PRAGMA integrity_check"), [["ok"]])
    expect(failures, "reader ends", reader.run("COMMIT"))
    expect(failures, "facade commits now", facade.run(f"INSERT INTO t VALUES ({ROWS}, 'original late')"))
    expect(failures, "reader sees it", reader.run("SELECT count(*) FROM t"), [[ROWS + 1]])
    facade.close()
    reader.close()
    return waited


def main() -> int:
    facade = sys.argv[1] if len(sys.argv) > 1 else os.path.join("bin", "sqlite3_miraidb.dll")
    if not os.path.exists(facade):
        print(f"sqlite crash cross: no facade at {facade}")
        return 1
    failures: list[str] = []
    with tempfile.TemporaryDirectory() as staged, tempfile.TemporaryDirectory() as work:
        stage(os.path.abspath(facade), staged)
        probe = Side("facade (probe)", os.path.join(work, "probe.db"), staged)
        if probe.version != facade_libversion(facade):
            failures.append(f"the facade side loaded SQLite {probe.version}, not the facade")
        probe.close()
        landed, torn = killed_facade(failures, work, staged)
        headers = killed_sqlite(failures, work, staged)
        foreign_wal(failures, work, staged)
        waited = open_reader(failures, work, staged)
    for line in failures:
        print(line)
    print(
        f"sqlite crash cross: {KILLS} kills of the facade ({torn} inside a commit, {landed} after it), "
        f"a SQLite journal of {headers} headers, a foreign WAL, a reader held {waited:.2f}s; "
        f"{len(failures)} problem(s)"
    )
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
