#!/usr/bin/env python3
"""What a network client cannot make the server hold, or do to another client.

Each check runs the real server and plays a client that misbehaves: one that
sends thousands of messages on one connection, one that streams more than any
cap allows, one that asks for another client's subscription. The server must
stay up, keep its memory where it was, answer the next client, and refuse what
was not the caller's to ask for.

Unlike the other server smokes this one has no way to pass without running:
a missing server binary fails it (AUDIT-16 asked for a gate CI cannot skip).

    python scripts/net_abuse_smoke.py
"""

from __future__ import annotations

import ctypes
import os
import shutil
import socket
import struct
import subprocess
import sys
import time
import zlib

from binpath import binary_path
from broker_smoke import (
    WIRE_RESULT,
    free_port,
    query_message,
    read_pg_message,
    scram_login,
    send_pg_message,
    subscribe_message,
    wait_healthy,
    ws_open,
    ws_read_frames,
    ws_send,
)
from auth_smoke import auth_message, closed_within, pg_query, pg_startup, pg_until_ready

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SERVER = binary_path("miraidb-server")
WORK = os.path.join(ROOT, "_net_abuse_tmp")


def memory_mib(pid: int) -> float:
    """The private bytes (Windows) or resident set (Linux) of a process, in MiB."""
    if os.name == "nt":
        import ctypes.wintypes as wt

        class Counters(ctypes.Structure):
            _fields_ = [
                ("cb", wt.DWORD),
                ("PageFaultCount", wt.DWORD),
                ("PeakWorkingSetSize", ctypes.c_size_t),
                ("WorkingSetSize", ctypes.c_size_t),
                ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
                ("QuotaPagedPoolUsage", ctypes.c_size_t),
                ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
                ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
                ("PagefileUsage", ctypes.c_size_t),
                ("PeakPagefileUsage", ctypes.c_size_t),
                ("PrivateUsage", ctypes.c_size_t),
            ]

        kernel = ctypes.windll.kernel32
        handle = kernel.OpenProcess(0x1000 | 0x0010, False, pid)
        if not handle:
            return -1.0
        counters = Counters()
        counters.cb = ctypes.sizeof(counters)
        ctypes.windll.psapi.GetProcessMemoryInfo(handle, ctypes.byref(counters), counters.cb)
        kernel.CloseHandle(handle)
        return counters.PrivateUsage / (1 << 20)
    with open(f"/proc/{pid}/status") as status:
        for line in status:
            if line.startswith("VmRSS:"):
                return int(line.split()[1]) / 1024
    return -1.0


def start(name: str, *extra: str, fresh: bool = True) -> tuple[subprocess.Popen, int, str]:
    directory = os.path.join(WORK, name)
    if fresh:
        shutil.rmtree(directory, ignore_errors=True)
    os.makedirs(directory, exist_ok=True)
    port = free_port()
    environment = dict(os.environ)
    environment.pop("MIRAIDB_PG_PASSWORD", None)
    database = os.path.join(directory, "db")
    server = subprocess.Popen(
        [SERVER, database, f"--port={port}", *extra],
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=environment,
    )
    if not wait_healthy(port, server):
        server.kill()
        raise RuntimeError("server did not start: " + server.communicate()[1])
    return server, port, database


def stop(server: subprocess.Popen) -> None:
    if server.poll() is None:
        server.terminate()
    try:
        server.communicate(timeout=10)
    except subprocess.TimeoutExpired:
        server.kill()
        server.communicate()


def raw(port: int, data: bytes, read_timeout: float = 3.0) -> bytes:
    """Sends `data` on a fresh socket and reads until the server closes it."""
    sock = socket.create_connection(("127.0.0.1", port), timeout=5)
    try:
        sock.sendall(data)
        sock.settimeout(read_timeout)
        out = b""
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            out += chunk
        return out
    except OSError:
        return out if "out" in dir() else b""
    finally:
        sock.close()


def healthy(server: subprocess.Popen, port: int) -> bool:
    if server.poll() is not None:
        return False
    try:
        return b" 200 " in raw(port, b"GET /health HTTP/1.1\r\n\r\n")
    except OSError:
        return False


