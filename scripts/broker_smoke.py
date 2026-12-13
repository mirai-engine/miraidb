#!/usr/bin/env python3
"""Broker check: one process owns the database, others speak the wire to it.

The server is a real process holding the directory lock; the clients below are
this script, talking HTTP with the wire messages the engine documents. It proves
the two claims broker mode makes:

* several clients read and write the same database without opening it
  themselves, and each request carries the commit sequence it saw;
* the owner is the only writer: a second server on the same directory is refused
  with `locked` and the owner's pid;
* a client cannot reach outside the database (a file path, a module, an export),
  and a subscription keeps the connection open without
  stopping anyone else, and a write from another client arrives as a delta on
  that socket (the commit happens on the writer's thread and the frame is written
  to the subscriber's socket under that socket's lock).

    python scripts/broker_smoke.py

The database lives in `_broker_tmp/` inside the repository so the path handed to
the Windows binary is the same one it can open.
"""

from __future__ import annotations

import concurrent.futures
import http.client
import os
import random
import shutil
import socket
import struct
import subprocess
import sys
import time

from binpath import binary_path

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SERVER = binary_path("miraidb-server")

WIRE_QUERY = 2
WIRE_SUBSCRIBE = 3
WIRE_UNSUBSCRIBE = 4
WIRE_RESULT = 10
WIRE_SNAPSHOT = 11
WIRE_DELTA = 12
WIRE_ERROR = 13

# Value kinds, in the order of the engine's enum.
NULL, DEFAULT, BOOL, INT, UINT, FLOAT, TEXT = range(7)


def encode_string(text: str) -> bytes:
    raw = text.encode()
    return struct.pack("<I", len(raw)) + raw


def query_message(sql: str) -> bytes:
    return struct.pack("<I", WIRE_QUERY) + encode_string(sql) + struct.pack("<I", 0)


def read_value(data: bytes, at: int):
    kind = data[at]
    at += 1
    if kind in (NULL, DEFAULT):
        return None, at
    if kind == BOOL:
        return data[at] != 0, at + 1
    if kind in (INT,):
        return struct.unpack_from("<q", data, at)[0], at + 8
    if kind == UINT:
        return struct.unpack_from("<Q", data, at)[0], at + 8
    if kind == FLOAT:
        return struct.unpack_from("<d", data, at)[0], at + 8
    if kind == TEXT:
        size = struct.unpack_from("<I", data, at)[0]
        at += 4
        return data[at : at + size].decode(), at + size
    raise AssertionError(f"unhandled value kind {kind}")


def decode(data: bytes):
    kind = struct.unpack_from("<I", data, 0)[0]
    if kind == WIRE_ERROR:
        # The error message is kind, then the string: the length sits after the
        # kind, not in its place. Reading the kind as the length (which this did)
        # cut the message at the wrong byte and matched nothing.
        error_kind = struct.unpack_from("<I", data, 4)[0]
        size = struct.unpack_from("<I", data, 8)[0]
        raise RuntimeError(f"{data[12 : 12 + size].decode()} (kind {error_kind})")
    assert kind == WIRE_RESULT, f"unexpected message kind {kind}"
    at = 4
    commit_seq = struct.unpack_from("<Q", data, at)[0]
    at += 8
    at += 8  # row_bytes
    affected = struct.unpack_from("<I", data, at)[0]
    at += 4
    at += 4  # result kind
    columns = struct.unpack_from("<I", data, at)[0]
    at += 4
    names = []
    for _ in range(columns):
        size = struct.unpack_from("<I", data, at)[0]
        at += 4
        names.append(data[at : at + size].decode())
        at += size
    count = struct.unpack_from("<I", data, at)[0]
    at += 4
    rows = []
    for _ in range(count):
        values = struct.unpack_from("<I", data, at)[0]
        at += 4
        row = []
        for _ in range(values):
            value, at = read_value(data, at)
            row.append(value)
        rows.append(row)
    return {"commit_seq": commit_seq, "affected": affected, "columns": names, "rows": rows}


def post(port: int, sql: str):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        connection.request("POST", "/query", body=query_message(sql))
        return decode(connection.getresponse().read())
    finally:
        connection.close()


