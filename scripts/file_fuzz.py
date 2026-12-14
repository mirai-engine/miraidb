#!/usr/bin/env python3
"""Fuzz the native database files: a damaged file must never take the process down.

The harness builds three databases with the CLI -- one held in its commit log,
one with a snapshot and log records after it, one with paged tables and their
index files -- and then, case by case, copies one of them, damages one of its
files (flipped bytes, a zeroed range, a cut, a duplicated chunk, a header field
set to an extreme) and runs the CLI over the copy: `check`, `PRAGMA
integrity_check`, a read and a write. The engine may refuse the database with an
error, or open what it can; it may not crash, hang or answer with a panic
(AUDIT-14 Q6, DE-40):

    python3 scripts/file_fuzz.py --seconds 60
    python3 scripts/file_fuzz.py --cases 500 --seed 7

Exit code 0 means every case ended with an answer or an error.
"""

from __future__ import annotations

import argparse
import os
import random
import re
import shutil
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CRASH = re.compile(r"panic|Illegal instruction|Segmentation|assertion|bad free|stack trace|runtime error", re.IGNORECASE)
# A clean refusal exits 1 (the CLI's error); anything else is a crash: Windows
# reports an access violation as 0xC0000005 and an overflow as 0xC00000FD.
CLEAN_EXITS = (0, 1)

SETUP = [
    "CREATE TABLE a (id INTEGER PRIMARY KEY, v TEXT UNIQUE, n REAL)",
    "CREATE INDEX a_n ON a (n)",
    "CREATE TABLE b (k TEXT PRIMARY KEY, a_id INTEGER REFERENCES a (id), blob BLOB)",
    "INSERT INTO a (v, n) SELECT 'x' || value, value * 1.5 FROM generate_series(1, 300)",
    "INSERT INTO b SELECT 'k' || value, value, randomblob(40) FROM generate_series(1, 120)",
    "UPDATE a SET n = n + 1 WHERE id % 7 = 0",
    "DELETE FROM a WHERE id % 11 = 0 AND id NOT IN (SELECT a_id FROM b)",
    "CREATE VIEW big AS SELECT * FROM a WHERE n > 100",
]
AFTER_SNAPSHOT = [
    "INSERT INTO a (v, n) SELECT 'y' || value, value FROM generate_series(1, 50)",
    "ALTER TABLE b ADD COLUMN note TEXT",
    "UPDATE b SET note = 'n' || k WHERE rowid % 3 = 0",
]
PROBES = [
    ["check"],
    ["sql", "PRAGMA integrity_check"],
    ["sql", "SELECT count(*), sum(n), max(v) FROM a"],
    ["sql", "SELECT count(*) FROM b JOIN a ON a.id = b.a_id WHERE a.n > 10"],
    ["sql", "INSERT INTO a (v, n) VALUES ('after damage', 1)"],
]


def cli(binary: str, args: list[str], database: str, timeout: float, flags: list[str] = ()) -> tuple[int | None, str]:
    command = [binary, args[0], *flags, database, *args[1:]]
    try:
        done = subprocess.run(command, cwd=ROOT, capture_output=True, timeout=timeout, encoding="utf-8", errors="replace")
    except subprocess.TimeoutExpired:
        return None, "timed out"
    return done.returncode, done.stdout + done.stderr


def build(binary: str, path: str, paged: bool, snapshot: bool) -> None:
    shutil.rmtree(path, ignore_errors=True)
    flags = ["--paged"] if paged else []
    for statement in SETUP:
        code, output = cli(binary, ["sql", statement], path, 60, flags)
        if code != 0:
            raise SystemExit(f"file fuzz: setup failed on {statement!r}: {output.strip()}")
    if snapshot:
        code, output = cli(binary, ["snapshot"], path, 60)
        if code != 0:
            raise SystemExit(f"file fuzz: snapshot failed: {output.strip()}")
        for statement in AFTER_SNAPSHOT:
            code, output = cli(binary, ["sql", statement], path, 60, flags)
            if code != 0:
                raise SystemExit(f"file fuzz: setup failed on {statement!r}: {output.strip()}")


