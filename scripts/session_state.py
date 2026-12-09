#!/usr/bin/env python3
"""Counts the state of a session that lives outside one (A5).

A connection's state -- who it is, its last error and change counts, its
hooks, its cancellation and progress handler, its limits, its open
transaction -- belongs to one session the engine owns, and the fronts (the
embedded API, the C API, the SQLite facade, PostgreSQL's wire, the server's
connections) only translate a protocol. Today it is spread out: some of it
sits in each front's connection struct, and some on the Store, which every
connection to the database shares, so the server sets the store's identity
before each request and one connection's cancel stops every statement.

This script lists both: the fields of the Store that are one session's, and
the fields of each front that repeat what a session holds. The total has a
baseline; a count over it fails (new session state outside the session), and
so does one under it until the baseline is lowered (the gain is kept). A5
takes it toward zero.

    python3 scripts/session_state.py          # check against the baseline
    python3 scripts/session_state.py --list   # print every field counted
"""

from __future__ import annotations

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# The Store's fields that belong to one connection, not to the database, and why.
# Two the first inventory listed are the database's after all (A5, step 1.3):
# Store.cancelled stops every connection's statement (the server's timeout; a
# connection's interrupt is Session.cancelled), and Store.work_used totals the
# work of every statement, a measure like rows_scanned (the cap on one
# statement is Session.max_work_per_call).
STORE_SESSION = {
    "identity": "who is calling: the server sets it before each request",
    "session_owner": "the connection whose statement runs (LISTEN/NOTIFY)",
    "variables": "SET variables, documented as the session's",
    "last_changes": "changes(), per connection in SQLite",
    "last_row_id": "last_insert_rowid(), per connection in SQLite",
    "total_changes": "total_changes(), per connection in SQLite",
    "progress": "the progress handler, per connection in SQLite",
    "progress_ctx": "its argument",
    "progress_every": "its period",
    "progress_count": "its counter",
    "hooks": "update, pre-update, commit, rollback and authorizer hooks, per connection",
    "collation_needed": "sqlite3_collation_needed, per connection; goes with the collations",
    "collation_needed_ctx": "its argument",
    "foreign_keys_off": "PRAGMA foreign_keys, per connection in SQLite",
    "sqlite_rules": "the SQLite face's rules, per connection",
    "statement_tx": "the statement running, per connection",
    "statement_thread": "the thread running it",
    "max_rows_per_query": "a limit, per session",
    "max_work_per_call": "a limit, per session",
    "temp_used": "TEMP tables, per connection in SQLite",
    "attached": "ATTACH, per connection in SQLite",
    "recursion_limit": "a limit, per session",
    "function_arg_limit": "sqlite3_limit, per connection",
    "functions": "application functions, registered per connection in SQLite",
    "aggregates": "application aggregates, per connection in SQLite",
    "collations": "application collations, per connection in SQLite",
    "on_notify": "where a NOTIFY goes, per listening connection",
    "on_notify_ctx": "its argument",
}

# For each front, the fields that repeat what a session holds (the rest is the
# protocol: sockets, handles, buffers, the front's own bookkeeping).
FRONTS = [
    ("src/engine/embed.odin", "Embed_Conn", {
        "last_error", "changes", "tx", "savepoint_began", "busy_timeout_ms", "busy_handler", "busy_user",
    }),
    ("src/capi/capi.odin", "Capi_Connection", {"last", "changes", "functions", "collations"}),
    ("src/sqlite_compat/compat.odin", "Database", {
        "last_code", "last_extended", "last_error", "error_offset", "functions", "function_code",
        "commit_hook", "commit_arg", "rollback_hook", "rollback_arg", "update_hook", "update_arg",
        "preupdate_hook", "preupdate_arg", "progress_hook", "progress_arg", "trace_mask", "trace_hook",
        "trace_arg", "trace_legacy", "busy_hook", "busy_arg", "authorizer", "authorizer_arg",
        "collations", "collation_needed", "collation_needed16", "collation_needed_arg", "limits",
        "limits_set", "config", "config_set",
    }),
    ("src/engine/pgwire.odin", "Pg_Session", {"statements", "portals", "tx", "failed", "owner"}),
    ("src/engine/host.odin", "Client", {"owner", "identity"}),
]
BASELINE = 62


def struct_fields(path: str, name: str) -> list[str]:
    with open(os.path.join(ROOT, path), encoding="utf-8") as handle:
        lines = handle.read().replace("\r\n", "\n").split("\n")
    start = next((i for i, line in enumerate(lines) if line.startswith(f"{name} :: struct")), None)
    if start is None:
        return []
    fields = []
    for line in lines[start + 1:]:
        if line == "}":
            break
        found = re.match(r"\s+([a-z_0-9]+)\s*:", line)
        if found:
            fields.append(found.group(1))
    return fields


def count() -> tuple[list[tuple[str, str]], int]:
    found: list[tuple[str, str]] = []
    problems = 0
    store_fields = set(struct_fields("src/engine/store.odin", "Store"))
    for field, why in STORE_SESSION.items():
        if field in store_fields:
            found.append((f"Store.{field}", why))
    for path, name, session in FRONTS:
        fields = set(struct_fields(path, name))
        if not fields:
            print(f"session state: {path} has no struct {name}; update FRONTS in {__file__}")
            problems += 1
            continue
        for field in sorted(session & fields):
            found.append((f"{name}.{field}", "the session's, kept by the front"))
    return found, problems


def main() -> int:
    found, problems = count()
    if problems:
        return 1
    if "--list" in sys.argv:
        for where, why in found:
            print(f"  {where}: {why}")
        print(f"== {len(found)}")
        return 0
    if len(found) > BASELINE:
        print(f"session state: {len(found)} fields of a session live outside one, baseline {BASELINE}")
        return 1
    if len(found) < BASELINE:
        print(f"session state: {len(found)} fields, under the baseline {BASELINE}: lower BASELINE in {__file__}")
        return 1
    print(f"session state: {len(found)} fields of a session live outside one (baseline {BASELINE})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
