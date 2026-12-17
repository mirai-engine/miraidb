#!/usr/bin/env python3
"""SQLite drivers of other languages on the facade, against SQLite.

Each program in scripts/drivers/<language> uses a real driver linked against a
`sqlite3` shared library, not one it compiles in: it runs once with the facade
in that library's place and once with SQLite's library of the release the
facade answers as, and prints one `name<TAB>answer` line per check. Every
check must answer the same both ways (the facade's own version line aside),
and none may fail on SQLite.

  rust    rusqlite (no `bundled`): types, errors, transactions, savepoints,
          functions, collations, incremental blob I/O, backup, read-only.
  go      database/sql with mattn/go-sqlite3 built with `libsqlite3`.
  dotnet  Microsoft.Data.Sqlite on SQLitePCLRaw's sqlite3 provider, and
          Entity Framework Core on it (a migration, LINQ, transactions).

A language whose toolchain is missing is skipped, and the gate says so. The
programs are built under
bin/drivers/<language>. A toolchain is looked up on PATH, then under the
directory MIRAIDB_TOOLCHAINS names (each in its own folder: go, dotnet/sdk).

    python scripts/sqlite_drivers.py [--only rust,go] [path/to/sqlite3_miraidb.dll]
"""

from __future__ import annotations

import argparse
import glob
import os
import shutil
import struct
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DRIVERS = os.path.join(ROOT, "scripts", "drivers")
BUILD = os.path.join(ROOT, "bin", "drivers")
TOOLCHAINS = os.environ.get("MIRAIDB_TOOLCHAINS", os.path.join(os.path.dirname(ROOT), "toolchains"))
LIBRARY = "sqlite3.dll" if os.name == "nt" else "libsqlite3.so"


def pe_exports(path: str) -> list[str]:
    """The names a Windows DLL exports, read from its export directory."""
    with open(path, "rb") as f:
        data = f.read()
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    sections = struct.unpack_from("<H", data, pe + 6)[0]
    optional_size = struct.unpack_from("<H", data, pe + 20)[0]
    optional = pe + 24
    magic = struct.unpack_from("<H", data, optional)[0]
    directories = optional + (112 if magic == 0x20B else 96)
    export_rva = struct.unpack_from("<I", data, directories)[0]
    table = optional + optional_size
    spans = [struct.unpack_from("<IIII", data, table + 40 * i + 8) for i in range(sections)]

    def offset(rva: int) -> int:
        for size, address, _raw_size, raw in spans:
            if address <= rva < address + max(size, _raw_size):
                return rva - address + raw
        raise ValueError(f"rva {rva:#x} is in no section")

    if export_rva == 0:
        return []
    base = offset(export_rva)
    count, names_rva = struct.unpack_from("<I", data, base + 24)[0], struct.unpack_from("<I", data, base + 32)[0]
    names = []
    for i in range(count):
        at = offset(struct.unpack_from("<I", data, offset(names_rva) + 4 * i)[0])
        names.append(data[at:data.index(b"\0", at)].decode("ascii"))
    return names


def msvc_tool(name: str) -> str | None:
    """A tool of the newest MSVC Visual Studio's vswhere finds (lib.exe)."""
    found = shutil.which(name)
    if found:
        return found
    vswhere = os.path.join(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)"),
                           "Microsoft Visual Studio", "Installer", "vswhere.exe")
    if not os.path.exists(vswhere):
        return None
    done = subprocess.run([vswhere, "-latest", "-products", "*", "-find", rf"VC\Tools\MSVC\**\bin\Hostx64\x64\{name}"],
                          capture_output=True, text=True, timeout=60)
    lines = [line for line in done.stdout.splitlines() if line.strip()]
    return lines[-1] if lines else None


def toolchain(executable: str, *folders: str) -> str | None:
    """`executable` on PATH, or in one of `folders` under TOOLCHAINS."""
    found = shutil.which(executable)
    if found:
        return found
    for folder in folders:
        candidate = os.path.join(TOOLCHAINS, folder, executable + (".exe" if os.name == "nt" else ""))
        if os.path.exists(candidate):
            return candidate
    return None


def import_library(work: str, libraries: list[str]) -> tuple[str, str]:
    """An import library for sqlite3.dll with the functions every library in
    `libraries` exports, so one build links and runs on each: answers its
    directory and the header directory (SQLite's amalgamation)."""
    import python_sqlite3  # noqa: F401 -- puts scripts/ helpers in reach
    import sqlite_shell

    names = set(pe_exports(libraries[0]))
    for library in libraries[1:]:
        names &= set(pe_exports(library))
    names = sorted(n for n in names if n.startswith("sqlite3"))
    os.makedirs(work, exist_ok=True)
    definition = os.path.join(work, "sqlite3.def")
    with open(definition, "w", encoding="ascii") as sink:
        sink.write("LIBRARY sqlite3\nEXPORTS\n" + "".join(f"    {n}\n" for n in names))
    lib = msvc_tool("lib.exe")
    if lib is None:
        raise RuntimeError("no MSVC lib.exe to make the import library")
    subprocess.run([lib, "/nologo", f"/def:{definition}", f"/out:{os.path.join(work, 'sqlite3.lib')}", "/machine:x64"],
                   check=True, capture_output=True, timeout=120)
    _cache, _reference, amalgamation = sqlite_shell.build_reference(sqlite_shell.default_source())
    return work, amalgamation