def free_port() -> int:
    """A port no one listens on, below the ranges the OS hands out on its own.

    Port 0 gave one from the ephemeral range, and between closing the probe and
    the server binding it, any outgoing connection on the machine could be given
    the same port (AUDIT-16 QA-26). Below 32768 (Linux's range starts there,
    Windows' at 49152) only a process that asks for the port by number takes it.
    """
    rng = random.SystemRandom()
    for _ in range(200):
        port = rng.randrange(20000, 32000)
        with socket.socket() as probe:
            try:
                probe.bind(("127.0.0.1", port))
            except OSError:
                continue
            return port
    raise RuntimeError("no free port between 20000 and 32000")


def read_pg_message(sock) -> bytes:
    """One frontend/backend message: a type byte and a length that counts itself."""
    head = sock.recv(5)
    while len(head) < 5:
        more = sock.recv(5 - len(head))
        if not more:
            raise AssertionError("the server closed during the startup")
        head += more
    length = struct.unpack("!i", head[1:5])[0]
    body = b""
    while len(body) < length - 4:
        chunk = sock.recv(length - 4 - len(body))
        if not chunk:
            raise AssertionError("the server closed mid-message")
        body += chunk
    return head + body


def send_pg_message(sock, kind: bytes, body: bytes) -> None:
    sock.sendall(kind + struct.pack("!i", len(body) + 4) + body)


def scram_login(port: int, password: str, user: str = "root", keep: bool = False):
    """A SCRAM-SHA-256 client in the standard library, so the gate needs no driver.

    Answers the SASLInitialResponse, checks the server's signature, and returns
    the server-final text (with the socket, still open, when `keep` is set).
    Raises when the server refuses or proves a different password than the one
    this function was given.
    """
    import base64
    import hashlib
    import hmac

    sock = socket.create_connection(("127.0.0.1", port), timeout=5)
    startup = b"user\x00" + user.encode() + b"\x00database\x00x\x00\x00"
    sock.sendall(struct.pack("!ii", 4 + len(startup), 196608) + startup)

    greeting = read_pg_message(sock)
    if greeting[0:1] != b"R" or struct.unpack("!i", greeting[5:9])[0] != 10:
        sock.close()
        raise AssertionError(f"expected AuthenticationSASL, got {greeting[:9]!r}")
    mechanisms = greeting[9:].split(b"\x00")
    if b"SCRAM-SHA-256" not in mechanisms:
        sock.close()
        raise AssertionError(f"SCRAM-SHA-256 not offered: {mechanisms}")

    nonce = base64.b64encode(os.urandom(18)).decode().rstrip("=")
    client_first_bare = f"n={user},r={nonce}"
    initial = b"n,," + client_first_bare.encode()
    send_pg_message(sock, b"p", b"SCRAM-SHA-256\x00" + struct.pack("!i", len(initial)) + initial)

    challenge = read_pg_message(sock)
    if challenge[0:1] != b"R" or struct.unpack("!i", challenge[5:9])[0] != 11:
        sock.close()
        raise AssertionError(f"expected SASLContinue, got {challenge[:9]!r}")
    server_first = challenge[9:].decode()
    attributes = dict(pair.split("=", 1) for pair in server_first.split(","))
    salt = base64.b64decode(attributes["s"])
    iterations = int(attributes["i"])
    combined = attributes["r"]
    if not combined.startswith(nonce):
        sock.close()
        raise AssertionError("the server's nonce does not extend the client's")

    salted = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, iterations)
    client_key = hmac.new(salted, b"Client Key", "sha256").digest()
    stored_key = hashlib.sha256(client_key).digest()
    without_proof = f"c=biws,r={combined}"
    auth_message = f"{client_first_bare},{server_first},{without_proof}".encode()
    client_signature = hmac.new(stored_key, auth_message, "sha256").digest()
    proof = bytes(left ^ right for left, right in zip(client_key, client_signature))
    send_pg_message(sock, b"p", without_proof.encode() + b",p=" + base64.b64encode(proof))

    final = read_pg_message(sock)
    if final[0:1] == b"E":
        sock.close()
        raise AssertionError("the server refused the password")
    if final[0:1] != b"R" or struct.unpack("!i", final[5:9])[0] != 12:
        sock.close()
        raise AssertionError(f"expected SASLFinal, got {final[:9]!r}")
    server_key = hmac.new(salted, b"Server Key", "sha256").digest()
    expected = base64.b64encode(hmac.new(server_key, auth_message, "sha256").digest()).decode()
    if final[9:].decode() != "v=" + expected:
        sock.close()
        raise AssertionError("the server proved a different password")
    if keep:
        return final[9:], sock
    sock.close()
    return final[9:]