def pg_message(kind: bytes, body: bytes) -> bytes:
    return kind + struct.pack("!i", 4 + len(body)) + body


def frame(payload: bytes, opcode: int = 2, fin: bool = True, masked: bool = True, rsv: int = 0) -> bytes:
    """One client frame, of any length, with the header bits a test asks for."""
    head = bytes([(0x80 if fin else 0) | rsv | opcode])
    bit = 0x80 if masked else 0
    if len(payload) < 126:
        head += bytes([bit | len(payload)])
    elif len(payload) < 65536:
        head += bytes([bit | 126]) + struct.pack(">H", len(payload))
    else:
        head += bytes([bit | 127]) + struct.pack(">Q", len(payload))
    if not masked:
        return head + payload
    mask = b"\x11\x22\x33\x44"
    return head + mask + bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload))


def ws_answer(connection: socket.socket, pending: bytes, timeout: float = 5.0) -> bytes | None:
    """The payload of the next frame the server sends, or None once it closed."""
    try:
        frames, _ = ws_read_frames(connection, pending, 1, timeout)
        return frames[0][1]
    except (AssertionError, OSError):
        return None


def is_result(payload: bytes | None) -> bool:
    return payload is not None and len(payload) >= 4 and struct.unpack_from("<I", payload)[0] == WIRE_RESULT


def http_post(path: str, body: bytes, extra: bytes = b"") -> bytes:
    return (b"POST " + path.encode() + b" HTTP/1.1\r\nHost: x\r\nContent-Length: "
            + str(len(body)).encode() + b"\r\n" + extra + b"\r\n" + body)


