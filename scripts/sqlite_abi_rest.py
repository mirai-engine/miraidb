"""The rest of sqlite.h.in (DE-94), driven the same way through the facade and
SQLite: sqlite3_get_table and sqlite3_free_table, sqlite3_next_stmt,
sqlite3_bind_blob64, sqlite3_transfer_bindings, sqlite3_set_errmsg,
sqlite3_value_encoding, sqlite3_profile, the automatic extensions, and what a
rollback-journal database answers to the WAL, snapshot and scan status calls.
Used by scripts/sqlite_abi_reference.py.
"""

from __future__ import annotations

import ctypes

c_void_p, c_int, c_char_p, c_longlong, c_uint64 = ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_longlong, ctypes.c_uint64

PROFILE = ctypes.CFUNCTYPE(None, c_void_p, c_char_p, c_uint64)
EXTENSION = ctypes.CFUNCTYPE(c_int, c_void_p, ctypes.POINTER(c_char_p), c_void_p)

SIGNATURES = {
    "sqlite3_get_table": ([c_void_p, c_char_p, ctypes.POINTER(ctypes.POINTER(c_char_p)), ctypes.POINTER(c_int), ctypes.POINTER(c_int), ctypes.POINTER(c_void_p)], c_int),
    "sqlite3_free_table": ([ctypes.POINTER(c_char_p)], None),
    "sqlite3_next_stmt": ([c_void_p, c_void_p], c_void_p),
    "sqlite3_bind_blob64": ([c_void_p, c_int, c_char_p, c_uint64, c_void_p], c_int),
    "sqlite3_transfer_bindings": ([c_void_p, c_void_p], c_int),
    "sqlite3_set_errmsg": ([c_void_p, c_int, c_char_p], c_int),
    "sqlite3_value_encoding": ([c_void_p], c_int),
    "sqlite3_column_value": ([c_void_p, c_int], c_void_p),
    "sqlite3_profile": ([c_void_p, PROFILE, c_void_p], c_void_p),
    "sqlite3_auto_extension": ([c_void_p], c_int),
    "sqlite3_cancel_auto_extension": ([c_void_p], c_int),
    "sqlite3_wal_checkpoint_v2": ([c_void_p, c_char_p, c_int, ctypes.POINTER(c_int), ctypes.POINTER(c_int)], c_int),
    "sqlite3_wal_checkpoint": ([c_void_p, c_char_p], c_int),
    "sqlite3_wal_autocheckpoint": ([c_void_p, c_int], c_int),
    "sqlite3_snapshot_get": ([c_void_p, c_char_p, ctypes.POINTER(c_void_p)], c_int),
    "sqlite3_stmt_scanstatus_reset": ([c_void_p], None),
    "sqlite3_db_cacheflush": ([c_void_p], c_int),
    "sqlite3_expired": ([c_void_p], c_int),
    "sqlite3_errcode": ([c_void_p], c_int),
    "sqlite3_extended_errcode": ([c_void_p], c_int),
    "sqlite3_errmsg": ([c_void_p], c_char_p),
    "sqlite3_bind_int64": ([c_void_p, c_int, c_longlong], c_int),
    "sqlite3_column_text": ([c_void_p, c_int], c_char_p),
    "sqlite3_column_bytes": ([c_void_p, c_int], c_int),
}

TRANSIENT = c_void_p(-1)


# Calls a default build of SQLite leaves out (SQLITE_ENABLE_SNAPSHOT): the
# reference may not have them, and then only the facade's answer is known.
OPTIONAL = {"sqlite3_snapshot_get", "sqlite3_stmt_scanstatus_reset"}


def bind(lib) -> None:
    for name, (args, result) in SIGNATURES.items():
        try:
            function = getattr(lib, name)
        except AttributeError:
            if name in OPTIONAL:
                continue
            raise
        function.argtypes = args
        function.restype = result