def wait_healthy(port: int, process: subprocess.Popen) -> bool:
    deadline = time.time() + 20
    while time.time() < deadline:
        if process.poll() is not None:
            return False
        try:
            connection = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
            connection.request("GET", "/health")
            if connection.getresponse().status == 200:
                return True
        except OSError:
            pass
        finally:
            try:
                connection.close()
            except Exception:
                pass
        time.sleep(0.05)
    return False


def subscribe_message(*sqls: str) -> bytes:
    out = struct.pack("<I", WIRE_SUBSCRIBE) + struct.pack("<I", len(sqls))
    for sql in sqls:
        out += encode_string(sql)
    return out


def ws_open(port: int):
    """Opens one WebSocket connection and completes the upgrade handshake."""
    connection = socket.create_connection(("127.0.0.1", port), timeout=20)
    key = "dGhlIHNhbXBsZSBub25jZQ=="
    request = (
        "GET /wire HTTP/1.1\r\n"
        f"Host: 127.0.0.1:{port}\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n"
    )
    connection.sendall(request.encode())
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = connection.recv(4096)
        if not chunk:
            raise AssertionError("the server closed during the upgrade")
        head += chunk
    status = head.split(b"\r\n", 1)[0]
    assert b"101" in status, status
    return connection, head.split(b"\r\n\r\n", 1)[1]


def ws_frame(payload: bytes) -> bytes:
    """One masked binary frame, the way a client writes it."""
    head = bytes([0x82])
    if len(payload) < 126:
        head += bytes([0x80 | len(payload)])
    else:
        head += bytes([0x80 | 126]) + struct.pack(">H", len(payload))
    mask = b"\x01\x02\x03\x04"
    body = bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload))
    return head + mask + body


def ws_send(connection, payload: bytes) -> None:
    connection.sendall(ws_frame(payload))


def ws_read_frames(connection, pending: bytes, want: int, timeout: float = 10.0):
    """Reads `want` frames, returning them and the bytes after the last one."""
    frames = []
    buffer = pending
    deadline = time.time() + timeout
    while len(frames) < want:
        while len(buffer) >= 2:
            opcode = buffer[0] & 0x0F
            length = buffer[1] & 0x7F
            offset = 2
            if length == 126:
                if len(buffer) < 4:
                    break
                length = struct.unpack_from(">H", buffer, 2)[0]
                offset = 4
            elif length == 127:
                if len(buffer) < 10:
                    break
                length = struct.unpack_from(">Q", buffer, 2)[0]
                offset = 10
            if len(buffer) < offset + length:
                break
            frames.append((opcode, buffer[offset : offset + length]))
            buffer = buffer[offset + length :]
            if len(frames) >= want:
                break
        if len(frames) >= want:
            break
        connection.settimeout(max(0.05, deadline - time.time()))
        try:
            chunk = connection.recv(4096)
        except socket.timeout:
            raise AssertionError(f"no frame after {timeout}s (have {len(frames)} of {want})")
        if not chunk:
            raise AssertionError(f"the server closed after {len(frames)} of {want} frames")
        buffer += chunk
    return frames, buffer


def read_rows(data: bytes, at: int):
    count = struct.unpack_from("<I", data, at)[0]
    at += 4
    rows = []
    for _ in range(count):
        values = struct.unpack_from("<I", data, at)[0]
        at += 4
        row = []
        for _ in range(values):
            value, at = read_value(data, at)
            row.append(value)
        rows.append(row)
    return rows, at


def decode_delta(data: bytes):
    """The delta message: id, query index, table, inserts, deletes."""
    kind = struct.unpack_from("<I", data, 0)[0]
    assert kind == WIRE_DELTA, f"unexpected message kind {kind}"
    at = 4
    subscription = struct.unpack_from("<Q", data, at)[0]
    at += 8
    query = struct.unpack_from("<I", data, at)[0]
    at += 4
    size = struct.unpack_from("<I", data, at)[0]
    at += 4
    table = data[at : at + size].decode()
    at += size
    inserts, at = read_rows(data, at)
    deletes, at = read_rows(data, at)
    return {"id": subscription, "query": query, "table": table, "inserts": inserts, "deletes": deletes}


