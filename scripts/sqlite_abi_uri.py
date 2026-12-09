"""URI parameters and filenames, driven the same way through the facade and
SQLite (S8).

A database opened from a URI keeps its parameters after its name, and the
uri_* and filename_* calls read them off sqlite3_db_filename; a filename made
with sqlite3_create_filename reads the same way. The paths themselves are each
library's spelling of one file, so what is compared is what both promise of
them: the parameters, the keys in order, the booleans and integers, and how
the journal and WAL names end. Used by scripts/sqlite_abi_reference.py.
"""

from __future__ import annotations

import ctypes
import os
import tempfile

c_void_p, c_int, c_char_p, c_longlong = ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_longlong

SIGNATURES = {
    "sqlite3_open_v2": ([c_char_p, ctypes.POINTER(c_void_p), c_int, c_char_p], c_int),
    "sqlite3_db_filename": ([c_void_p, c_char_p], c_void_p),
    "sqlite3_filename_database": ([c_void_p], c_void_p),
    "sqlite3_filename_journal": ([c_void_p], c_void_p),
    "sqlite3_filename_wal": ([c_void_p], c_void_p),
    "sqlite3_uri_parameter": ([c_void_p, c_char_p], c_char_p),
    "sqlite3_uri_key": ([c_void_p, c_int], c_char_p),
    "sqlite3_uri_boolean": ([c_void_p, c_char_p, c_int], c_int),
    "sqlite3_uri_int64": ([c_void_p, c_char_p, c_longlong], c_longlong),
    "sqlite3_create_filename": ([c_char_p, c_char_p, c_char_p, c_int, ctypes.POINTER(c_char_p)], c_void_p),
    "sqlite3_free_filename": ([c_void_p], None),
    "sqlite3_close": ([c_void_p], c_int),
}

OPEN_READWRITE, OPEN_CREATE, OPEN_URI = 0x2, 0x4, 0x40


def bind(lib) -> None:
    for name, (args, result) in SIGNATURES.items():
        function = getattr(lib, name)
        function.argtypes = args
        function.restype = result


def text(pointer) -> bytes | None:
    return None if not pointer else ctypes.string_at(pointer)


def read_filename(lib, name) -> dict[str, object]:
    keys = []
    for index in range(8):
        key = lib.sqlite3_uri_key(name, index)
        if key is None:
            break
        keys.append(key)
    journal = text(lib.sqlite3_filename_journal(name)) or b""
    wal = text(lib.sqlite3_filename_wal(name)) or b""
    return {
        "keys": keys,
        "parameters": [lib.sqlite3_uri_parameter(name, key) for key in (b"cache", b"foo", b"ab", b"empty", b"missing")],
        "booleans": [lib.sqlite3_uri_boolean(name, key, 7) for key in (b"yes", b"off", b"n", b"word", b"missing", b"TRUE")],
        "integers": [lib.sqlite3_uri_int64(name, key, -1) for key in (b"n", b"hex", b"bad", b"missing", b"neg")],
        "database is the name": lib.sqlite3_filename_database(name) == name,
        "journal suffix": journal[-8:],
        "wal suffix": wal[-4:],
    }


def observe(lib, seen: dict[str, object]) -> None:
    bind(lib)
    directory = tempfile.mkdtemp(prefix="uri_")
    path = os.path.join(directory, "x.db").replace("\\", "/")
    uri = (f"file:{path}?cache=shared&foo=bar&ab=%62c&empty=&yes=1&off=off&n=12&word=maybe"
           f"&hex=0x1F&bad=12x&neg=-5&TRUE=true").encode()
    db = c_void_p()
    code = lib.sqlite3_open_v2(uri, ctypes.byref(db), OPEN_READWRITE | OPEN_CREATE | OPEN_URI, None)
    name = lib.sqlite3_db_filename(db, b"main")
    seen["uri open"] = code
    seen["uri filename"] = read_filename(lib, name)
    lib.sqlite3_close(db)

    memory = c_void_p()
    lib.sqlite3_open_v2(b":memory:", ctypes.byref(memory), OPEN_READWRITE | OPEN_CREATE, None)
    name = lib.sqlite3_db_filename(memory, b"main")
    seen["memory filename"] = (text(name), lib.sqlite3_uri_key(name, 0), lib.sqlite3_uri_parameter(name, b"x"))
    lib.sqlite3_close(memory)

    params = (c_char_p * 6)(b"a", b"1", b"b", b"off", b"c", b"0x10")
    made = lib.sqlite3_create_filename(b"/tmp/made.db", b"/tmp/made.db-journal", b"/tmp/made.db-wal", 3, params)
    seen["created filename"] = (
        text(made), text(lib.sqlite3_filename_journal(made)), text(lib.sqlite3_filename_wal(made)),
        read_filename(lib, made)["keys"], lib.sqlite3_uri_parameter(made, b"b"),
        lib.sqlite3_uri_boolean(made, b"b", 1), lib.sqlite3_uri_int64(made, b"c", 0),
    )
    lib.sqlite3_free_filename(made)
    lib.sqlite3_free_filename(None)
