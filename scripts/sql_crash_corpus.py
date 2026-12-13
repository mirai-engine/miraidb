#!/usr/bin/env python3
"""SQL that once crashed the engine, or sat on an edge where it could.

AUDIT-16 wrote these statements to break the engine: integer and float edges,
window frames at the ends of i64, every function with arguments out of range,
and a broad sweep of everyday SQL. Each file in `scripts/sql_crash_cases/` is
run through `miraidb repl --memory`, its statements separated by `----` lines;
a block on several lines is sent as one line.

The gate only asks that the engine answers: every statement gets its prompt
back and the process ends with code 0, within the time limit. An error message
is an answer. A missing binary fails the gate; it cannot be skipped.

A statement whose answer is huge asks for its length instead: the gate keeps
the repl's output, and printf('%999999999d', 1) printed 3 GB of table, which the
kernel answered by killing the gate under WSL.

    python scripts/sql_crash_corpus.py [--binary bin/miraidb.exe]
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys

from binpath import binary_path

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CASES = os.path.join(ROOT, "scripts", "sql_crash_cases")
CHUNK = 400
# A chunk takes ~45 s on the slowest file: printf('%999999999d') builds a
# 1 GB string (27 s, its length is what is printed) and an unbounded recursive CTE under LIMIT runs to its cap
# (~6 s each, DE-65). The limit leaves room for a slower machine.
TIMEOUT_S = 300
PROMPT = re.compile(r"miraidb\*?> ")


def statements(path: str) -> list[str]:
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    return [block.strip().replace("\n", " ") for block in text.split("\n----\n") if block.strip()]


def run_file(binary: str, path: str) -> list[str]:
    """Run one file; return a line for each statement the engine did not answer."""
    stmts = statements(path)
    failures: list[str] = []
    i = 0
    while i < len(stmts):
        chunk = stmts[i : i + CHUNK]
        script = ("\n".join(chunk) + "\n.quit\n").encode("utf-8")
        try:
            proc = subprocess.run(
                [binary, "repl", "--memory", "x"],
                input=script,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                timeout=TIMEOUT_S,
                cwd=ROOT,
            )
            out = proc.stdout.decode("utf-8", "replace")
            code: int | str = proc.returncode
        except subprocess.TimeoutExpired as err:
            out = (err.stdout or b"").decode("utf-8", "replace")
            code = "timeout"
        answered = len(PROMPT.split(out)) - 1
        if code == 0 and answered >= len(chunk):
            i += len(chunk)
            continue
        # The prompt of the statement that did not come back is the last one seen.
        bad = i + max(answered - 1, 0)
        tail = PROMPT.split(out)[-1].strip()[:300]
        failures.append(f"{os.path.basename(path)} #{bad} (exit {code}): {stmts[bad][:200]}\n    {tail}")
        i = bad + 1
    return failures


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--binary", default=binary_path("miraidb"))
    args = parser.parse_args()
    if not os.path.isfile(args.binary):
        print(f"sql_crash_corpus: {args.binary} is missing; build it with scripts/build.py", file=sys.stderr)
        return 1
    files = sorted(f for f in os.listdir(CASES) if f.endswith(".txt"))
    if not files:
        print(f"sql_crash_corpus: no cases in {CASES}", file=sys.stderr)
        return 1
    total = 0
    failures: list[str] = []
    for name in files:
        path = os.path.join(CASES, name)
        total += len(statements(path))
        failures += run_file(args.binary, path)
    for line in failures:
        print(f"CRASH {line}")
    print(f"sql_crash_corpus: {total} statements in {len(files)} files, {len(failures)} not answered")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