def observe(lib, seen: dict[str, object]) -> None:
    bind(lib)
    db = c_void_p()
    assert lib.sqlite3_open(b":memory:", ctypes.byref(db)) == 0
    exec_ = lambda sql: lib.sqlite3_exec(db, sql, None, None, None)
    exec_(b"CREATE TABLE g(a INTEGER, b TEXT); INSERT INTO g VALUES (1, 'x'), (2, NULL), (3, 'zz')")

    # sqlite3_get_table: the names, then each row as text.
    result = ctypes.POINTER(c_char_p)()
    rows, columns = c_int(), c_int()
    error = c_void_p()
    code = lib.sqlite3_get_table(db, b"SELECT a, b FROM g ORDER BY a", ctypes.byref(result), ctypes.byref(rows), ctypes.byref(columns), ctypes.byref(error))
    cells = [result[i] for i in range((rows.value + 1) * columns.value)] if code == 0 else []
    seen["get_table"] = (code, rows.value, columns.value, cells)
    lib.sqlite3_free_table(result)
    empty = ctypes.POINTER(c_char_p)()
    code = lib.sqlite3_get_table(db, b"SELECT a FROM g WHERE a > 9", ctypes.byref(empty), ctypes.byref(rows), ctypes.byref(columns), ctypes.byref(error))
    seen["get_table empty"] = (code, rows.value, columns.value)
    lib.sqlite3_free_table(empty)
    bad = ctypes.POINTER(c_char_p)()
    seen["get_table error"] = lib.sqlite3_get_table(db, b"SELECT nope FROM g", ctypes.byref(bad), ctypes.byref(rows), ctypes.byref(columns), None)

    # sqlite3_next_stmt walks what is not finalized.
    first, second = c_void_p(), c_void_p()
    lib.sqlite3_prepare_v2(db, b"SELECT ?1, ?2", -1, ctypes.byref(first), None)
    lib.sqlite3_prepare_v2(db, b"SELECT ?1, ?2", -1, ctypes.byref(second), None)
    walked = set()
    current = lib.sqlite3_next_stmt(db, None)
    while current:
        walked.add(current)
        current = lib.sqlite3_next_stmt(db, current)
    seen["next_stmt"] = walked == {first.value, second.value}

    # sqlite3_transfer_bindings and sqlite3_bind_blob64.
    lib.sqlite3_bind_int64(first, 1, 41)
    lib.sqlite3_bind_blob64(first, 2, b"ab\x00c", 4, TRANSIENT)
    seen["transfer"] = lib.sqlite3_transfer_bindings(first, second)
    seen["transferred step"] = lib.sqlite3_step(second)
    seen["transferred values"] = (lib.sqlite3_column_int64(second, 0), lib.sqlite3_column_bytes(second, 1))
    seen["value_encoding"] = lib.sqlite3_value_encoding(lib.sqlite3_column_value(second, 0))
    seen["expired"] = lib.sqlite3_expired(second)
    if hasattr(lib, "sqlite3_stmt_scanstatus_reset"):
        lib.sqlite3_stmt_scanstatus_reset(second)
    other = c_void_p()
    lib.sqlite3_prepare_v2(db, b"SELECT ?1", -1, ctypes.byref(other), None)
    seen["transfer mismatch"] = lib.sqlite3_transfer_bindings(first, other)
    for stmt in (first, second, other):
        lib.sqlite3_finalize(stmt)
    seen["next_stmt after finalize"] = lib.sqlite3_next_stmt(db, None)

    # sqlite3_set_errmsg.
    seen["set_errmsg"] = lib.sqlite3_set_errmsg(db, 19, b"a message of the program's")
    seen["after set_errmsg"] = (lib.sqlite3_errcode(db), lib.sqlite3_errmsg(db))
    lib.sqlite3_set_errmsg(db, 1, None)
    seen["set_errmsg null"] = (lib.sqlite3_errcode(db), lib.sqlite3_errmsg(db))

    # sqlite3_profile: each statement's text when it ends.
    profiled: list[bytes] = []

    @PROFILE
    def profile(arg, sql, nanoseconds):
        profiled.append(sql)

    lib.sqlite3_profile(db, profile, None)
    exec_(b"SELECT 1")
    exec_(b"SELECT 2")
    lib.sqlite3_profile(db, PROFILE(0), None)
    exec_(b"SELECT 3")
    seen["profile"] = profiled

    # WAL and snapshot calls on a rollback-journal database.
    log, done = c_int(7), c_int(7)
    seen["wal_checkpoint_v2"] = (lib.sqlite3_wal_checkpoint_v2(db, None, 0, ctypes.byref(log), ctypes.byref(done)), log.value, done.value)
    seen["wal_checkpoint unknown"] = lib.sqlite3_wal_checkpoint(db, b"nowhere")
    seen["wal_autocheckpoint"] = lib.sqlite3_wal_autocheckpoint(db, 500)
    if hasattr(lib, "sqlite3_snapshot_get"):
        snapshot = c_void_p()
        # Outside a read transaction, and in rollback-journal mode: refused.
        seen["snapshot_get"] = lib.sqlite3_snapshot_get(db, b"main", ctypes.byref(snapshot))
    seen["cacheflush"] = lib.sqlite3_db_cacheflush(db)

    # A COMMIT a deferred key fails leaves the transaction open (DE-110).
    exec_(b"PRAGMA foreign_keys = ON")
    exec_(b"CREATE TABLE fp(id INTEGER PRIMARY KEY)")
    exec_(b"CREATE TABLE fc(p REFERENCES fp(id) DEFERRABLE INITIALLY DEFERRED)")
    exec_(b"BEGIN")
    exec_(b"INSERT INTO fc VALUES (5)")
    failed = exec_(b"COMMIT")
    code = lib.sqlite3_extended_errcode(db)
    still_open = lib.sqlite3_get_autocommit(db)
    exec_(b"INSERT INTO fp VALUES (5)")
    seen["deferred key commit"] = (failed, code, still_open, exec_(b"COMMIT"), lib.sqlite3_get_autocommit(db))
    lib.sqlite3_close(db)

    # An automatic extension runs on each connection opened after it.
    opened: list[int] = []

    @EXTENSION
    def extension(handle, errmsg, api):
        opened.append(1)
        return 0

    entry = ctypes.cast(extension, c_void_p)
    seen["auto_extension"] = lib.sqlite3_auto_extension(entry)
    seen["auto_extension again"] = lib.sqlite3_auto_extension(entry)
    for _ in range(2):
        handle = c_void_p()
        lib.sqlite3_open(b":memory:", ctypes.byref(handle))
        lib.sqlite3_close(handle)
    seen["cancel_auto_extension"] = lib.sqlite3_cancel_auto_extension(entry)
    seen["cancel_auto_extension again"] = lib.sqlite3_cancel_auto_extension(entry)
    handle = c_void_p()
    lib.sqlite3_open(b":memory:", ctypes.byref(handle))
    lib.sqlite3_close(handle)
    seen["auto_extension runs"] = len(opened)
