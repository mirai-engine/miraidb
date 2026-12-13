#!/usr/bin/env python3
"""Runs the CLI under AddressSanitizer with the Windows heap intercepted.

Odin's heap allocator calls HeapAlloc/HeapFree, which AddressSanitizer does not
watch on Windows by default, so a use-after-free of heap memory went unseen:
`tx_commit` cleared a flag through a transaction `tx_discard` had already freed,
and the only symptom was a process that died about once in ten commits with no
message. `ASAN_OPTIONS=windows_hook_rtl_allocators=true` makes the sanitizer hook
the heap, and that bug is reported on the first run.

This gate builds the CLI with `-sanitize:address`, replays the differential
corpus (its setup, then every query) plus writes, a reopen and a compaction,
one process per statement as the CLI is used, and fails on any report.

    python scripts/asan_smoke.py
"""

import argparse
import errno
import os
import shutil
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import differential  # noqa: E402  (the corpus lives there)

WORK = os.path.join(ROOT, "_asan_smoke")


def windows_path(path: str) -> str:
    """A Windows binary cannot open /mnt/c/...; it wants C:/..."""
    if path.startswith("/mnt/") and len(path) > 7 and path[6] == "/":
        return f"{path[5].upper()}:/{path[7:]}"
    return path


def build_paths(odin: str) -> tuple[str, str]:
    """Where the sanitized CLI lands, and the `-out:` to ask for.

    A Windows compiler run from another system (WSL, git-bash) still produces a
    Windows executable, so both follow the compiler rather than the host: with
    `odin` from PATH on Linux the answer is an ELF file and the path as it is,
    and with odin.exe it is `miraidb-asan.exe` and a Windows path.
    """
    windows = os.name == "nt" or os.path.basename(odin).lower().startswith("odin.exe")
    binary = os.path.join(ROOT, "bin", "miraidb-asan" + (".exe" if windows else ""))
    return binary, windows_path(binary) if windows else binary

LAUNCH_TRIES = 5
# How many launches Windows refused and were tried again, for the summary line.
refused = 0


def launch(command: list[str], env: dict[str, str]) -> subprocess.CompletedProcess:
    """Run `command`, trying again when the system would not start it.

    Run from WSL, a Windows executable starts through the handler WSL registers
    for them (binfmt_misc's WSLInterop). Something on the machine clears that
    handler now and then (another distribution's shutdown does) and it is
    registered again; a launch in between is refused with ENOEXEC ("Exec format
    error"). This gate starts the CLI some 260 times, one process per statement,
    so it is the one that lands in that gap: once in a CI run, at a different
    statement each time. The process never started, so it has nothing a
    sanitizer could have reported, and trying again loses nothing; a crash or a
    report of the binary itself is an exit code and a stderr, which this does
    not touch. The tries wait 5 s in all, longer than a gap has lasted.
    """
    global refused
    for attempt in range(LAUNCH_TRIES):
        try:
            return subprocess.run(command, cwd=ROOT, env=env, capture_output=True,
                                  encoding="utf-8", errors="replace")
        except OSError as error:
            if error.errno != errno.ENOEXEC or attempt == LAUNCH_TRIES - 1:
                raise
            refused += 1
            time.sleep(0.5 * (attempt + 1))
    raise AssertionError("unreachable")


EXTRA = [
    "UPDATE nums SET m = m * 2 WHERE n = 1",
    "DELETE FROM emp WHERE id = 6",
    "INSERT INTO kv (k, v) VALUES ('c', 3) ON CONFLICT(k) DO UPDATE SET v = excluded.v",
    "CREATE INDEX by_dept ON emp (dept)",
    "BEGIN; INSERT INTO dept (id, name) VALUES (9, 'x'); ROLLBACK",
    "SELECT dept, count(*) FROM emp GROUP BY dept ORDER BY dept",
]


# ASAN_EXIT is the exit code the sanitizer is told to end a process with.
ASAN_EXIT = 86


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--odin", default=os.environ.get("ODIN", "odin"))
    args = parser.parse_args()
    binary, output = build_paths(args.odin)

    built = subprocess.run(
        [args.odin, "build", "src/cli", "-debug", "-sanitize:address", f"-out:{output}"],
        cwd=ROOT, capture_output=True, text=True,
    )
    if built.returncode != 0:
        print("asan_smoke: build failed\n" + built.stdout + built.stderr)
        return 1
    if not os.path.exists(binary):
        print(f"asan_smoke: the build left no binary at {binary}")
        return 1

    env = dict(os.environ)
    # The sanitizer's own exit code, so its finding is told from a statement
    # that failed (1): the text alone was checked, and a run that died some
    # other way passed (AUDIT-16 QA-1).
    env["ASAN_OPTIONS"] = f"windows_hook_rtl_allocators=true:halt_on_error=1:exitcode={ASAN_EXIT}"
    shutil.rmtree(WORK, ignore_errors=True)
    os.makedirs(WORK)
    database = os.path.join(WORK, "db")
    if binary.endswith(".exe"):
        database = windows_path(database)

    # A binary that cannot start reports nothing that looks like a sanitizer
    # finding, so the run would pass while proving nothing: this one statement
    # has to answer.
    smoke = launch([binary, "sql", database, "SELECT 1 AS one", "--json"], env)
    if smoke.returncode != 0 or "1" not in smoke.stdout:
        print(f"asan_smoke: the sanitized CLI did not run\n{smoke.stdout}{smoke.stderr}"[:4000])
        return 1
    statements = differential.SETUP + [q if isinstance(q, str) else q[0] for q in differential.QUERIES] + EXTRA
    reports = []
    for statement in statements:
        done = launch([binary, "sql", database, statement], env)
        if "AddressSanitizer" in done.stderr or done.returncode not in (0, 1):
            reports.append(f"{statement}\nexit {done.returncode}\n{done.stderr[:4000]}")
    for command in (["check", database], ["compact", database], ["check", database]):
        done = launch([binary, *command], env)
        if "AddressSanitizer" in done.stderr or done.returncode not in (0, 1):
            reports.append(f"{' '.join(command)}\nexit {done.returncode}\n{done.stderr[:4000]}")
    shutil.rmtree(WORK, ignore_errors=True)

    if reports:
        print(f"asan_smoke: {len(reports)} report(s); the first:\n{reports[0]}")
        return 1
    again = f" ({refused} launch(es) refused by the system and tried again)" if refused else ""
    print(f"asan_smoke: {len(statements) + 3} commands under AddressSanitizer, no report{again}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
