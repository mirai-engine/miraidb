#!/usr/bin/env python3
"""Run every gate in one command: build, tests, conformance, smokes, vet, docs.

    python3 scripts/ci.py
    python3 scripts/ci.py --skip-dll          # leave out the DLL smokes on purpose
    python3 scripts/ci.py --odin /path/to/odin --windows-python /path/to/python.exe
    python3 scripts/ci.py --linux-odin /opt/odin/odin   # under WSL: the Linux gates too
    python3 scripts/ci.py --glibc-distro archlinux      # under WSL: the suite sanitized on glibc
    python3 scripts/ci.py --list              # print the gate names and exit

Each gate is reported on its own line with its duration; the run keeps going
after a failure so one pass shows everything that is wrong, and the exit code is
1 if any gate failed.

A gate this machine cannot run (no Windows Python for the DLL smokes, no Linux
Odin for the Linux gates) is named in the summary, and the run fails unless
--allow-partial accepts it: a run that left out the network smokes used to end
with "all gates passed" (AUDIT-16 QA-9). --skip-dll and --skip-build leave their
gates out on purpose.
"""

from __future__ import annotations

import argparse
import os
import platform
import subprocess
import shutil
import sys
import time

from binpath import binary_path

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# The compiler comes from $ODIN, then from PATH. Pass --odin when neither finds
# it, so nothing here depends on one machine's layout.
DEFAULT_ODIN = os.environ.get("ODIN") or shutil.which("odin") or "odin"
# A Windows binary cannot be driven by a WSL Python: set MIRAIDB_WINDOWS_PYTHON
# (or --windows-python) to the interpreter that can load the DLL. Without it the
# DLL smokes are skipped with a message.
DEFAULT_WINDOWS_PYTHON = os.environ.get("MIRAIDB_WINDOWS_PYTHON", "")
# A run under WSL can also build for Linux: set MIRAIDB_LINUX_ODIN (or
# --linux-odin) to a Linux Odin compiler and the suite and the cross-process
# gate run on Linux too (scripts/linux_gates.py). Without it they are skipped.
DEFAULT_LINUX_ODIN = os.environ.get("MIRAIDB_LINUX_ODIN", "")
# The suite under AddressSanitizer on Linux needs glibc (D34, DE-19): musl
# ships no sanitizer runtime, and the WSL distribution the CI runs in is
# Alpine. MIRAIDB_GLIBC_DISTRO (or --glibc-distro) names another distribution
# of the same WSL, with a glibc, Python 3 and Odin (MIRAIDB_GLIBC_ODIN, or
# `odin` on its PATH); the gate runs there through wsl.exe. On a glibc Linux
# with --linux-odin the gate runs in place and needs no distribution.
DEFAULT_GLIBC_DISTRO = os.environ.get("MIRAIDB_GLIBC_DISTRO", "")
DEFAULT_GLIBC_ODIN = os.environ.get("MIRAIDB_GLIBC_ODIN", "odin")
# macOS is paused (decision of 2026-12-16): it comes back when the project is
# mature. Its gates, written but off, would be the suite and the suite
# sanitized on a macOS host:
#     Gate("unit tests (macOS)", [sys.executable, "scripts/linux_gates.py", "tests", "--odin", args.macos_odin])
#     Gate("unit tests (macOS, sanitized)", [sys.executable, "scripts/linux_gates.py", "asan", "--odin", args.macos_odin])
# linux_gates.py would need its `sys.platform` check widened to "darwin".
# A gate that runs longer than this is stopped and fails: a hang (a test that
# spins under a lock) used to keep the whole run waiting with no report.
GATE_TIMEOUT_SECONDS = 1800
# What Python prints when the system would not start a program at all (ENOEXEC).
REFUSED_LAUNCH = "[Errno 8] Exec format error"
PACKAGES = ["src/engine", "src/cli", "src/capi", "src/sqlite_compat", "src/server", "src/tests"]


