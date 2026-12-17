#!/usr/bin/env python3
"""Every scalar function of SQLite with arguments of every storage class, on the
facade and on SQLite: the same answer, or an error from both (DE-81).

SQLite converts an argument a function wants as a number or as text from
whatever it was given: `substr(12345, 2, 2)` reads the integer as its text,
`abs('x')` reads the text as the number it starts with. The engine refused
many of them. This gate lists SQLite's own scalar functions (its
`pragma_function_list`), calls each with arguments drawn from one value of each
storage class (and texts that are and are not numbers), on the facade and on
SQLite 3.54.1 through ctypes, and compares what each answers: the type and the
value of the result, or that it failed.

Functions whose answer is not a function of its arguments (random(), the
connection's counters, the clock) are left out; so are the ones whose answer
the engine builds on purpose another way, each named with its reason in SKIP.

Usage:
    python scripts/sqlite_conversions.py [path/to/sqlite3_miraidb.dll] [--show N]
"""

from __future__ import annotations

import argparse
import ctypes
import itertools
import math
import os
import sys

from python_sqlite3 import reference_library

c_void_p, c_int, c_char_p, c_double, c_longlong = ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_double, ctypes.c_longlong

# One value of each storage class, and texts that read as numbers or do not.
VALUES = ["12", "-3", "2.5", "'12'", "' 7 '", "'2.5e1'", "'abc'", "''", "x'3132'", "NULL"]
# Fewer for the third argument and past it, so a three-argument function makes
# a few hundred calls rather than a thousand.
SHORT = ["12", "2.5", "'12'", "'abc'", "x'3132'", "NULL"]

# Not a function of its arguments, or about the connection.
VOLATILE = {
    "random", "randomblob", "changes", "total_changes", "last_insert_rowid", "sqlite_source_id",
    "sqlite_version", "sqlite_compileoption_get", "sqlite_compileoption_used", "date", "time",
    "datetime", "julianday", "unixepoch", "strftime", "timediff", "current_date", "current_time",
    "current_timestamp", "sqlite_offset", "load_extension", "sqlite_log", "sqlite_rename_column",
    "sqlite_rename_table", "sqlite_rename_test", "sqlite_rename_quotefix", "sqlite_drop_column",
    "fts3_tokenizer", "fts5", "fts5_source_id", "fts5_locale", "fts5_insttoken", "fts5_get_locale",
    "sqlite_fts5_get_locale", "highlight", "snippet", "bm25", "matchinfo", "offsets", "optimize",
    "rtreecheck", "rtreenode", "rtreedepth", "geopoly_debug", "icu_load_collation", "unistr_quote",
    "likelihood", "likely", "unlikely",
}

# Answered another way on purpose, each with its reason.
SKIP: dict[str, str] = {
    name: "the JSON functions' own rules (bad paths, malformed documents, one-argument forms, a blob that is not JSONB): DE-118"
    for name in (
        "json", "jsonb", "json_valid", "json_type", "json_extract", "jsonb_extract", "json_remove", "jsonb_remove",
        "json_insert", "jsonb_insert", "json_replace", "jsonb_replace", "json_set", "jsonb_set", "json_patch",
        "jsonb_patch", "json_array_length", "json_pretty", "json_array_insert", "jsonb_array_insert",
    )
}


def bind(lib) -> None:
    lib.sqlite3_open.argtypes = [c_char_p, ctypes.POINTER(c_void_p)]
    lib.sqlite3_prepare_v2.argtypes = [c_void_p, c_char_p, c_int, ctypes.POINTER(c_void_p), c_void_p]
    lib.sqlite3_step.argtypes = [c_void_p]
    lib.sqlite3_finalize.argtypes = [c_void_p]
    lib.sqlite3_column_type.argtypes = [c_void_p, c_int]
    lib.sqlite3_column_int64.argtypes = [c_void_p, c_int]
    lib.sqlite3_column_int64.restype = c_longlong
    lib.sqlite3_column_double.argtypes = [c_void_p, c_int]
    lib.sqlite3_column_double.restype = c_double
    lib.sqlite3_column_bytes.argtypes = [c_void_p, c_int]
    lib.sqlite3_column_blob.argtypes = [c_void_p, c_int]
    lib.sqlite3_column_blob.restype = c_void_p
    lib.sqlite3_column_text.argtypes = [c_void_p, c_int]
    lib.sqlite3_column_text.restype = c_void_p
    lib.sqlite3_errmsg.argtypes = [c_void_p]
    lib.sqlite3_errmsg.restype = c_char_p
    lib.sqlite3_close.argtypes = [c_void_p]


