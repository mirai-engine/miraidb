"""Connection hooks, driven the same way through the facade and SQLite.

Every callback appends an event to one list, so what is compared is the order
and the content of what each library reported: the rows a statement changed,
the commits a hook saw (and vetoed), and the rollbacks. Used by
scripts/sqlite_abi_reference.py.
"""

from __future__ import annotations

import ctypes

c_void_p, c_int, c_char_p, c_longlong = ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_longlong

COMMIT = ctypes.CFUNCTYPE(c_int, c_void_p)
ROLLBACK = ctypes.CFUNCTYPE(None, c_void_p)
UPDATE = ctypes.CFUNCTYPE(None, c_void_p, c_int, c_char_p, c_char_p, c_longlong)
PROGRESS = ctypes.CFUNCTYPE(c_int, c_void_p)
PREUPDATE = ctypes.CFUNCTYPE(None, c_void_p, c_void_p, c_int, c_char_p, c_char_p, c_longlong, c_longlong)

SIGNATURES = {
    "sqlite3_commit_hook": ([c_void_p, c_void_p, c_void_p], c_void_p),
    "sqlite3_rollback_hook": ([c_void_p, c_void_p, c_void_p], c_void_p),
    "sqlite3_update_hook": ([c_void_p, c_void_p, c_void_p], c_void_p),
    "sqlite3_progress_handler": ([c_void_p, c_int, c_void_p, c_void_p], None),
    "sqlite3_preupdate_hook": ([c_void_p, c_void_p, c_void_p], c_void_p),
    "sqlite3_preupdate_old": ([c_void_p, c_int, ctypes.POINTER(c_void_p)], c_int),
    "sqlite3_preupdate_new": ([c_void_p, c_int, ctypes.POINTER(c_void_p)], c_int),
    "sqlite3_preupdate_count": ([c_void_p], c_int),
    "sqlite3_preupdate_depth": ([c_void_p], c_int),
    "sqlite3_preupdate_blobwrite": ([c_void_p], c_int),
}


def bind(lib) -> None:
    for name, (args, result) in SIGNATURES.items():
        function = getattr(lib, name)
        function.argtypes = args
        function.restype = result


