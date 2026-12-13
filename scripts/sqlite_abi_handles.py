"""How long the facade's handles and pointers live, driven the same way through
the facade and SQLite.

SQLite defines these lifetimes, and a C program relies on them: a connection
whose open failed still answers its error and closes; a column name lives until
finalize; errmsg's pointer survives a second errmsg; a connection with an open
blob or backup refuses sqlite3_close with BUSY, and sqlite3_close_v2 leaves it
open, as a zombie, until the blob or backup ends. Each of these was shorter in
the facade, and a correct C program faulted on it (AUDIT-16 FAC-2 to FAC-5,
FAC-7, FAC-14). Used by scripts/sqlite_abi_reference.py.
"""

from __future__ import annotations

import ctypes

c_void_p, c_int, c_char_p, c_longlong = ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_longlong

SIGNATURES = {
    "sqlite3_open_v2": ([c_char_p, ctypes.POINTER(c_void_p), c_int, c_char_p], c_int),
    "sqlite3_close_v2": ([c_void_p], c_int),
    "sqlite3_errcode": ([c_void_p], c_int),
    "sqlite3_column_name": ([c_void_p, c_int], c_void_p),
    "sqlite3_blob_open": ([c_void_p, c_char_p, c_char_p, c_char_p, c_longlong, c_int, ctypes.POINTER(c_void_p)], c_int),
    "sqlite3_blob_read": ([c_void_p, c_void_p, c_int, c_int], c_int),
    "sqlite3_blob_close": ([c_void_p], c_int),
    "sqlite3_backup_init": ([c_void_p, c_char_p, c_void_p, c_char_p], c_void_p),
    "sqlite3_backup_step": ([c_void_p, c_int], c_int),
    "sqlite3_backup_finish": ([c_void_p], c_int),
}

# A path no open can create: its directory does not exist.
MISSING = b"no_such_directory_for_miraidb/none.db"
SQLITE_OPEN_READONLY = 1


def bind(lib) -> None:
    for name, signature in SIGNATURES.items():
        function = getattr(lib, name)
        function.argtypes, function.restype = signature
    # errmsg as a pointer, to compare two answers by address.
    lib.errmsg_ptr = ctypes.CFUNCTYPE(c_void_p, c_void_p)(("sqlite3_errmsg", lib))


def opened(lib) -> c_void_p:
    db = c_void_p()
    assert lib.sqlite3_open(b":memory:", ctypes.byref(db)) == 0
    return db


def run(lib, db, sql: bytes) -> int:
    return lib.sqlite3_exec(db, sql, None, None, None)


def observe(lib, seen: dict) -> None:
    bind(lib)

    # A failed open: a handle all the same, which answers its error, refuses
    # everything else as misuse, and closes.
    failed = c_void_p()
    code = lib.sqlite3_open_v2(MISSING, ctypes.byref(failed), SQLITE_OPEN_READONLY, None)
    statement = c_void_p()
    seen["handles: a failed open"] = (
        code,
        failed.value is not None,
        lib.sqlite3_errcode(failed),
        run(lib, failed, b"SELECT 1"),
        lib.sqlite3_prepare_v2(failed, b"SELECT 1", -1, ctypes.byref(statement), None),
        statement.value,
        lib.sqlite3_close(failed),
    )

    db = opened(lib)
    run(lib, db, b"CREATE TABLE t(long_column_name TEXT, b BLOB); INSERT INTO t VALUES ('x', x'0102030405'), ('y', x'06')")

    # A column name lives until finalize, across steps and column reads, and
    # a column that is not there has none.
    statement = c_void_p()
    lib.sqlite3_prepare_v2(db, b"SELECT long_column_name FROM t", -1, ctypes.byref(statement), None)
    name = lib.sqlite3_column_name(statement, 0)
    lib.sqlite3_step(statement)
    for _ in range(20):
        lib.sqlite3_column_text(statement, 0)
    lib.sqlite3_step(statement)
    seen["handles: a column name after two steps"] = (
        ctypes.string_at(name),
        lib.sqlite3_column_name(statement, 0) == name,
        lib.sqlite3_column_name(statement, 1),
        lib.sqlite3_column_name(statement, -1),
    )
    lib.sqlite3_finalize(statement)

    # errmsg twice answers the same text, at the same place.
    run(lib, db, b"SELECT * FROM no_such_table")
    first = lib.errmsg_ptr(db)
    second = lib.errmsg_ptr(db)
    seen["handles: errmsg twice"] = (first == second, ctypes.string_at(first))

    # An open blob keeps its connection: close is BUSY and frees nothing.
    blob = c_void_p()
    lib.sqlite3_blob_open(db, b"main", b"t", b"b", 1, 0, ctypes.byref(blob))
    busy = lib.sqlite3_close(db)
    buffer = ctypes.create_string_buffer(5)
    read = lib.sqlite3_blob_read(blob, buffer, 5, 0)
    seen["handles: close with a blob open"] = (busy, read, buffer.raw, lib.sqlite3_blob_close(blob))

    # An open backup keeps its source: closing it is BUSY. (SQLite does not
    # guard the destination, whose close leaves the backup undefined; the
    # facade refuses that close too.)
    other = opened(lib)
    backup = lib.sqlite3_backup_init(other, b"main", db, b"main")
    seen["handles: close with a backup open"] = (
        backup is not None,
        lib.sqlite3_close(db),
        lib.sqlite3_backup_step(backup, -1),
        lib.sqlite3_backup_finish(backup),
    )
    copied = c_void_p()
    lib.sqlite3_prepare_v2(other, b"SELECT count(*) FROM t", -1, ctypes.byref(copied), None)
    lib.sqlite3_step(copied)
    seen["handles: the backup copied"] = lib.sqlite3_column_int64(copied, 0)
    lib.sqlite3_finalize(copied)
    assert lib.sqlite3_close(other) == 0

    # close_v2 with a blob open leaves a zombie that the blob still reads,
    # and that goes when the blob closes.
    blob = c_void_p()
    lib.sqlite3_blob_open(db, b"main", b"t", b"b", 1, 0, ctypes.byref(blob))
    zombie = lib.sqlite3_close_v2(db)
    buffer = ctypes.create_string_buffer(5)
    read = lib.sqlite3_blob_read(blob, buffer, 5, 0)
    seen["handles: close_v2 with a blob open"] = (zombie, read, buffer.raw, lib.sqlite3_blob_close(blob))