def connect(lib) -> c_void_p:
    db = c_void_p()
    if lib.sqlite3_open(b":memory:", ctypes.byref(db)) != 0:
        raise SystemExit("cannot open an in-memory database")
    return db


def answer(lib, db, sql: str):
    """('row', type, value) or ('error',) or ('none',)."""
    stmt = c_void_p()
    if lib.sqlite3_prepare_v2(db, sql.encode(), -1, ctypes.byref(stmt), None) != 0:
        return ("error",)
    try:
        rc = lib.sqlite3_step(stmt)
        if rc == 101:
            return ("none",)
        if rc != 100:
            return ("error",)
        kind = lib.sqlite3_column_type(stmt, 0)
        if kind == 1:
            return ("row", "integer", lib.sqlite3_column_int64(stmt, 0))
        if kind == 2:
            value = lib.sqlite3_column_double(stmt, 0)
            return ("row", "real", "nan" if math.isnan(value) else repr(value))
        if kind == 5:
            return ("row", "null", None)
        size = lib.sqlite3_column_bytes(stmt, 0)
        if kind == 4:
            pointer = lib.sqlite3_column_blob(stmt, 0)
            return ("row", "blob", ctypes.string_at(pointer, size).hex() if size else "")
        pointer = lib.sqlite3_column_text(stmt, 0)
        size = lib.sqlite3_column_bytes(stmt, 0)
        return ("row", "text", ctypes.string_at(pointer, size).decode("utf-8", "replace") if size else "")
    finally:
        lib.sqlite3_finalize(stmt)


def same_real(theirs, ours) -> bool:
    """Two reals a few units in the last place apart: the C library's
    transcendental functions (pow, sin, log) round differently from one build
    of the C runtime to another, and SQLite calls the one it was built with."""
    if theirs[:2] != ("row", "real") or ours[:2] != ("row", "real"):
        return False
    a, b = float(theirs[2]), float(ours[2])
    return abs(a - b) <= 4 * math.ulp(max(abs(a), abs(b)))


def functions(lib, db) -> list[tuple[str, int]]:
    """SQLite's built-in scalar functions with their argument counts."""
    stmt = c_void_p()
    sql = b"SELECT name, narg FROM pragma_function_list WHERE builtin = 1 AND type = 's' ORDER BY name, narg"
    assert lib.sqlite3_prepare_v2(db, sql, -1, ctypes.byref(stmt), None) == 0
    out = []
    while lib.sqlite3_step(stmt) == 100:
        name = ctypes.string_at(lib.sqlite3_column_text(stmt, 0)).decode()
        out.append((name, lib.sqlite3_column_int64(stmt, 1)))
    lib.sqlite3_finalize(stmt)
    return out


def calls(name: str, narg: int):
    counts = [narg] if narg >= 0 else [1, 2, 3]
    for count in counts:
        if count == 0:
            yield f"SELECT {name}()"
            continue
        pools = [VALUES if i < 2 else SHORT for i in range(count)]
        for args in itertools.product(*pools):
            yield f"SELECT {name}({', '.join(args)})"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("facade", nargs="?", default=os.path.join("bin", "sqlite3_miraidb.dll" if os.name == "nt" else "sqlite3_miraidb.so"))
    parser.add_argument("--show", type=int, default=40, help="how many differences to print")
    args = parser.parse_args()
    reference = ctypes.CDLL(reference_library())
    facade = ctypes.CDLL(os.path.abspath(args.facade))
    for lib in (reference, facade):
        bind(lib)
    ref_db, face_db = connect(reference), connect(facade)
    differences: list[tuple[str, object, object]] = []
    per_function: dict[str, int] = {}
    total = 0
    for name, narg in functions(reference, ref_db):
        if name in VOLATILE or name in SKIP:
            continue
        for sql in calls(name, narg):
            total += 1
            theirs = answer(reference, ref_db, sql)
            ours = answer(facade, face_db, sql)
            if theirs != ours and not same_real(theirs, ours):
                differences.append((sql, theirs, ours))
                per_function[name] = per_function.get(name, 0) + 1
    reference.sqlite3_close(ref_db)
    facade.sqlite3_close(face_db)
    for sql, theirs, ours in differences[: args.show]:
        print(f"  {sql}\n      SQLite {theirs}\n      facade {ours}")
    if per_function:
        print("  by function: " + ", ".join(f"{k} {v}" for k, v in sorted(per_function.items(), key=lambda kv: -kv[1])))
    print(f"sqlite conversions: {total - len(differences)}/{total} calls answer as SQLite")
    return 1 if differences else 0


if __name__ == "__main__":
    sys.exit(main())