def damage(rng: random.Random, data: bytearray) -> str:
    if not data:
        data.extend(rng.randbytes(rng.randint(1, 64)))
        return "filled an empty file"
    kind = rng.choice(["flip", "flip", "zero", "cut", "duplicate", "extreme", "header"])
    if kind == "flip":
        count = rng.randint(1, 8)
        for _ in range(count):
            at = rng.randrange(len(data))
            data[at] ^= 1 << rng.randrange(8)
        return f"flipped {count} bit(s)"
    if kind == "zero":
        at = rng.randrange(len(data))
        length = rng.randint(1, min(512, len(data) - at))
        data[at:at + length] = bytes(length)
        return f"zeroed {length} bytes at {at}"
    if kind == "cut":
        at = rng.randrange(len(data))
        del data[at:]
        return f"cut at {at}"
    if kind == "duplicate":
        at = rng.randrange(len(data))
        length = rng.randint(1, min(256, len(data) - at))
        chunk = data[at:at + length]
        data[at:at] = chunk
        return f"duplicated {length} bytes at {at}"
    # A length or a count read from the file set to its largest or smallest.
    width = rng.choice([1, 2, 4, 8])
    span = 64 if kind == "header" else len(data)
    at = rng.randrange(max(1, min(span, len(data)) - width + 1))
    value = rng.choice([b"\xff", b"\x00", b"\x7f", b"\x80"]) * width
    data[at:at + width] = value[: len(data) - at]
    return f"set {width} bytes at {at} to {value[:1].hex()}"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bin", default=os.path.join(ROOT, "bin", "miraidb.exe" if os.name == "nt" else "miraidb"))
    parser.add_argument("--cases", type=int, default=300)
    parser.add_argument("--seconds", type=float, default=0, help="stop after this long, whatever the count")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--timeout", type=float, default=30, help="seconds per CLI call")
    parser.add_argument("--work", default="_file_fuzz")
    args = parser.parse_args()
    if not os.path.isfile(args.bin):
        print(f"file fuzz: no binary at {args.bin}; build first", file=sys.stderr)
        return 1
    work = os.path.join(ROOT, args.work)
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work)
    bases = {
        "log": os.path.join(work, "base_log"),
        "snapshot": os.path.join(work, "base_snapshot"),
        "paged": os.path.join(work, "base_paged"),
    }
    build(args.bin, bases["log"], paged=False, snapshot=False)
    build(args.bin, bases["snapshot"], paged=False, snapshot=True)
    build(args.bin, bases["paged"], paged=True, snapshot=False)
    targets: list[tuple[str, str]] = []
    for name, base in bases.items():
        for directory, _, files in os.walk(base):
            for file in files:
                if file == "lock":
                    continue
                targets.append((name, os.path.relpath(os.path.join(directory, file), base)))
    targets.sort()
    rng = random.Random(args.seed)
    started = time.monotonic()
    problems: list[str] = []
    refused = opened = 0
    case = 0
    scratch = os.path.join(work, "case")
    try:
        while case < args.cases and not (args.seconds and time.monotonic() - started > args.seconds):
            case += 1
            base_name, relative = rng.choice(targets)
            shutil.rmtree(scratch, ignore_errors=True)
            shutil.copytree(bases[base_name], scratch)
            path = os.path.join(scratch, relative)
            with open(path, "rb") as f:
                data = bytearray(f.read())
            what = damage(rng, data)
            with open(path, "wb") as f:
                f.write(data)
            any_open = False
            for probe in PROBES:
                code, output = cli(args.bin, probe, scratch, args.timeout)
                if code is None or code not in CLEAN_EXITS or CRASH.search(output):
                    shown = "hang" if code is None else f"exit {code}"
                    problems.append(f"case {case}: {base_name}/{relative} {what}: {' '.join(probe)}: {shown}: {output.strip()[:300]}")
                    break
                any_open = any_open or code == 0
            if any_open:
                opened += 1
            else:
                refused += 1
    finally:
        shutil.rmtree(work, ignore_errors=True)
    elapsed = time.monotonic() - started
    for problem in problems[:20]:
        print(f"  {problem}")
    print(f"file fuzz: {case} damaged copies of {len(targets)} files in {elapsed:.1f}s, "
          f"{opened} opened, {refused} refused; {len(problems)} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
