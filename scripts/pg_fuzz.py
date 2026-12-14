#!/usr/bin/env python3
"""Fuzz the PostgreSQL wire: no message stream may take the server down.

One server runs on a free port. Each case opens a connection and plays a
seeded client: a startup packet (sometimes damaged), then a run of messages
drawn from what a driver sends -- simple queries, Parse/Bind/Describe/Execute/
Sync, COPY data, Flush, Terminate -- each kept whole or damaged (a length that
lies, a cut body, a wrong kind, random bytes). The server may answer anything
or close the connection. After every case a fresh, well-behaved client must
still connect and get `SELECT 1` back, and the process must still be running
(AUDIT-14 Q6, DE-40):

    python3 scripts/pg_fuzz.py --seconds 60
    python3 scripts/pg_fuzz.py --cases 500 --seed 3

Exit code 0 means the server answered after every case.
"""

from __future__ import annotations

import argparse
import os
import random
import shutil
import socket
import struct
import subprocess
import sys
import time

from binpath import binary_path
from broker_smoke import free_port

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

SQL = [
    "SELECT 1",
    "SELECT * FROM t",
    "INSERT INTO t (v) VALUES ('x')",
    "UPDATE t SET v = v || 'y' WHERE id < 3",
    "DELETE FROM t WHERE id > 50",
    "SELECT $1::int + 1",
    "BEGIN",
    "COMMIT",
    "ROLLBACK",
    "COPY t FROM STDIN",
    "COPY t TO STDOUT",
    "SELECT count(*) FROM t GROUP BY v",
    "SELECT * FROM nope",
    "SELEC broken",
    "",
    ";",
    "SELECT 'unterminated",
    "LISTEN chan",
    "NOTIFY chan, 'hi'",
    "SET search_path TO public",
    "SHOW server_version",
]


def message(kind: bytes, body: bytes) -> bytes:
    return kind + struct.pack("!I", len(body) + 4) + body


def cstring(text: str) -> bytes:
    return text.encode() + b"\x00"


def startup_packet(rng: random.Random) -> bytes:
    body = struct.pack("!I", 196608) + b"user\x00fuzz\x00database\x00miraidb\x00\x00"
    packet = struct.pack("!I", len(body) + 4) + body
    if rng.random() < 0.25:
        return damage(rng, packet)
    if rng.random() < 0.05:
        # SSLRequest and CancelRequest, which a driver may send first.
        return struct.pack("!II", 8, 80877103) if rng.random() < 0.5 else struct.pack("!IIII", 16, 80877102, 1, 2)
    return packet


def driver_message(rng: random.Random) -> bytes:
    sql = rng.choice(SQL)
    kind = rng.choice("QQQPBDESHdcfCX")
    if kind == "Q":
        return message(b"Q", cstring(sql))
    if kind == "P":
        count = rng.choice([0, 1, 2, 0xFFFF])
        types = b"".join(struct.pack("!I", rng.choice([0, 23, 25, 0xFFFFFFFF])) for _ in range(min(count, 3)))
        return message(b"P", cstring(rng.choice(["", "s1"])) + cstring(sql) + struct.pack("!H", count) + types)
    if kind == "B":
        values = b""
        count = rng.choice([0, 1, 2, 0x7FFF])
        for _ in range(min(count, 2)):
            value = rng.choice([b"1", b"abc", b"", rng.randbytes(rng.randint(0, 20))])
            length = rng.choice([len(value), -1, len(value) + 100, 0x7FFFFFFF])
            values += struct.pack("!i", length) + value
        formats = rng.choice([b"\x00\x00", b"\x00\x01\x00\x01", b"\x00\x05\x00\x02"])
        return message(b"B", cstring(rng.choice(["", "p1"])) + cstring(rng.choice(["", "s1"])) + formats + struct.pack("!H", count) + values + b"\x00\x00")
    if kind == "D":
        return message(b"D", rng.choice([b"S", b"P", b"Z"]) + cstring(rng.choice(["", "s1", "p1"])))
    if kind == "E":
        return message(b"E", cstring(rng.choice(["", "p1"])) + struct.pack("!i", rng.choice([0, 1, -1, 1000000])))
    if kind == "C":
        return message(b"C", rng.choice([b"S", b"P", b"Q"]) + cstring(rng.choice(["", "s1"])))
    if kind == "d":
        return message(b"d", rng.choice([b"1\tline\n", b"\\N\t\\N\n", rng.randbytes(rng.randint(0, 64))]))
    if kind == "c":
        return message(b"c", b"")
    if kind == "f":
        return message(b"f", cstring("given up"))
    if kind == "H":
        return message(b"H", b"")
    if kind == "S":
        return message(b"S", b"")
    return message(b"X", b"")