def main() -> int:
    failures = 0

    def check(name: str, condition: bool, detail: object = "") -> None:
        nonlocal failures
        if condition:
            print(f"ok   {name}")
        else:
            failures += 1
            print(f"FAIL {name} {detail}")

    if not os.path.exists(SERVER):
        # Not a skip: this gate has to run (AUDIT-16).
        print(f"FAIL missing server binary: {SERVER}; run scripts/build.py first")
        return 1
    shutil.rmtree(WORK, ignore_errors=True)
    os.makedirs(WORK, exist_ok=True)

    # --- A long connection keeps its memory where it was (NET-4). ------------
    server, port, _ = start("long")
    try:
        connection, pending = ws_open(port)
        ws_send(connection, query_message("SELECT 1"))
        _, pending = ws_read_frames(connection, pending, 1)
        before = memory_mib(server.pid)
        message = query_message("SELECT length('" + "b" * 30000 + "')")
        for _ in range(3000):
            ws_send(connection, message)
            _, pending = ws_read_frames(connection, pending, 1)
        grown = memory_mib(server.pid) - before
        check("3000 queries of 30 KB on one WebSocket leave the memory flat", grown < 24, f"+{grown:.0f} MiB")
        connection.close()

        sock = pg_startup(port)
        pg_until_ready(sock)
        pg_query(sock, "CREATE TABLE wide (v TEXT)")
        pg_query(sock, "INSERT INTO wide VALUES (hex(randomblob(20000)))")
        pg_query(sock, "SELECT v FROM wide")
        before = memory_mib(server.pid)
        for _ in range(3000):
            pg_query(sock, "SELECT v FROM wide")
        grown = memory_mib(server.pid) - before
        check("3000 SELECTs of a 40 KB row on one PostgreSQL connection leave the memory flat",
              grown < 24, f"+{grown:.0f} MiB")
        sock.close()
        check("the server is up after the long connections", healthy(server, port))
    finally:
        stop(server)

    # --- PostgreSQL caps: COPY, prepared statements (NET-9, NET-11). --------
    server, port, _ = start("pgcaps")
    try:
        sock = pg_startup(port)
        pg_until_ready(sock)
        pg_query(sock, "CREATE TABLE loaded (a TEXT)")
        send_pg_message(sock, b"Q", b"COPY loaded FROM STDIN\x00")
        check("COPY FROM STDIN starts", read_pg_message(sock)[:1] == b"G")
        chunk = pg_message(b"d", b"x" * (1 << 20))
        try:
            for _ in range(70):
                sock.sendall(chunk)
            sock.sendall(pg_message(b"c", b""))
        except OSError:
            pass
        sock.settimeout(20)
        answers = []
        while True:
            message = read_pg_message(sock)
            answers.append(message)
            if message[:1] == b"Z":
                break
        refused = any(m[:1] == b"E" and b"54000" in m for m in answers)
        check("a COPY of 70 MiB is refused past the cap", refused, [m[:40] for m in answers])
        rows, error = pg_query(sock, "SELECT count(*) FROM loaded")
        check("the connection goes on after the refused COPY, which wrote nothing", rows == ["0"] and not error, (rows, error))
        sock.close()

        sock = pg_startup(port)
        pg_until_ready(sock)
        statement = b"SELECT '" + b"y" * (1 << 20) + b"'"
        before = memory_mib(server.pid)
        for i in range(150):
            sock.sendall(pg_message(b"P", b"s%d\x00" % i + statement + b"\x00\x00\x00"))
        sock.sendall(pg_message(b"S", b""))
        sock.settimeout(20)
        refused = False
        while True:
            message = read_pg_message(sock)
            if message[:1] == b"E" and b"54000" in message:
                refused = True
            if message[:1] == b"Z":
                break
        grown = memory_mib(server.pid) - before
        check("150 named statements of 1 MiB are refused past the cap", refused)
        check("the refused statements leave the memory bounded", grown < 120, f"+{grown:.0f} MiB")
        sock.close()
        check("the server is up after the PostgreSQL caps", healthy(server, port))
    finally:
        stop(server)

    # --- Before authentication a PostgreSQL message is small (NET-10). ------
    server, port, _ = start("pgauth", "--password=not-a-real-secret")
    try:
        sock = pg_startup(port)
        read_pg_message(sock)
        sock.sendall(b"p" + struct.pack("!i", 16 * 1024 * 1024 - 1) + b"z" * 1000)
        check("an unauthenticated 16 MiB message is cut off at once", closed_within(sock, 3))
        sock.close()
        started = time.time()
        try:
            scram_login(port, "a-wrong-guess")
            refused = False
        except AssertionError:
            refused = True
        spent = time.time() - started
        check("a wrong password is refused after a pause", refused and spent >= 0.9, f"{spent:.2f} s")
        check("the right password still opens a session", bool(scram_login(port, "not-a-real-secret")))
        check("the server is up after the unauthenticated message", healthy(server, port))
    finally:
        stop(server)

    # --- A compressed body inflates within the request cap (NET-12). -------
    server, port, _ = start("zlib")
    try:
        bomb = zlib.compress(b"\x00" * 60_000_000, 9)
        request = (b"POST /query HTTP/1.1\r\nContent-Encoding: zlib\r\nContent-Length: "
                   + str(len(bomb)).encode() + b"\r\n\r\n" + bomb)
        before = memory_mib(server.pid)
        answer = raw(port, request, 10)
        grown = memory_mib(server.pid) - before
        check(f"a {len(bomb) // 1024} KB body that inflates to 60 MB is refused", answer.startswith(b"HTTP/1.1 413"), answer[:40])
        check("the refused body did not grow the server", grown < 24, f"+{grown:.0f} MiB")
        check("the server is up after the zlib body", healthy(server, port))
    finally:
        stop(server)

    # --- Requests and frames up to their declared caps (NET-13, NET-18). ----
    server, port, _ = start("framing")
    try:
        big = query_message("SELECT length('" + "q" * 900_000 + "')")
        answer = raw(port, http_post("/query", big), 10)
        check("a 900 KB request (the cap is 1 MiB) is answered", answer.startswith(b"HTTP/1.1 200"), answer[:40])
        connection, pending = ws_open(port)
        connection.sendall(frame(query_message("SELECT length('" + "a" * 100_000 + "')")))
        check("a 100 KB WebSocket frame (the cap is 1 MiB) is answered", is_result(ws_answer(connection, pending)))
        connection.close()
        upgrade = (f"GET /wire HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                   "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n").encode()
        sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        sock.sendall(upgrade + frame(query_message("SELECT 42")))
        head = b""
        while b"\r\n\r\n" not in head:
            head += sock.recv(4096)
        check("a frame sent in the same segment as the upgrade is answered",
              is_result(ws_answer(sock, head.split(b"\r\n\r\n", 1)[1])))
        sock.close()
        body = query_message("SELECT 1")
        twice = (b"POST /query HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: "
                 + str(len(body)).encode() + b"\r\n\r\n" + body)
        answer = raw(port, twice)
        check("two Content-Length headers are refused", answer.startswith(b"HTTP/1.1 400"), answer[:40])
        chunked = (b"POST /query HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"
                   + hex(len(body))[2:].encode() + b"\r\n" + body + b"\r\n0\r\n\r\n")
        answer = raw(port, chunked)
        check("a chunked body is refused, not read as no body", answer.startswith(b"HTTP/1.1 400"), answer[:40])
        started = time.time()
        answer = raw(port, b"GET /health HTTP/1.1\r\nX: " + b"a" * 70_000, 10)
        check("a header that passes its cap without ending is refused at once",
              answer.startswith(b"HTTP/1.1 413") and time.time() - started < 5, answer[:40])
        answer = raw(port, http_post("/query", b"Upgrade: websocket\r\nSec-WebSocket-Key: x\r\n\r\n"))
        check("an Upgrade line in a body is not an upgrade", not answer.startswith(b"HTTP/1.1 101"), answer[:40])
        check("the server is up after the framing checks", healthy(server, port))
    finally:
        stop(server)

    # --- WebSocket frames follow RFC 6455 (NET-19). ------------------------
    server, port, _ = start("frames")
    try:
        def after(data: bytes) -> bytes:
            connection, pending = ws_open(port)
            connection.sendall(data)
            connection.settimeout(3)
            out = pending
            try:
                while True:
                    chunk = connection.recv(65536)
                    if not chunk:
                        break
                    out += chunk
                    if out.startswith(b"\x88") or len(out) > 60:
                        break
            except OSError:
                pass
            connection.close()
            return out

        query = query_message("SELECT 42")
        protocol_error = b"\x88\x02\x03\xea"
        check("an unmasked client frame closes with 1002", after(frame(query, masked=False)).startswith(protocol_error))
        check("a reserved bit closes with 1002", after(frame(query, rsv=0x40)).startswith(protocol_error))
        check("a reserved opcode closes with 1002", after(frame(query, opcode=3)).startswith(protocol_error))
        check("a control frame over 125 bytes closes with 1002",
              after(frame(b"p" * 300, opcode=9) + frame(query)).startswith(protocol_error))
        check("a ping is answered with its pong", after(frame(b"hi", opcode=9) + frame(query)).startswith(b"\x8a\x02hi"))
        answer = after(frame(query[:6], fin=False) + frame(query[6:], opcode=0))
        check("a message sent in two fragments is answered whole", answer.startswith(b"\x82") and is_result(answer[2:]), answer[:30])
        check("a close is answered with a close", after(frame(b"\x03\xe8", opcode=8)).startswith(b"\x88\x02\x03\xe8"))
        check("the server is up after the frame checks", healthy(server, port))
    finally:
        stop(server)

    # --- A subscription is its connection's (NET-7, NET-8). ---------------
    server, port, _ = start("owners")
    try:
        def metric(name: str) -> int:
            text = raw(port, b"GET /metrics HTTP/1.1\r\n\r\n").split(b"\r\n\r\n", 1)[1].decode()
            for line in text.splitlines():
                if line.startswith(name + " "):
                    return int(line.split()[1])
            return -1

        raw(port, http_post("/query", query_message("CREATE TABLE watched (id INTEGER PRIMARY KEY, v TEXT)")))
        connection, pending = ws_open(port)
        ws_send(connection, subscribe_message("SELECT * FROM watched"))
        frames, pending = ws_read_frames(connection, pending, 1)
        subscription = struct.unpack_from("<Q", frames[0][1], 4)[0]
        answer = raw(port, http_post("/unsubscribe", struct.pack("<IQ", 4, subscription)))
        raw(port, http_post("/query", query_message("INSERT INTO watched VALUES (1, 'x')")))
        delta = ws_answer(connection, pending, 5)
        check("another client cannot end a subscription by its id", delta is not None, answer[-20:])
        connection.close()
        time.sleep(0.5)
        baseline = metric("miraidb_subscriptions")
        for _ in range(100):
            raw(port, http_post("/subscribe", subscribe_message("SELECT * FROM watched WHERE v <> 'q'")))
        time.sleep(0.5)
        left = metric("miraidb_subscriptions")
        check("subscriptions made over HTTP go with their connection", left == baseline, f"{baseline} -> {left}")
        # A subscriber that stops reading holds one commit for the send timeout,
        # then is cut off: it used to hold every commit after it (NET-5).
        silent, silent_pending = ws_open(port)
        silent.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        ws_send(silent, subscribe_message("SELECT * FROM watched"))
        started = time.time()
        for i in range(15):
            raw(port, http_post("/query", query_message(
                f"INSERT INTO watched VALUES ({100 + i}, hex(randomblob(250000)))")), 30)
        spent = time.time() - started
        check("a subscriber that does not read holds the commits once, not each", spent < 15, f"{spent:.1f} s")
        check("the subscriber that did not read is cut off", closed_within(silent, 5))
        silent.close()
        # NOTIFY is written to PostgreSQL connections only (NET-14).
        listener, listener_pending = ws_open(port)
        ws_send(listener, query_message("LISTEN news"))
        _, listener_pending = ws_read_frames(listener, listener_pending, 1)
        raw(port, http_post("/query", query_message("NOTIFY news, 'payload'")))
        time.sleep(0.3)
        ws_send(listener, query_message("SELECT 7"))
        listener.settimeout(5)
        first = listener_pending or listener.recv(1)
        check("a NOTIFY writes no PostgreSQL bytes into a WebSocket", first[:1] == b"\x82", first[:20])
        listener.close()
        check("the server is up after the subscription checks", healthy(server, port))
    finally:
        stop(server)

    # --- Any credential closes the server, a JWT key too (NET-15). ---------
    server, port, database = start("jwtkey")
    answer = raw(port, b"GET /schema HTTP/1.1\r\nAuthorization: Bearer eyJx.eyJ5.zz\r\n\r\n")
    stop(server)
    server, port, _ = start("jwtkey", fresh=False)
    banner = server.stdout.readline()
    check("a refused anonymous bearer does not close an open server", "open)" in banner, banner.strip())
    stop(server)
    issued = subprocess.run([SERVER, database, "--issue-token=" + "e5" * 32, "--token-ttl-seconds=1"],
                            cwd=ROOT, capture_output=True, text=True, timeout=30)
    check("a token is issued", issued.returncode == 0, issued.stderr)
    time.sleep(2.5)
    server, port, _ = start("jwtkey", fresh=False)
    banner = server.stdout.readline()
    check("a database whose only token expired still has its key, and starts closed", "closed)" in banner, banner.strip())
    stop(server)

    # --- A live WebSocket loses its identity with its token (NET-17). ------
    server, port, database = start("expiry")
    stop(server)
    token = subprocess.run([SERVER, database, "--issue-token=" + "e5" * 32, "--token-ttl-seconds=3"],
                           cwd=ROOT, capture_output=True, text=True, timeout=30).stdout.strip()
    server, port, _ = start("expiry", fresh=False)
    try:
        connection, pending = ws_open(port)
        ws_send(connection, auth_message(token))
        check("AUTH with a token of three seconds", is_result(ws_answer(connection, pending)))
        ws_send(connection, query_message("SELECT 1"))
        check("the connection is served while its token holds", is_result(ws_answer(connection, b"")))
        time.sleep(4.5)
        ws_send(connection, query_message("SELECT 1"))
        answer = ws_answer(connection, b"")
        check("past its token's expiry the connection is refused", answer is not None and not is_result(answer), answer)
        check("and closed", closed_within(connection, 3))
        connection.close()
    finally:
        stop(server)

    shutil.rmtree(WORK, ignore_errors=True)
    if failures:
        print(f"{failures} check(s) failed")
        return 1
    print("network abuse smoke: all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
