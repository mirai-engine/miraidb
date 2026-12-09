"""Memory counters, heap limits and interrupts, driven the same way through the
facade and SQLite (A6, S8).

The bytes each library holds are its own, so what is compared is what both
promise: the limits each call answers in a sequence of soft and hard limits,
that the count and its high-water mark move as they should, that a statement
past the hard limit answers SQLITE_NOMEM and the connection goes on, and when
a connection reports an interrupt. Used by scripts/sqlite_abi_reference.py.
"""

from __future__ import annotations

import ctypes

c_void_p, c_int, c_longlong = ctypes.c_void_p, ctypes.c_int, ctypes.c_longlong

SIGNATURES = {
    "sqlite3_memory_used": ([], c_longlong),
    "sqlite3_memory_highwater": ([c_int], c_longlong),
    "sqlite3_soft_heap_limit64": ([c_longlong], c_longlong),
    "sqlite3_soft_heap_limit": ([c_int], None),
    "sqlite3_hard_heap_limit64": ([c_longlong], c_longlong),
    "sqlite3_release_memory": ([c_int], c_int),
    "sqlite3_db_release_memory": ([c_void_p], c_int),
    "sqlite3_memory_alarm": ([c_void_p, c_void_p, c_longlong], c_int),
    "sqlite3_is_interrupted": ([c_void_p], c_int),
    "sqlite3_interrupt": ([c_void_p], None),
    "sqlite3_status64": ([c_int, ctypes.POINTER(c_longlong), ctypes.POINTER(c_longlong), c_int], c_int),
}

STATUS_MEMORY_USED = 0


def bind(lib) -> None:
    for name, (args, result) in SIGNATURES.items():
        function = getattr(lib, name)
        function.argtypes = args
        function.restype = result


def observe(lib, seen: dict[str, object]) -> None:
    bind(lib)
    # The limits, as a sequence of calls: a negative argument only asks.
    calls = [
        ("hard", -1), ("soft", -1), ("soft", 4_000_000), ("soft", -1),
        ("hard", 2_000_000), ("soft", -1), ("soft", 3_000_000), ("soft", -1),
        ("soft", 0), ("soft", -1), ("soft", 1_000_000), ("hard", 0),
        ("soft", -1), ("soft", 0), ("hard", -1),
    ]
    answers = []
    for which, value in calls:
        if which == "soft":
            answers.append(("soft", value, lib.sqlite3_soft_heap_limit64(value)))
        else:
            answers.append(("hard", value, lib.sqlite3_hard_heap_limit64(value)))
    lib.sqlite3_soft_heap_limit(-5)
    answers.append(("old soft spelling, negative", lib.sqlite3_soft_heap_limit64(-1)))
    seen["heap limits"] = answers

    db = c_void_p()
    assert lib.sqlite3_open(b":memory:", ctypes.byref(db)) == 0
    exec_ = lambda sql: lib.sqlite3_exec(db, sql, None, None, None)
    exec_(b"CREATE TABLE t (v TEXT)")
    # SQLite's default build has no generate_series: a recursive CTE counts.
    exec_(b"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 2000) INSERT INTO t SELECT printf('%0100d', i) FROM s")
    used = lib.sqlite3_memory_used()
    current, high = c_longlong(), c_longlong()
    code = lib.sqlite3_status64(STATUS_MEMORY_USED, ctypes.byref(current), ctypes.byref(high), 0)
    seen["memory counted"] = (used > 0, lib.sqlite3_memory_highwater(0) >= used, code, current.value > 0, high.value >= current.value)
    lib.sqlite3_memory_highwater(1)
    seen["high-water after a reset"] = lib.sqlite3_memory_highwater(0) <= used + 1_000_000
    seen["release answers bytes"] = lib.sqlite3_release_memory(1 << 20) >= 0
    seen["db release"] = lib.sqlite3_db_release_memory(db)
    seen["memory alarm"] = lib.sqlite3_memory_alarm(None, None, 0)

    # Past the hard limit a statement answers SQLITE_NOMEM, and the connection
    # goes on once the limit is lifted.
    lib.sqlite3_hard_heap_limit64(lib.sqlite3_memory_used() + 256 * 1024)
    big = exec_(b"WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 20000) INSERT INTO t SELECT printf('%01000d', i) FROM s")
    lib.sqlite3_hard_heap_limit64(0)
    lib.sqlite3_soft_heap_limit64(0)
    after = exec_(b"INSERT INTO t VALUES ('after')")
    seen["past the hard limit"] = (big, after)

    # An interrupt is reported until the connection's next statement starts.
    seen["interrupted at open"] = lib.sqlite3_is_interrupted(db)
    lib.sqlite3_interrupt(db)
    seen["interrupted after sqlite3_interrupt"] = lib.sqlite3_is_interrupted(db)
    code = exec_(b"SELECT 1")
    seen["a statement after an interrupt"] = (code, lib.sqlite3_is_interrupted(db))
    lib.sqlite3_close(db)