def run(command: list[str], cwd: str, env: dict | None = None, timeout: int = 1800) -> subprocess.CompletedProcess:
    return subprocess.run(command, cwd=cwd, env=env, capture_output=True, text=True, encoding="utf-8",
                          errors="replace", timeout=timeout)


# --- the languages -----------------------------------------------------------
# Each builder answers the command that runs the program (its arguments then
# the database path), the directory the library goes into, and the
# environment, or raises with what went wrong.

def build_rust(libdir: str, _include: str):
    cargo = toolchain("cargo")
    if cargo is None:
        return None
    target = os.path.join(BUILD, "rust")
    env = dict(os.environ, SQLITE3_LIB_DIR=libdir, CARGO_TARGET_DIR=target, LIBSQLITE3_SYS_USE_PKG_CONFIG="0")
    done = run([cargo, "build", "--quiet", "--manifest-path", os.path.join(DRIVERS, "rust", "Cargo.toml")], DRIVERS, env)
    if done.returncode != 0:
        raise RuntimeError(f"cargo build failed: {done.stderr[-800:]}")
    binary = os.path.join(target, "debug", "miraidb-driver-rust.exe")
    return [binary], os.path.dirname(binary), None


def build_go(libdir: str, include: str):
    go = toolchain("go", os.path.join("go", "bin"))
    gcc = shutil.which("gcc")
    if go is None or gcc is None:
        return None
    target = os.path.join(BUILD, "go")
    os.makedirs(target, exist_ok=True)
    binary = os.path.join(target, "miraidb-driver-go.exe")
    # cgo with the libsqlite3 tag compiles against SQLite's header and links
    # the import library; mingw's ld reads MSVC's.
    env = dict(os.environ, CGO_ENABLED="1", CC=gcc, CGO_CFLAGS=f"-I{include}", CGO_LDFLAGS=f"-L{libdir} -lsqlite3")
    done = run([go, "build", "-tags", "libsqlite3", "-o", binary, "."], os.path.join(DRIVERS, "go"), env)
    if done.returncode != 0:
        raise RuntimeError(f"go build failed: {done.stderr[-800:]}")
    return [binary], target, None


def build_dotnet(_libdir: str, _include: str):
    dotnet = toolchain("dotnet", os.path.join("dotnet", "sdk"))
    if dotnet is None:
        return None
    target = os.path.join(BUILD, "dotnet")
    project = os.path.join(DRIVERS, "dotnet")
    env = dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_NOLOGO="1", DOTNET_SKIP_FIRST_TIME_EXPERIENCE="1")
    done = run([dotnet, "build", "--nologo", "-v", "q", "-c", "Release", "-o", target,
                f"-p:BaseIntermediateOutputPath={os.path.join(BUILD, 'dotnet-obj')}{os.sep}", project], project, env)
    if done.returncode != 0:
        raise RuntimeError(f"dotnet build failed: {(done.stdout + done.stderr)[-1200:]}")
    return [dotnet, os.path.join(target, "Drivers.dll")], target, env