def damage(rng: random.Random, data: bytes) -> bytes:
    data = bytearray(data)
    kind = rng.choice(["length", "cut", "flip", "kind", "random", "huge"])
    if kind == "length" and len(data) >= 5:
        struct.pack_into("!I", data, 1 if data[:1].isalpha() else 0, rng.choice([0, 3, 4, 5, len(data) + 50, 0x7FFFFFFF, 0xFFFFFFFF]))
    elif kind == "cut":
        del data[rng.randrange(len(data) + 1):]
    elif kind == "flip" and data:
        for _ in range(rng.randint(1, 4)):
            data[rng.randrange(len(data))] ^= 1 << rng.randrange(8)
    elif kind == "kind" and data:
        data[0] = rng.randrange(256)
    elif kind == "huge":
        # A length that promises far more than arrives.
        return b"Q" + struct.pack("!I", rng.choice([1 << 24, 1 << 30])) + b"SELECT 1\x00"
    else:
        return rng.randbytes(rng.randint(1, 64))
    return bytes(data)


def drain(sock: socket.socket, seconds: float) -> None:
    sock.settimeout(seconds)
    try:
        while sock.recv(65536):
            pass
    except (socket.timeout, OSError):
        pass


def read_message(sock: socket.socket) -> tuple[bytes, bytes]:
    head = b""
    while len(head) < 5:
        chunk = sock.recv(5 - len(head))
        if not chunk:
            raise EOFError("closed")
        head += chunk
    length = struct.unpack("!I", head[1:5])[0]
    body = b""
    while len(body) < length - 4:
        chunk = sock.recv(length - 4 - len(body))
        if not chunk:
            raise EOFError("closed")
        body += chunk
    return head[:1], body


def healthy(port: int) -> str | None:
    """None when a well-behaved client gets SELECT 1 back; else what went wrong."""
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
            body = struct.pack("!I", 196608) + b"user\x00check\x00database\x00miraidb\x00\x00"
            sock.sendall(struct.pack("!I", len(body) + 4) + body)
            while read_message(sock)[0] != b"Z":
                pass
            sock.sendall(message(b"Q", cstring("SELECT 1")))
            row = None
            while True:
                kind, body = read_message(sock)
                if kind == b"D":
                    row = body
                if kind == b"Z":
                    break
            if row is None or not row.endswith(b"1"):
                return f"SELECT 1 answered {row!r}"
            sock.sendall(message(b"X", b""))
    except (OSError, EOFError) as e:
        return f"{type(e).__name__}: {e}"
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--server", default=binary_path("miraidb-server"))
    parser.add_argument("--cli", default=binary_path("miraidb"))
    parser.add_argument("--cases", type=int, default=400)
    parser.add_argument("--seconds", type=float, default=0, help="stop after this long, whatever the count")
    parser.add_argument("--seed", type=int, default=1)
    args = parser.parse_args()
    for binary in (args.server, args.cli):
        if not os.path.isfile(binary):
            print(f"pg fuzz: no binary at {binary}; build first", file=sys.stderr)
            return 1
    database = os.path.join(ROOT, "_pg_fuzz_db")
    shutil.rmtree(database, ignore_errors=True)
    subprocess.run([args.cli, "sql", database, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"], check=True, capture_output=True)
    subprocess.run([args.cli, "sql", database, "INSERT INTO t (v) SELECT 'r' || value FROM generate_series(1, 40)"], check=True, capture_output=True)
    port = free_port()
    server = subprocess.Popen([args.server, database, f"--port={port}", "--any"], cwd=ROOT, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    rng = random.Random(args.seed)
    problem = None
    case = 0
    started = time.monotonic()
    try:
        deadline = time.monotonic() + 15
        while healthy(port) is not None:
            if time.monotonic() > deadline or server.poll() is not None:
                print("pg fuzz: the server did not start", file=sys.stderr)
                return 1
            time.sleep(0.2)
        while case < args.cases and not (args.seconds and time.monotonic() - started > args.seconds):
            case += 1
            stream = [startup_packet(rng)]
            for _ in range(rng.randint(1, 12)):
                piece = driver_message(rng)
                stream.append(damage(rng, piece) if rng.random() < 0.2 else piece)
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
                    for piece in stream:
                        sock.sendall(piece)
                    drain(sock, 0.3)
            except OSError:
                pass
            if server.poll() is not None:
                problem = f"case {case}: the server exited with {server.returncode}"
                break
            trouble = healthy(port)
            if trouble is not None:
                problem = f"case {case}: the next client failed: {trouble}"
                break
    finally:
        if server.poll() is None:
            server.terminate()
        try:
            _, err = server.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            server.kill()
            _, err = server.communicate()
        shutil.rmtree(database, ignore_errors=True)
    elapsed = time.monotonic() - started
    if problem:
        print(f"  {problem}")
        tail = (err or "").strip().splitlines()[-5:]
        for line in tail:
            print(f"  server: {line}")
    print(f"pg fuzz: {case} client(s) in {elapsed:.1f}s; {1 if problem else 0} problem(s)")
    return 1 if problem else 0


if __name__ == "__main__":
    raise SystemExit(main())