def observe(lib, db, seen: dict) -> None:
    events: list = []
    veto = [False]

    def on_commit(arg):
        events.append(("commit", arg))
        return 1 if veto[0] else 0

    def on_rollback(arg):
        events.append(("rollback", arg))

    def on_update(arg, op, database, table, rowid):
        events.append(("row", op, database, table, rowid))

    callbacks = (COMMIT(on_commit), ROLLBACK(on_rollback), UPDATE(on_update))
    lib._hook_callbacks = callbacks
    commit, rollback, update = (ctypes.cast(cb, c_void_p) for cb in callbacks)

    seen["first registrations answer NULL"] = (
        lib.sqlite3_commit_hook(db, commit, c_void_p(1)),
        lib.sqlite3_rollback_hook(db, rollback, c_void_p(2)),
        lib.sqlite3_update_hook(db, update, c_void_p(3)),
    )

    def run(label: str, sql: bytes) -> None:
        events.clear()
        code = lib.sqlite3_exec(db, sql, None, None, None)
        seen[f"hooks: {label}"] = (code, lib.sqlite3_errcode(db) if code else 0, list(events))

    run("create", b"CREATE TABLE h (id INTEGER PRIMARY KEY, v INTEGER)")
    run("insert two", b"INSERT INTO h (v) VALUES (10), (20)")
    run("update one", b"UPDATE h SET v = v + 1 WHERE id = 1")
    run("update none", b"UPDATE h SET v = 0 WHERE id = 99")
    run("delete one", b"DELETE FROM h WHERE id = 2")
    run("insert at id 7", b"INSERT INTO h (id, v) VALUES (7, 70)")
    run("begin, insert, rollback", b"BEGIN; INSERT INTO h (v) VALUES (30); ROLLBACK;")
    run("begin, insert, commit", b"BEGIN; INSERT INTO h (v) VALUES (40); COMMIT;")
    run("begin and commit, nothing written", b"BEGIN; COMMIT;")
    run("begin and rollback, nothing written", b"BEGIN; ROLLBACK;")
    run("a failing insert inside BEGIN", b"BEGIN; INSERT INTO h (id, v) VALUES (1, 0);")
    run("then rollback", b"ROLLBACK")
    run("a failing insert", b"INSERT INTO h (id, v) VALUES (1, 0)")
    run("replace a row", b"INSERT OR REPLACE INTO h (id, v) VALUES (1, 99)")
    run("no primary key", b"CREATE TABLE n (a TEXT); INSERT INTO n (a) VALUES ('x'), ('y');")
    run("delete with a WHERE", b"DELETE FROM n WHERE a = 'x'")
    # The database a row lives in: a temporary table's is `temp`, an attached
    # database's its name; the hooks said `main` for every one and never heard
    # an attached database's rows (FAC-10).
    run("a temporary table", b"CREATE TEMP TABLE tt (id INTEGER PRIMARY KEY, v); INSERT INTO tt (v) VALUES (1); UPDATE tt SET v = 2")
    run("attach", b"ATTACH ':memory:' AS side")
    run("an attached table", b"CREATE TABLE side.s (id INTEGER PRIMARY KEY, v); INSERT INTO side.s (v) VALUES (1), (2)")
    run("an attached update and delete", b"UPDATE side.s SET v = 9 WHERE id = 1; DELETE FROM side.s WHERE id = 2")
    run("an attached write inside BEGIN", b"BEGIN; INSERT INTO side.s (v) VALUES (3); INSERT INTO h (v) VALUES (3); COMMIT;")
    run("detach", b"DETACH side")
    # Neither a WITHOUT ROWID table nor sqlite_sequence reaches the hook.
    run("a WITHOUT ROWID table", b"CREATE TABLE wr (k TEXT PRIMARY KEY, v) WITHOUT ROWID; INSERT INTO wr VALUES ('a', 1); UPDATE wr SET v = 2; DELETE FROM wr")
    run("an AUTOINCREMENT table", b"CREATE TABLE ai (id INTEGER PRIMARY KEY AUTOINCREMENT, v); INSERT INTO ai (v) VALUES (1)")

    veto[0] = True
    run("vetoed insert", b"INSERT INTO h (v) VALUES (50)")
    seen["vetoed: extended code"] = lib.sqlite3_extended_errcode(db)
    run("vetoed explicit commit", b"BEGIN; INSERT INTO h (v) VALUES (60); COMMIT;")
    veto[0] = False
    lib.sqlite3_exec(db, b"ROLLBACK", None, None, None)
    reader = c_void_p()
    lib.sqlite3_prepare_v2(db, b"SELECT count(*), sum(v) FROM h", -1, ctypes.byref(reader), None)
    lib.sqlite3_step(reader)
    seen["hooks: rows left"] = (lib.sqlite3_column_int64(reader, 0), lib.sqlite3_column_int64(reader, 1))
    lib.sqlite3_finalize(reader)

    seen["replacing answers the previous argument"] = (
        lib.sqlite3_commit_hook(db, None, None),
        lib.sqlite3_rollback_hook(db, None, None),
        lib.sqlite3_update_hook(db, None, None),
    )
    run("no hook left", b"BEGIN; INSERT INTO h (v) VALUES (1); ROLLBACK;")

    # The progress handler: called while a statement runs, a zero answer lets it
    # finish and a non-zero one interrupts it. How often it is called is not
    # compared: SQLite counts bytecode instructions, this engine rows.
    calls = [0]
    stop = [0]

    def on_progress(arg):
        calls[0] += 1
        return stop[0]

    progress = PROGRESS(on_progress)
    lib._progress_callback = progress
    lib.sqlite3_exec(db, b"CREATE TABLE p (x INTEGER)", None, None, None)
    values = b", ".join(b"(%d)" % i for i in range(1, 201))
    assert lib.sqlite3_exec(db, b"INSERT INTO p (x) VALUES " + values, None, None, None) == 0
    lib.sqlite3_progress_handler(db, 1, ctypes.cast(progress, c_void_p), None)
    code = lib.sqlite3_exec(db, b"SELECT count(*) FROM p WHERE x % 3 = 0", None, None, None)
    seen["progress: a handler that answers 0"] = (code, calls[0] > 0)
    stop[0] = 1
    calls[0] = 0
    code = lib.sqlite3_exec(db, b"SELECT count(*) FROM p WHERE x % 3 = 0", None, None, None)
    seen["progress: a handler that answers 1"] = (code, lib.sqlite3_errmsg(db), calls[0] > 0)
    stop[0] = 0
    code = lib.sqlite3_exec(db, b"SELECT count(*) FROM p", None, None, None)
    seen["progress: the next statement runs"] = code
    lib.sqlite3_progress_handler(db, 0, None, None)
    calls[0] = 0
    lib.sqlite3_exec(db, b"SELECT count(*) FROM p WHERE x % 3 = 0", None, None, None)
    seen["progress: removed"] = calls[0]