class Gate:
    def __init__(
        self,
        name: str,
        command: list[str],
        env: dict[str, str] | None = None,
        refuse: tuple[str, ...] = (),
        timeout: float = GATE_TIMEOUT_SECONDS,
    ):
        self.name = name
        self.command = command
        self.env = env or {}
        # Lines the output must not hold even when the command exits 0: the
        # test runner reports a bad free or a leak and still passes the test.
        self.refuse = refuse
        self.timeout = timeout

    def run(self) -> tuple[bool, str, float]:
        started = time.time()
        environment = {**os.environ, **self.env}
        try:
            done = subprocess.run(
                self.command,
                cwd=ROOT,
                capture_output=True,
                text=True,
                env=environment,
                timeout=self.timeout,
            )
        except subprocess.TimeoutExpired as expired:
            elapsed = time.time() - started
            partial = expired.stdout or ""
            if isinstance(partial, bytes):
                partial = partial.decode(errors="replace")
            report = [partial.strip(), f"stopped after {self.timeout:.0f}s: the gate hung"]
            return False, "\n".join(line for line in report if line), elapsed
        except OSError as error:
            # The gate's own program did not start (main() runs it again when
            # the system refused it); the rest of the gates still run.
            return False, f"could not start {self.command[0]}: {error}", time.time() - started
        elapsed = time.time() - started
        output = (done.stdout + done.stderr).strip()
        refused = [line for line in output.splitlines() if any(word in line for word in self.refuse)]
        if refused:
            report = [*refused[:10], f"{len(refused)} line(s) hold one of {self.refuse!r}"]
            return False, "\n".join(report), elapsed
        return done.returncode == 0, output, elapsed


def tail(text: str, lines: int = 6) -> str:
    return "\n".join(text.splitlines()[-lines:])


