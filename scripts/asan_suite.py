#!/usr/bin/env python3
"""Runs the whole test suite under AddressSanitizer (D34, DE-19).

The heap sanitizer gate (asan_smoke.py) covers the CLI, one process per
statement; the threaded suite, where the lock, publication and scratch bugs of
R2.5 lived, never ran sanitized. This gate builds `src/tests` with
`-sanitize:address`, runs it with the Windows heap hooked (Odin's allocator
calls HeapAlloc, which the sanitizer does not watch otherwise) and fails on any
sanitizer report, a failed test, a bad free or a leak the runner reports.

The suite's threads get 16 MiB of stack: the sanitizer pads every frame, and
the engine's own stack guard leaves a larger reserve in a sanitized build
(stack_guard.odin).

    python scripts/asan_suite.py [--odin C:/path/to/odin.exe]

It runs on Windows (the CI calls it with the Windows Python). On Linux the
same gate is `scripts/linux_gates.py asan`, on a glibc distribution: the Linux
CI machine is Alpine, whose musl has no sanitizer runtime.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def native_path(path: str) -> str:
    """WSL's /mnt/c/... as C:/..., for a compiler path handed over from WSL."""
    match = re.match(r"^/mnt/([a-z])/(.*)$", path)
    return f"{match.group(1).upper()}:/{match.group(2)}" if match else path


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--odin", default=os.environ.get("ODIN", shutil.which("odin") or "odin"))
    args = parser.parse_args()
    if os.name != "nt":
        print("asan suite: runs on Windows")
        return 1
    odin = native_path(args.odin)
    binary = os.path.join(ROOT, "bin", "tests-asan.exe")
    built = subprocess.run(
        [odin, "build", "src/tests", "-build-mode:test", "-sanitize:address",
         "-extra-linker-flags:/STACK:16777216", f"-out:{binary}"],
        cwd=ROOT, capture_output=True, text=True, errors="replace",
    )
    if built.returncode != 0 or not os.path.exists(binary):
        print("asan suite: the sanitized suite does not build\n" + (built.stdout + built.stderr)[-3000:])
        return 1
    env = dict(os.environ)
    # Leaks are the runner's to report: its tracking allocator does, per test.
    env["ASAN_OPTIONS"] = "windows_hook_rtl_allocators=true:detect_leaks=0:halt_on_error=1"
    done = subprocess.run([binary], cwd=ROOT, env=env, capture_output=True, text=True, errors="replace", timeout=2400)
    lines = (done.stdout + done.stderr).splitlines()
    reports = [i for i, line in enumerate(lines) if "ERROR: AddressSanitizer" in line]
    summary = [line for line in lines if line.startswith("Finished") or line.startswith(" - ")]
    bad = [line for line in lines if "+++ bad free" in line or "+++ leak" in line]
    for at in reports[:3]:
        print("\n".join(lines[at:at + 30]))
    for line in summary[:20] + bad[:10]:
        print(line)
    ran = any(line.startswith("Finished") for line in lines)
    if done.returncode != 0 or reports or bad or not ran:
        if not ran and not reports:
            print("\n".join(lines[-20:]))
        print(f"asan suite: failed (exit {done.returncode}, {len(reports)} sanitizer report(s), {len(bad)} bad free(s) or leak(s))")
        return 1
    print("asan suite: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