MUTEX_SIGNATURES = {
    "sqlite3_mutex_alloc": ([c_int], c_void_p),
    "sqlite3_mutex_free": ([c_void_p], None),
    "sqlite3_mutex_enter": ([c_void_p], None),
    "sqlite3_mutex_try": ([c_void_p], c_int),
    "sqlite3_mutex_leave": ([c_void_p], None),
    "sqlite3_db_mutex": ([c_void_p], c_void_p),
}
# A release build of SQLite (NDEBUG) leaves these two out.
MUTEX_DEBUG = {
    "sqlite3_mutex_held": ([c_void_p], c_int),
    "sqlite3_mutex_notheld": ([c_void_p], c_int),
}


def observe_mutexes(lib, seen: dict[str, object]) -> None:
    for name, (args, result) in MUTEX_SIGNATURES.items():
        function = getattr(lib, name)
        function.argtypes = args
        function.restype = result
    fast = lib.sqlite3_mutex_alloc(0)
    recursive = lib.sqlite3_mutex_alloc(1)
    statics = [lib.sqlite3_mutex_alloc(kind) for kind in range(2, 14)]
    again = [lib.sqlite3_mutex_alloc(kind) for kind in range(2, 14)]
    # An id past the static ones reads past SQLite's table (undefined): the
    # facade answers NULL, and it is not compared.
    seen["mutexes allocated"] = (bool(fast), bool(recursive), all(statics), statics == again, len(set(statics)))
    lib.sqlite3_mutex_enter(recursive)
    nested = lib.sqlite3_mutex_try(recursive)
    lib.sqlite3_mutex_leave(recursive)
    lib.sqlite3_mutex_leave(recursive)
    seen["recursive mutex"] = (nested, lib.sqlite3_mutex_try(recursive))
    lib.sqlite3_mutex_leave(recursive)
    lib.sqlite3_mutex_enter(None)
    lib.sqlite3_mutex_leave(None)
    seen["NULL mutex"] = lib.sqlite3_mutex_try(None)
    debug = []
    for name, (args, result) in MUTEX_DEBUG.items():
        function = getattr(lib, name, None)
        if function is None:
            continue
        function.argtypes = args
        function.restype = result
    db = c_void_p()
    assert lib.sqlite3_open(b":memory:", ctypes.byref(db)) == 0
    connection = lib.sqlite3_db_mutex(db)
    lib.sqlite3_mutex_enter(connection)
    code = lib.sqlite3_exec(db, b"CREATE TABLE m (x); INSERT INTO m VALUES (1)", None, None, None)
    lib.sqlite3_mutex_leave(connection)
    seen["connection mutex"] = (bool(connection), lib.sqlite3_db_mutex(db) == connection, code)
    lib.sqlite3_close(db)
    lib.sqlite3_mutex_free(fast)
    lib.sqlite3_mutex_free(recursive)