def windows_python_has(python: str, *modules: str) -> bool:
    """Whether that Python imports every module: an installed package a gate
    needs, which a machine may not have."""
    code = "import " + ", ".join(modules)
    try:
        return subprocess.run([python, "-c", code], capture_output=True, timeout=60).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def build_gates(args: argparse.Namespace) -> list[Gate]:
    """The gates, in the order they run. `--list` prints them; docs_check.py counts them."""
    odin_env = {"ODIN": args.odin}
    # The CLI's name follows the compiler, as scripts/build.py writes it.
    cli = binary_path("miraidb", args.odin)
    gates: list[Gate] = []
    # A gate that cannot run its tools fails unless the run accepts being partial.
    partial = ["--allow-partial"] if args.allow_partial else []
    if not args.skip_build:
        # The suite is the next gate; the build does not run it a second time.
        gates.append(Gate("build (binaries)", [sys.executable, "scripts/build.py", "--no-tests"], odin_env))
    gates.append(Gate("unit tests", [args.odin, "test", "src/tests"], refuse=("+++ bad free", "+++ leak"), timeout=900))
    # Every test removes what it wrote at the root (AUDIT-16 QA-15, QA-16).
    gates.append(Gate("suite leaves the root clean", [sys.executable, "scripts/root_clean.py"]))
    gates.append(
        Gate("conformance (20 cases)", [sys.executable, "scripts/conformance.py", "--bin", cli])
    )
    gates.append(Gate("shell smoke", [sys.executable, "scripts/shell_smoke.py"]))
    gates.append(Gate("performance baseline", [sys.executable, "scripts/bench.py", "--check"]))
    gates.append(Gate("package manifest", [sys.executable, "scripts/package.py", "--check"]))
    gates.append(
        Gate("page memory", [sys.executable, "scripts/page_rss.py", "--check", "--bin", cli])
    )
    gates.append(
        Gate("plan regression", [sys.executable, "scripts/plan_check.py", "--bin", cli])
    )
    gates.append(
        Gate("differential vs sqlite3", [sys.executable, "scripts/differential.py", "--bin", cli])
    )
    # Fuzzing with a fixed seed and a time budget (AUDIT-14 Q6, DE-40): random
    # SQL through the CLI, damaged native files (log, snapshot, pages) opened
    # by the CLI, and damaged PostgreSQL message streams against the server.
    # Each may refuse what it is given; none may crash, hang or panic.
    gates.append(
        Gate("SQL fuzz", [sys.executable, "scripts/fuzz.py", "--bin", cli, "--statements", "3000", "--seconds", "60"])
    )
    # The compatibility matrix is a table this runs: a claim in docs/sqlite.md that
    # stops being true fails here, which is what keeps the document honest (D26).
    gates.append(
        Gate(
            "documented compatibility",
            [sys.executable, "scripts/compat_check.py", "--bin", cli],
        )
    )
    # How much of SQLite's function, pragma and grammar surface answers; the
    # counts docs/sqlite-roadmap.md states have to be the measured ones.
    gates.append(
        Gate("SQLite surface", [sys.executable, "scripts/sqlite_gaps.py", "--check", "--bin", cli])
    )
    # SQL written to crash the engine (AUDIT-16): numeric edges, window frames at
    # the ends of i64, functions out of range. Every statement must be answered.
    gates.append(
        Gate("SQL crash corpus", [sys.executable, "scripts/sql_crash_corpus.py", "--binary", cli])
    )
    # The CLI under AddressSanitizer with the Windows heap hooked: a use-after-free
    # of heap memory is invisible to it otherwise, and one shipped that way.
    gates.append(Gate("heap sanitizer", [sys.executable, "scripts/asan_smoke.py", "--odin", args.odin]))
    gates.append(
        Gate(
            "mirror cost",
            [
                sys.executable,
                "scripts/mirror_cost.py",
                "--check",
                "--rows",
                "10000",
                "--text",
                "200",
            ],
        )
    )
    if not args.skip_dll:
        # --list enumerates every gate, even when this machine cannot run the DLL
        # smokes, so the count docs_check.py compares against does not depend on
        # where it runs.
        if args.list or os.path.exists(args.windows_python):
            gates.append(Gate("C ABI smoke", [args.windows_python, "scripts/capi_smoke.py"]))
            gates.append(
                Gate("sqlite3_* smoke", [args.windows_python, "scripts/sqlite_abi_smoke.py"])
            )
            # Python's own sqlite3 module, linked against the facade, runs
            # CPython's tests of it: each that passes with SQLite has to pass.
            gates.append(
                Gate("Python's sqlite3 suite", [args.windows_python, "scripts/python_sqlite3.py"])
            )
            # The statements AUDIT-14 found answering wrong on the SQLite face,
            # through the facade and through SQLite: the same answers.
            gates.append(Gate("SQLite face vs SQLite", [args.windows_python, "scripts/sqlite_face.py"]))
            # Every scalar function of SQLite with arguments of every storage
            # class, through the facade and through SQLite (DE-81).
            gates.append(Gate("SQLite's argument conversions", [args.windows_python, "scripts/sqlite_conversions.py"]))
            # An ORM on the facade (DE-96): SQLAlchemy's schema, objects and
            # statements, through the facade and through SQLite, the same
            # answers. An installed package: skipped, and said, where missing.
            if args.list or windows_python_has(args.windows_python, "sqlalchemy"):
                gates.append(Gate("SQLAlchemy on the facade", [args.windows_python, "scripts/sqlite_orm.py"]))
            else:
                print("ci: SQLAlchemy is not installed for the Windows Python; skipping the facade ORM gate")
            # Two migration tools on the facade (DE-96): Alembic's autogenerate,
            # batch mode and downgrade, and Django's migrations, ORM and
            # introspection, through the facade and through SQLite.
            if args.list or windows_python_has(args.windows_python, "alembic", "django"):
                gates.append(Gate("Alembic and Django on the facade", [args.windows_python, "scripts/sqlite_migrations.py"]))
            else:
                print("ci: Alembic or Django is not installed for the Windows Python; skipping the migrations gate")
            # Drivers of other languages on the facade (DE-95, DE-96): rusqlite,
            # Go's mattn/go-sqlite3, Microsoft.Data.Sqlite and Entity Framework
            # Core, each linked against sqlite3 and run on the facade and on
            # SQLite. A missing toolchain is skipped by the gate itself.
            gates.append(Gate("Drivers of other languages on the facade", [args.windows_python, "scripts/sqlite_drivers.py"]))
            # Two processes on one SQLite file, through the facade and through
            # SQLite itself: SQLite's locks and change counter, across processes.
            gates.append(
                Gate("SQLite file across processes", [args.windows_python, "scripts/sqlite_processes.py"])
            )
            # Crashes and locks shared with SQLite on one file (R2.2): the
            # facade killed along a commit, SQLite killed after a cache spill,
            # a foreign WAL, a reader holding its transaction.
            gates.append(
                Gate("SQLite crashes across processes", [args.windows_python, "scripts/sqlite_crash_cross.py"])
            )
            # Seventy-two damaged SQLite files written through the facade: a
            # write never makes SQLite's integrity_check worse (R2.3).
            gates.append(
                Gate("damaged SQLite files", [args.windows_python, "scripts/sqlite_corrupt_corpus.py"])
            )
            # auto_vacuum files (FULL and INCREMENTAL) and a file that starts
            # in WAL mode, written in turns by the facade and SQLite (R2.3).
            gates.append(
                Gate("auto_vacuum SQLite files", [args.windows_python, "scripts/sqlite_autovacuum.py"])
            )
            # Files SQLite wrote with FTS5 and R*Tree, opened and written by the
            # facade and copied with VACUUM INTO, then used by SQLite (DE-80).
            gates.append(
                Gate("virtual tables in SQLite files", [args.windows_python, "scripts/sqlite_virtual_files.py"])
            )
            # SQLite's own command-line shell, built against SQLite and against
            # the facade: the same cases give the same output.
            gates.append(
                Gate("SQLite's shell on the facade", [args.windows_python, "scripts/sqlite_shell.py", *partial])
            )
            # SQLite's sqldiff, dbhash and mptest, built against SQLite and
            # against the facade: the same output, the same file content, and
            # every multi-process check passing.
            gates.append(
                Gate("SQLite's tools on the facade", [args.windows_python, "scripts/sqlite_tools.py", *partial])
            )
            # Random DDL and DML through the facade and through SQLite, with
            # SQLite's integrity_check on the facade's file after each chunk
            # and the same rows on both: twenty fixed seeds (D24).
            gates.append(
                Gate(
                    "mirror fuzz",
                    [args.windows_python, "scripts/mirror_fuzz.py", "--seeds", "20", "--statements", "400"],
                    timeout=1800,
                )
            )
            # The native file and PostgreSQL wire fuzzers drive Windows binaries
            # with paths of their own, as the smokes below do (DE-40).
            gates.append(
                Gate("native file fuzz", [args.windows_python, "scripts/file_fuzz.py", "--cases", "300", "--seconds", "90"])
            )
            gates.append(
                Gate("PostgreSQL wire fuzz", [args.windows_python, "scripts/pg_fuzz.py", "--cases", "250", "--seconds", "90"])
            )
            # The whole suite under AddressSanitizer, threads included (D34,
            # DE-19); on Linux, see the glibc gate below.
            gates.append(
                Gate("unit tests (sanitized)", [args.windows_python, "scripts/asan_suite.py", "--odin", args.odin], timeout=3000)
            )
            gates.append(
                Gate("Python SDK smoke", [args.windows_python, "scripts/sdk_smoke.py"])
            )
            gates.append(
                Gate("writer lock (two processes)", [args.windows_python, "scripts/lock_smoke.py"])
            )
            gates.append(
                Gate("broker (two processes)", [args.windows_python, "scripts/broker_smoke.py"])
            )
            # Who a client is, on HTTP, WebSocket and PostgreSQL: a server with
            # credentials refuses one that does not prove it, and no client reaches
            # the key that signs tokens or the grants.
            gates.append(
                Gate("auth (three fronts)", [args.windows_python, "scripts/auth_smoke.py"])
            )
            # What a misbehaving client cannot make the server hold: memory
            # stays flat over a long connection, every cap holds, and one client
            # cannot reach another's subscription (AUDIT-16).
            gates.append(
                Gate("network abuse", [args.windows_python, "scripts/net_abuse_smoke.py"])
            )
            # COPY moves rows through the wire's own messages; the gate speaks
            # them, so it needs no driver installed.
            gates.append(
                Gate("COPY over the wire", [args.windows_python, "scripts/pg_copy_smoke.py"])
            )
            # LISTEN and NOTIFY need two connections: one hears what the other
            # says, and the server pushes it without being asked.
            gates.append(
                Gate("LISTEN/NOTIFY over the wire", [args.windows_python, "scripts/pg_notify_smoke.py"])
            )
            # How much of PostgreSQL's surface the wire answers (D39): the
            # counts docs/backlog.md states must be the counts measured, so a
            # regression fails and so does a gain nobody wrote down.
            gates.append(
                Gate("PostgreSQL surface", [args.windows_python, "scripts/pg_gaps.py", "--check"])
            )
            # A real driver and a real ORM: psycopg and SQLAlchemy run a
            # program each against the server. They are installed packages,
            # not part of Python: where they are missing the gate is skipped,
            # and the log says so.
            if args.list or windows_python_has(args.windows_python, "psycopg", "sqlalchemy"):
                gates.append(
                    Gate("psycopg and SQLAlchemy", [args.windows_python, "scripts/pg_drivers.py"])
                )
            else:
                print("ci: psycopg or SQLAlchemy is not installed for the Windows Python; skipping the driver gate")
        else:
            print(f"ci: no Windows Python at {args.windows_python}; skipping the DLL smokes")
    if args.list or (args.linux_odin and sys.platform.startswith("linux")):
        # The suite on Linux, where the locks are POSIX's and the allocator
        # another; and two processes on one SQLite file through the Linux
        # facade and Linux's own SQLite.
        gates.append(
            Gate(
                "unit tests (Linux)",
                [sys.executable, "scripts/linux_gates.py", "tests", "--odin", args.linux_odin],
                timeout=900,
            )
        )
        gates.append(
            Gate(
                "SQLite file across processes (Linux)",
                [sys.executable, "scripts/linux_gates.py", "processes", "--odin", args.linux_odin],
            )
        )
    elif args.linux_odin:
        print("ci: --linux-odin needs a Linux Python (run under WSL); skipping the Linux gates")
    glibc_host = sys.platform.startswith("linux") and platform.libc_ver()[0] == "glibc"
    if args.list or args.glibc_distro or (args.linux_odin and glibc_host):
        # The whole suite under AddressSanitizer on a glibc Linux, threads
        # included (D34, DE-19): the POSIX locks, the Linux allocator and the
        # Linux file calls, sanitized.
        if args.glibc_distro:
            wsl = shutil.which("wsl.exe") or "/mnt/c/Windows/System32/wsl.exe"
            command = [wsl, "-d", args.glibc_distro, "--cd", ROOT, "-e",
                       "python3", "scripts/linux_gates.py", "asan", "--odin", args.glibc_odin]
        else:
            command = [sys.executable, "scripts/linux_gates.py", "asan", "--odin", args.linux_odin]
        gates.append(Gate("unit tests (Linux glibc, sanitized)", command, timeout=3000))
    for package in PACKAGES:
        gates.append(
            Gate(f"vet {package}", [args.odin, "check", package, "-no-entry-point", "-vet"])
        )
    gates.append(
        Gate(
            "leak budgets",
            [sys.executable, "scripts/leaks.py", "--odin", args.odin, "--repeat", "1000"],
        )
    )
    # The parity workloads may not get slower than the baseline this machine
    # recorded (benchmarks/parity/baseline.json): a gain R1-R4 makes is recorded
    # and held. A workload that reached the reference is held under 1.10x of it;
    # the self-test checks those rules on made-up numbers.
    gates.append(Gate("parity rules", [sys.executable, "scripts/parity.py", "--self-test"]))
    # Every workload is at or under the reference (O1, phase 2): one that is
    # slower fails the gate, not only one slower than its own baseline.
    gates.append(Gate("parity budget", [sys.executable, "scripts/parity.py", "--odin", args.odin, "--require-target"]))
    # A library with symbols and no header is not an API: this compares each
    # header with what its package exports, and compiles both on their own.
    gates.append(Gate("ABI headers", [sys.executable, "scripts/abi_header.py"]))
    # The SQLite face checks a call against SQLite's functions at prepare; the
    # table it reads lists the engine's own names too, and goes stale with them.
    gates.append(Gate("function table", [sys.executable, "scripts/function_table.py", "--check"]))
    gates.append(Gate("documentation consistency", [sys.executable, "scripts/docs_check.py"]))
    # An index is one structure behind its contract (A2): what reaches into one
    # from outside its module is counted, and may only go down.
    gates.append(Gate("index boundary", [sys.executable, "scripts/index_boundary.py"]))
    # What recomputes a commit's changes instead of reading them, held to a
    # baseline that only goes down (A3).
    gates.append(Gate("change consumers", [sys.executable, "scripts/change_consumers.py"]))
    # A connection's state that lives outside its session (the Store, the
    # fronts' own structs), held to a baseline that only goes down (A5).
    gates.append(Gate("session state", [sys.executable, "scripts/session_state.py"]))
    return gates


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--odin", default=os.environ.get("ODIN", DEFAULT_ODIN))
    parser.add_argument("--windows-python", default=DEFAULT_WINDOWS_PYTHON)
    parser.add_argument("--linux-odin", default=DEFAULT_LINUX_ODIN, help="a Linux Odin for the Linux gates")
    parser.add_argument("--glibc-distro", default=DEFAULT_GLIBC_DISTRO, help="a WSL distribution with glibc for the sanitized Linux suite")
    parser.add_argument("--glibc-odin", default=DEFAULT_GLIBC_ODIN, help="the Odin compiler inside --glibc-distro")
    parser.add_argument("--skip-dll", action="store_true", help="skip the DLL smokes")
    parser.add_argument("--skip-build", action="store_true", help="reuse the existing binaries")
    parser.add_argument("--list", action="store_true", help="print the gate names and exit")
    parser.add_argument(
        "--allow-partial", action="store_true", help="pass even when this machine cannot run some gates"
    )
    args = parser.parse_args()

    if args.list:
        for gate in build_gates(args):
            print(gate.name)
        return 0
    if not os.path.exists(args.odin):
        print(f"ci: odin not found at {args.odin}; pass --odin", file=sys.stderr)
        return 2

    gates = build_gates(args)
    # The gates the flags asked for, against the ones this machine can run.
    wanted = [gate.name for gate in build_gates(argparse.Namespace(**{**vars(args), "list": True}))]
    present = {gate.name for gate in gates}
    missing = [name for name in wanted if name not in present]
    failed: list[str] = []
    print(f"ci: {len(gates)} gates\n")
    for gate in gates:
        ok, output, elapsed = gate.run()
        if not ok and REFUSED_LAUNCH in output:
            # Under WSL a Windows program starts through the handler WSL
            # registers for them, which something on the machine clears now and
            # then (another distribution's shutdown does) until it is registered
            # again; a gate that starts one in that gap fails with ENOEXEC
            # before the program ran, so it proved nothing either way. It runs
            # once more after a pause, and a failure of the code fails again.
            print(f"     {gate.name}: a launch was refused (Exec format error); running it again")
            time.sleep(5)
            ok, output, again = gate.run()
            elapsed += again
        mark = "ok  " if ok else "FAIL"
        print(f"{mark} {gate.name:<32} {elapsed:6.1f}s")
        if not ok:
            failed.append(gate.name)
            if output:
                # More than the last few lines: a suite that fails once in ten runs
                # is only diagnosable if the reason survives the report.
                for line in tail(output, 20).splitlines():
                    print(f"     | {line}")
    if missing:
        print(f"\nci: {len(missing)} gate(s) not run on this machine: {', '.join(missing)}")
    if failed:
        print(f"\nci: {len(failed)} gate(s) failed: {', '.join(failed)}")
        return 1
    if missing and not args.allow_partial:
        print(f"ci: the {len(gates)} gates that ran passed, but the run is partial (pass --allow-partial to accept it)")
        return 1
    if missing:
        print(f"ci: partial run accepted: the {len(gates)} gates that ran passed")
        return 0
    print(f"\nci: all {len(gates)} gates passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