def observe_preupdate(lib, db, seen: dict) -> None:
    """The pre-update hook (DE-02): for each row a statement is about to change,
    the operation, the table, both rowids, the trigger depth, the column count,
    the row before and after as sqlite3_preupdate_old/new read them, and what
    they answer for the side the change has not. The order includes the BEFORE
    triggers' own rows and the rows a REPLACE removes."""
    events: list = []

    def value(read, index):
        out = c_void_p()
        code = read(db, index, ctypes.byref(out))
        if code != 0:
            return ("code", code)
        kind = lib.sqlite3_value_type(out)
        if kind == 1:
            return lib.sqlite3_value_int64(out)
        if kind == 2:
            return lib.sqlite3_value_double(out)
        if kind == 5:
            return None
        return lib.sqlite3_value_text(out)

    def on_preupdate(arg, handle, op, database, table, key1, key2):
        count = lib.sqlite3_preupdate_count(db)
        old = [value(lib.sqlite3_preupdate_old, i) for i in range(count)] if op != 18 else value(lib.sqlite3_preupdate_old, 0)
        new = [value(lib.sqlite3_preupdate_new, i) for i in range(count)] if op != 9 else value(lib.sqlite3_preupdate_new, 0)
        events.append((op, database, table, key1, key2, lib.sqlite3_preupdate_depth(db), count, old, new,
                       value(lib.sqlite3_preupdate_new if op != 9 else lib.sqlite3_preupdate_old, count),
                       lib.sqlite3_preupdate_blobwrite(db)))

    callback = PREUPDATE(on_preupdate)
    lib._preupdate_callback = callback
    seen["preupdate: first registration answers NULL"] = lib.sqlite3_preupdate_hook(db, ctypes.cast(callback, c_void_p), c_void_p(5))
    seen["preupdate: count and depth outside a call"] = (lib.sqlite3_preupdate_count(db), lib.sqlite3_preupdate_depth(db))
    outside = c_void_p()
    seen["preupdate: old outside a call"] = lib.sqlite3_preupdate_old(db, 0, ctypes.byref(outside))

    def run(label: str, sql: bytes) -> None:
        events.clear()
        code = lib.sqlite3_exec(db, sql, None, None, None)
        seen[f"preupdate: {label}"] = (code, list(events))

    run("create", b"CREATE TABLE pu (id INTEGER PRIMARY KEY, a TEXT UNIQUE, b REAL); CREATE TABLE pl (x)")
    run("trigger", b"CREATE TRIGGER pu_bi BEFORE INSERT ON pu BEGIN INSERT INTO pl VALUES (NEW.a); END")
    run("insert", b"INSERT INTO pu (a, b) VALUES ('x', 1.5), ('y', NULL)")
    run("insert at a rowid", b"INSERT INTO pu VALUES (10, 'z', 2)")
    run("update", b"UPDATE pu SET b = 3, a = 'X' WHERE id = 1")
    run("update the rowid", b"UPDATE pu SET id = 20 WHERE id = 10")
    run("delete", b"DELETE FROM pu WHERE id = 2")
    run("replace", b"INSERT OR REPLACE INTO pu (id, a, b) VALUES (5, 'X', 9)")
    run("update or replace", b"UPDATE OR REPLACE pu SET a = 'z' WHERE id = 5")
    run("no rowid alias", b"CREATE TABLE pn (s TEXT); INSERT INTO pn VALUES ('p'); UPDATE pn SET s = 'q'; DELETE FROM pn")
    run("a temporary table", b"CREATE TEMP TABLE pt (id INTEGER PRIMARY KEY, v); INSERT INTO pt (v) VALUES (1); DELETE FROM pt")
    run("a WITHOUT ROWID table", b"CREATE TABLE pw (k TEXT PRIMARY KEY, v) WITHOUT ROWID; INSERT INTO pw VALUES ('a', 1)")
    run("an AUTOINCREMENT table", b"CREATE TABLE pai (id INTEGER PRIMARY KEY AUTOINCREMENT, v); INSERT INTO pai (v) VALUES (1)")
    run("an attached table", b"ATTACH ':memory:' AS pside; CREATE TABLE pside.s (id INTEGER PRIMARY KEY, v); INSERT INTO pside.s (v) VALUES (5); UPDATE pside.s SET v = 6; DETACH pside")
    seen["preupdate: removing answers the previous argument"] = lib.sqlite3_preupdate_hook(db, None, None)
    run("no hook left", b"INSERT INTO pu (a) VALUES ('after')")