def build_node(libdir: str, include: str):
    node, npm = toolchain("node"), shutil.which("npm.cmd") or shutil.which("npm")
    if node is None or npm is None or msvc_tool("lib.exe") is None:
        return None
    target = os.path.join(BUILD, "node")
    source = os.path.join(DRIVERS, "node")
    os.makedirs(target, exist_ok=True)
    for name in ("package.json", "main.mjs"):
        shutil.copy(os.path.join(source, name), target)
    for folder in ("drizzle", "prisma"):
        shutil.copytree(os.path.join(source, folder), os.path.join(target, folder), dirs_exist_ok=True)
    env = dict(os.environ, npm_config_fund="false", npm_config_audit="false", npm_config_update_notifier="false",
               PRISMA_HIDE_UPDATE_MESSAGE="1", CHECKPOINT_DISABLE="1")
    done = run([npm, "install", "--ignore-scripts", "--no-package-lock"], target, env)
    if done.returncode != 0:
        raise RuntimeError(f"npm install failed: {done.stderr[-800:]}")
    # better-sqlite3 builds the amalgamation its --sqlite3 option names: here
    # SQLite's header and an empty source, and MSVC's linker, which reads the
    # LINK variable, links the import library instead, so the addon calls
    # whichever sqlite3.dll sits next to it.
    amalgamation = os.path.join(BUILD, "node-sqlite3")
    os.makedirs(amalgamation, exist_ok=True)
    shutil.copy(os.path.join(include, "sqlite3.h"), amalgamation)
    with open(os.path.join(amalgamation, "sqlite3.c"), "w", encoding="ascii") as sink:
        sink.write("/* SQLite itself is sqlite3.dll, linked through sqlite3.lib */\n")
    addon = os.path.join(target, "node_modules", "better-sqlite3")
    gyp = os.path.join(target, "node_modules", "node-gyp", "bin", "node-gyp.js")
    link_env = dict(env, LINK=f'"{os.path.join(libdir, "sqlite3.lib")}"')
    done = run([node, gyp, "rebuild", "--release", f"--sqlite3={amalgamation}", "--force_build=1"], addon, link_env)
    if done.returncode != 0:
        raise RuntimeError(f"node-gyp failed: {(done.stdout + done.stderr)[-1500:]}")
    prisma = os.path.join(target, "node_modules", "prisma", "build", "index.js")
    done = run([node, prisma, "generate", "--schema", os.path.join("prisma", "schema.prisma")], target, env)
    if done.returncode != 0:
        raise RuntimeError(f"prisma generate failed: {(done.stdout + done.stderr)[-1500:]}")
    return [node, os.path.join(target, "main.mjs")], os.path.join(addon, "build", "Release"), env


BUILDERS = {"rust": build_rust, "go": build_go, "dotnet": build_dotnet, "node": build_node}


def run_program(command, directory, env, library, database) -> tuple[list[tuple[str, str]], str]:
    shutil.copy(library, os.path.join(directory, LIBRARY))
    for leftover in glob.glob(database + "*"):
        os.remove(leftover)
    try:
        done = run([*command, database], directory, env, timeout=600)
    except subprocess.TimeoutExpired:
        return [], "timed out"
    lines = [line.split("\t", 1) for line in done.stdout.splitlines() if "\t" in line]
    if done.returncode != 0:
        return [tuple(x) for x in lines], f"exited with {done.returncode}: {done.stderr[-600:]}"
    return [tuple(x) for x in lines], ""


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("facade", nargs="?", default=os.path.join(ROOT, "bin", "sqlite3_miraidb.dll"))
    parser.add_argument("--only", default="", help="comma-separated languages")
    args = parser.parse_args()
    # A driver's message may hold any character; the console's code page
    # cannot print some of them.
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    from python_sqlite3 import reference_library

    if os.name != "nt":
        print("sqlite drivers: the gate runs on Windows (the import library is MSVC's)")
        return 0
    facade = os.path.abspath(args.facade)
    if not os.path.exists(facade):
        print(f"sqlite drivers: no facade at {facade}")
        return 1
    reference = reference_library()
    libdir, include = import_library(os.path.join(BUILD, "lib"), [facade, reference])
    wanted = [x for x in args.only.split(",") if x] or list(BUILDERS)
    failures = ran = 0
    for language in wanted:
        try:
            built = BUILDERS[language](libdir, include)
        except Exception as error:  # noqa: BLE001 -- a build that fails fails the gate
            print(f"FAIL {language}: {error}")
            failures += 1
            continue
        if built is None:
            print(f"skip {language}: no toolchain")
            continue
        command, directory, env = built
        database = os.path.join(BUILD, f"{language}.db")
        sqlite_checks, problem = run_program(command, directory, env, reference, database)
        if problem:
            print(f"FAIL {language}: the SQLite run {problem}")
            failures += 1
            continue
        facade_checks, problem = run_program(command, directory, env, facade, database)
        ran += 1
        if problem:
            # What it answered before it stopped says where it stopped.
            print(f"FAIL {language}: the facade run {problem}; its last check: {facade_checks[-1:]}")
            failures += 1
            continue
        answers = dict(facade_checks)
        # Each run says which library it loaded: the same in both is a staging
        # that did not take, and every comparison after it would be empty.
        expected_source = dict(sqlite_checks).get("source_id")
        if expected_source is None or answers.get("source_id") in (None, expected_source):
            print(f"FAIL {language}: both runs loaded the same library ({expected_source})")
            failures += 1
            continue
        for name, expected in sqlite_checks:
            if name == "source_id":
                continue
            got = answers.get(name, "<not run>")
            if expected.startswith("error") and "expected-error" not in name and not any(
                    word in name for word in ("violation", "error", "missing", "refuses")):
                print(f"FAIL {language} {name}: SQLite itself answered {expected}")
                failures += 1
            elif got != expected:
                print(f"FAIL {language} {name}: facade {got}, SQLite {expected}")
                failures += 1
            else:
                print(f"ok   {language} {name}")
    if ran == 0 and failures == 0:
        print("sqlite drivers: no toolchain found for any driver; nothing ran")
    print(f"sqlite drivers: {ran} driver(s) ran, {failures} failure(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