def main() -> int:
    failures = 0

    def check(name: str, condition: bool, detail: str = "") -> None:
        nonlocal failures
        if condition:
            print(f"ok   {name}")
        else:
            failures += 1
            print(f"FAIL {name} {detail}")

    if not os.path.exists(SERVER):
        print(f"missing server binary: {SERVER}; run scripts/build.py first")
        return 2

    work = os.path.join(ROOT, "_broker_tmp")
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work, exist_ok=True)
    port = free_port()
    server = subprocess.Popen(
        [SERVER, "_broker_tmp/db", f"--port={port}"],
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        check("the server owns the database", wait_healthy(port, server))

        # A PostgreSQL client opens with an SSLRequest before anything else. The
        # answer is one byte: 'N' when the server has no TLS. Answering the
        # authentication request instead desynchronised libpq, whose default
        # sslmode is `prefer`, so psql and psycopg could not connect at all.
        with socket.create_connection(("127.0.0.1", port), timeout=5) as probe:
            probe.sendall(struct.pack("!ii", 8, 80877103))
            answer = probe.recv(1)
        check("an SSLRequest is answered N on the PostgreSQL port", answer == b"N", repr(answer))
        # After the refusal the same socket carries the plaintext startup: the
        # engine's own PostgreSQL path answers ReadyForQuery for a query.
        with socket.create_connection(("127.0.0.1", port), timeout=5) as session:
            session.sendall(struct.pack("!ii", 8, 80877103))
            assert session.recv(1) == b"N"
            startup = b"user\x00root\x00database\x00x\x00\x00"
            session.sendall(struct.pack("!ii", 4 + len(startup), 196608) + startup)
            seen = b""
            deadline = time.time() + 5
            while b"Z" not in seen and time.time() < deadline:
                chunk = session.recv(4096)
                if not chunk:
                    break
                seen += chunk
        check("the startup completes after the refusal", b"Z" in seen, seen[:40])

        # An array travels in PostgreSQL's own form: the column names the array
        # type (1009 is text[]) and the value is `{a,b}`. A driver decodes it with
        # the type, so both have to be right.
        with socket.create_connection(("127.0.0.1", port), timeout=5) as session:
            startup = b"user\x00root\x00database\x00x\x00\x00"
            session.sendall(struct.pack("!ii", 4 + len(startup), 196608) + startup)
            greeting = b""
            while b"Z" not in greeting:
                chunk = session.recv(4096)
                if not chunk:
                    raise AssertionError("the server closed during the startup")
                greeting += chunk
            send_pg_message(session, b"Q", b"SELECT ARRAY['a','b'] AS tags\x00")
            answer = b""
            deadline = time.time() + 5
            while b"Z" not in answer and time.time() < deadline:
                chunk = session.recv(4096)
                if not chunk:
                    break
                answer += chunk
        check("an array column reports the array type", b"\x00\x00\x03\xf1" in answer,
              answer[:48].hex())
        check("an array value travels as {a,b}", b"{a,b}" in answer, answer[-60:])

        # PostgreSQL authenticates a password with SCRAM-SHA-256: the client
        # proves it without sending it, and the server proves it too. A second
        # server with --password is what checks the whole exchange, with the
        # standard library as the client so no driver has to be installed.
        auth_port = free_port()
        auth_server = subprocess.Popen(
            [SERVER, "_broker_tmp/auth_db", f"--port={auth_port}", "--password=s3cret"],
            cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            check("the password server owns the database", wait_healthy(auth_port, auth_server))
            try:
                final = scram_login(auth_port, "s3cret")
                check("SCRAM-SHA-256 accepts the right password", final.startswith(b"v="), repr(final[:20]))
            except AssertionError as exc:
                check("SCRAM-SHA-256 accepts the right password", False, str(exc))
            try:
                scram_login(auth_port, "wrong")
                check("SCRAM-SHA-256 refuses the wrong password", False, "it accepted")
            except AssertionError as exc:
                check("SCRAM-SHA-256 refuses the wrong password", "refused" in str(exc), str(exc))
            # A plain startup, with no SASL message at all, gets an error rather
            # than a session: the exchange is not optional once a password is set.
            with socket.create_connection(("127.0.0.1", auth_port), timeout=5) as plain:
                startup = b"user\x00root\x00database\x00x\x00\x00"
                plain.sendall(struct.pack("!ii", 4 + len(startup), 196608) + startup)
                greeting = read_pg_message(plain)
                send_pg_message(plain, b"Q", b"SELECT 1\x00")
                answer = read_pg_message(plain)
            check("a query before authenticating is refused",
                  answer[0:1] == b"E", answer[:9])
        finally:
            if auth_server.poll() is None:
                auth_server.terminate()
                try:
                    auth_server.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    auth_server.kill()

        # Client A creates and writes; client B reads the same state.
        check("create through the broker", post(port, "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)")["affected"] >= 0)
        first = post(port, "INSERT INTO notes (id, body) VALUES (1, 'one'), (2, 'two')")
        check("write through the broker", first["commit_seq"] > 1, str(first))

        read = post(port, "SELECT count(*) AS n FROM notes")
        check("another client reads the write", read["rows"] == [[2]], str(read["rows"]))
        check("the read carries the commit", read["commit_seq"] == first["commit_seq"], str(read))

        # A second writer on the same directory is refused, with the owner named.
        second = subprocess.run(
            [SERVER, "_broker_tmp/db", f"--port={free_port()}"],
            cwd=ROOT,
            capture_output=True,
            text=True,
            timeout=20,
        )
        check("a second owner is refused", second.returncode != 0, second.stdout + second.stderr)
        check("the refusal names the lock", "locked" in (second.stderr + second.stdout).lower(), second.stderr)

        # Several clients at once: the server is one owner, the readers do not
        # wait on each other.
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            answers = list(pool.map(lambda _: post(port, "SELECT count(*) AS n FROM notes")["rows"], range(6)))
        check("six concurrent readers agree", all(answer == [[2]] for answer in answers), str(answers))

        # A write from one client is visible to the next read from another.
        post(port, "INSERT INTO notes (id, body) VALUES (3, 'three')")
        after = post(port, "SELECT count(*) AS n FROM notes")
        check("a later read sees the later write", after["rows"] == [[3]], str(after["rows"]))
        check("the commit sequence moved", after["commit_seq"] > first["commit_seq"], str(after["commit_seq"]))

        # A client cannot reach outside the database unless the server was started
        # to allow it: the path or module name would be the client's, not the
        # operator's.
        for statement, name in (
            ("ATTACH '_broker_tmp/db' AS other", "attach a file"),
            ("LOAD EXTENSION nowhere AT '127.0.0.1:1'", "load an extension"),
            ("VACUUM INTO '_broker_tmp/out.db'", "write a file"),
        ):
            try:
                post(port, statement)
                check(f"a remote client cannot {name}", False, "it was allowed")
            except RuntimeError as exc:
                check(f"a remote client cannot {name}", "disabled for this database" in str(exc), str(exc))

        # A subscription stays open while another client works: before the server
        # served one connection at a time, this request never came back.
        subscriber, pending = ws_open(port)
        try:
            ws_send(subscriber, subscribe_message("SELECT id, body FROM notes"))
            frames, pending = ws_read_frames(subscriber, pending, 1)
            kind = struct.unpack_from("<I", frames[0][1], 0)[0]
            check("a subscription answers with a snapshot", kind == WIRE_SNAPSHOT, str(kind))
            query_sets = struct.unpack_from("<I", frames[0][1], 20)[0]
            snapshot_rows = struct.unpack_from("<I", frames[0][1], 24)[0]
            check("the snapshot has one query", query_sets == 1, str(query_sets))
            check("the snapshot carries the rows", snapshot_rows == 3, str(snapshot_rows))

            # The subscriber is holding the connection open. Another client must
            # still be served, and its write must reach the subscriber.
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                writer = pool.submit(post, port, "INSERT INTO notes (id, body) VALUES (4, 'four')")
                reader = pool.submit(post, port, "SELECT count(*) AS n FROM notes")
                write = writer.result(timeout=20)
                read = reader.result(timeout=20)
            # The two requests race, so the read may land before or after the
            # write. What matters is that it answered at all: the subscriber was
            # holding a connection open at the time.
            check(
                "another client is served beside a subscriber",
                read["rows"] in ([[3]], [[4]]),
                str(read["rows"]),
            )
            check("the write committed", write["commit_seq"] > 0, str(write))
            check("the write is there afterwards", post(port, "SELECT count(*) AS n FROM notes")["rows"] == [[4]])

            frames, pending = ws_read_frames(subscriber, pending, 1)
            delta = decode_delta(frames[0][1])
            check("the commit reaches the subscriber", delta["table"] == "notes", str(delta))
            check("the delta inserts the new row", delta["inserts"] == [[4, "four"]], str(delta["inserts"]))
            check("the delta deletes nothing", delta["deletes"] == [], str(delta["deletes"]))

            # Two frames in one segment: the loop must drain both, not one.
            subscriber.sendall(
                ws_frame(subscribe_message("SELECT count(*) AS n FROM notes"))
                + ws_frame(struct.pack("<I", WIRE_UNSUBSCRIBE) + struct.pack("<Q", delta["id"]))
            )
            frames, pending = ws_read_frames(subscriber, pending, 2)
            kinds = [struct.unpack_from("<I", frame[1], 0)[0] for frame in frames]
            check("two frames in one read both answer", kinds == [WIRE_SNAPSHOT, WIRE_RESULT], str(kinds))
        finally:
            subscriber.close()

        # A second subscriber, opened after the first one left, also works.
        other, pending = ws_open(port)
        try:
            ws_send(other, subscribe_message("SELECT id FROM notes"))
            frames, pending = ws_read_frames(other, pending, 1)
            check("a second subscriber gets its own snapshot", len(frames) == 1, str(len(frames)))
        finally:
            other.close()

        # A client may close without telling the server; the next one still works.
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
        connection.request("POST", "/query", body=query_message("SELECT 1 AS one"))
        connection.close()
        still = post(port, "SELECT count(*) AS n FROM notes")
        check("a dropped client does not disturb the owner", still["rows"] == [[4]], str(still["rows"]))
        # A statement that outlives its budget is cancelled, and the server keeps
        # serving: it is a second server (the first owns `_broker_tmp/db`) started
        # with a 300 ms limit.
        limited_db = "_broker_tmp/limited"
        limited_port = free_port()
        limited = subprocess.Popen(
            [SERVER, limited_db, f"--port={limited_port}", "--statement-timeout-ms=300"],
            cwd=ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            check("the limited server starts", wait_healthy(limited_port, limited))
            post_limited = lambda sql: post(limited_port, sql)  # noqa: E731
            post_limited("CREATE TABLE wide (id INTEGER PRIMARY KEY, v TEXT)")
            rows = ",".join(f"({i}, 'x')" for i in range(1, 401))
            post_limited(f"INSERT INTO wide (id, v) VALUES {rows}")
            started = time.time()
            try:
                post_limited(
                    "SELECT count(*) AS n FROM wide a, wide b, wide c, wide d"
                )
                check("a statement over the time limit is cancelled", False, "it answered")
            except RuntimeError as exc:
                elapsed = time.time() - started
                check(
                    "a statement over the time limit is cancelled",
                    "cancelled" in str(exc).lower(),
                    str(exc),
                )
                check("the cancel arrives near the limit", elapsed < 30, f"{elapsed:.1f}s")
            # The process survived, the lock was released and the next statement
            # runs: a cancelled statement is an error, not a crash.
            check("the server still answers after a cancel", post_limited("SELECT 1 AS one")["rows"] == [[1]])
            check("the cancelled statement left the table alone", post_limited("SELECT count(*) AS n FROM wide")["rows"] == [[400]])
        finally:
            if limited.poll() is None:
                limited.terminate()
                try:
                    limited.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    limited.kill()
    finally:
        if server.poll() is None:
            server.terminate()
            try:
                server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                server.kill()
        shutil.rmtree(work, ignore_errors=True)

    print("broker smoke: ok" if failures == 0 else f"broker smoke: {failures} failure(s)")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