TRACE = ctypes.CFUNCTYPE(c_int, ctypes.c_uint, c_void_p, c_void_p, c_void_p)


def observe_trace(lib, db, seen: dict) -> None:
    """The events sqlite3_trace_v2 reports, and sqlite3_overload_function."""
    lib.sqlite3_trace_v2.argtypes = [c_void_p, ctypes.c_uint, c_void_p, c_void_p]
    lib.sqlite3_trace_v2.restype = c_int
    lib.sqlite3_overload_function.argtypes = [c_void_p, c_char_p, c_int]
    lib.sqlite3_overload_function.restype = c_int
    events: list = []
    current = [None]

    def on_trace(event, ctx, p, x):
        if event == 1:
            events.append(("stmt", p == current[0], ctypes.string_at(x)))
        elif event == 2:
            events.append(("profile", p == current[0], ctypes.cast(x, ctypes.POINTER(c_longlong))[0] >= 0))
        elif event == 4:
            events.append(("row", p == current[0]))
        elif event == 8:
            events.append(("close", p == current[0]))
        return 0

    callback = TRACE(on_trace)
    lib._trace_callback = callback
    assert lib.sqlite3_trace_v2(db, 0x0F, ctypes.cast(callback, c_void_p), None) == 0
    stmt = c_void_p()
    lib.sqlite3_exec(db, b"CREATE TABLE tr (x INTEGER); INSERT INTO tr VALUES (1), (2)", None, None, None)
    events.clear()
    lib.sqlite3_prepare_v2(db, b"SELECT x FROM tr ORDER BY x", -1, ctypes.byref(stmt), None)
    current[0] = stmt.value
    while lib.sqlite3_step(stmt) == 100:
        pass
    lib.sqlite3_reset(stmt)
    lib.sqlite3_step(stmt)
    lib.sqlite3_reset(stmt)
    lib.sqlite3_finalize(stmt)
    seen["trace: a statement stepped, reset, stepped once"] = list(events)
    events.clear()
    current[0] = None
    lib.sqlite3_exec(db, b"INSERT INTO tr VALUES (3)", None, None, None)
    seen["trace: exec"] = [event[0] if event[0] != "stmt" else (event[0], event[2]) for event in events]
    lib.sqlite3_trace_v2(db, 0, None, None)
    events.clear()
    lib.sqlite3_exec(db, b"SELECT 1", None, None, None)
    seen["trace: off"] = list(events)

    other = c_void_p()
    lib.sqlite3_open(b":memory:", ctypes.byref(other))
    lib.sqlite3_trace_v2(other, 0x08, ctypes.cast(callback, c_void_p), None)
    current[0] = other.value
    events.clear()
    lib.sqlite3_close(other)
    seen["trace: close"] = list(events)

    seen["overload a missing function"] = lib.sqlite3_overload_function(db, b"ovl", 1)
    reader = c_void_p()
    code = lib.sqlite3_prepare_v2(db, b"SELECT ovl(1)", -1, ctypes.byref(reader), None)
    if code == 0:
        code = lib.sqlite3_step(reader)
    seen["calling it"] = (code, lib.sqlite3_errmsg(db))
    lib.sqlite3_finalize(reader)
    seen["overload a builtin"] = lib.sqlite3_overload_function(db, b"upper", 1)
    lib.sqlite3_prepare_v2(db, b"SELECT upper('a')", -1, ctypes.byref(reader), None)
    lib.sqlite3_step(reader)
    seen["the builtin is hidden by the placeholder"] = lib.sqlite3_column_text(reader, 0)
    lib.sqlite3_finalize(reader)
