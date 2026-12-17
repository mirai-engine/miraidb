#!/usr/bin/env python3
"""Who a server's client is, on each front: HTTP, WebSocket and PostgreSQL.

A server with credentials is closed. It has them when it was given a PostgreSQL
password, when its database issued a token, or with --closed, and then a client
that does not prove who it is gets refused. A server without them accepts every
client and warns when it starts. Whatever the server, a client cannot reach what
decides identities: it cannot read the key that signs tokens, write grants, or
name its own identity.

The script runs the real server three times on one database:

* open: the startup warning, anonymous statements answered, and the
  credentials refused on HTTP and on PostgreSQL;
* closed by an issued token: 401 without a token or with a wrong one, the
  request running as its token's identity, a WebSocket answered only after
  AUTH (or a token on its upgrade), and PostgreSQL refused, since it has no
  password to prove;
* closed by a password: SCRAM opens the PostgreSQL session, and the session
  runs as nobody, not as the identity an HTTP request left behind.

    python scripts/auth_smoke.py
"""

from __future__ import annotations

import http.client
import os
import shutil
import socket
import struct
import subprocess
import sys
import time

from binpath import binary_path
from broker_smoke import (
    WIRE_DELTA,
    WIRE_ERROR,
    WIRE_RESULT,
    WIRE_SNAPSHOT,
    decode,
    encode_string,
    free_port,
    query_message,
    read_pg_message,
    scram_login,
    send_pg_message,
    subscribe_message,
    wait_healthy,
    ws_read_frames,
    ws_send,
)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SERVER = binary_path("miraidb-server")
WIRE_AUTH = 5
WIRE_SUBSCRIPTION_CLOSED = 14
ANA = "a1" * 32


def auth_message(token: str) -> bytes:
    return struct.pack("<I", WIRE_AUTH) + encode_string(token)


def http_query(port: int, sql: str, token: str | None = None):
    """POST /query and answer (status, decoded result or error text)."""
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        headers = {"Authorization": f"Bearer {token}"} if token is not None else {}
        connection.request("POST", "/query", body=query_message(sql), headers=headers)
        response = connection.getresponse()
        body = response.read()
        if response.status != 200:
            return response.status, body.decode(errors="replace")
        try:
            return 200, decode(body)
        except RuntimeError as exc:
            return 200, str(exc)
    finally:
        connection.close()


def closed_within(sock: socket.socket, seconds: float) -> bool:
    """Answers whether the server closes the socket within the given time."""
    sock.settimeout(0.2)
    deadline = time.time() + seconds
    while time.time() < deadline:
        try:
            if sock.recv(4096) == b"":
                return True
        except socket.timeout:
            continue
        except OSError:
            return True
    return False


def ws_connect(port: int, token: str | None = None):
    """Opens a WebSocket, with a bearer token on the upgrade when given."""
    connection = socket.create_connection(("127.0.0.1", port), timeout=10)
    authorization = f"Authorization: Bearer {token}\r\n" if token else ""
    request = (
        "GET /wire HTTP/1.1\r\n"
        f"Host: 127.0.0.1:{port}\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        f"{authorization}"
        "Sec-WebSocket-Version: 13\r\n\r\n"
    )
    connection.sendall(request.encode())
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = connection.recv(4096)
        if not chunk:
            break
        head += chunk
    status = head.split(b"\r\n", 1)[0]
    return connection, status, head.split(b"\r\n\r\n", 1)[1] if b"\r\n\r\n" in head else b""


def ws_ask(connection, pending: bytes, payload: bytes):
    """Sends one wire message and answers (kind, payload, pending)."""
    ws_send(connection, payload)
    frames, pending = ws_read_frames(connection, pending, 1)
    data = frames[0][1]
    return struct.unpack_from("<I", data, 0)[0], data, pending


def pg_startup(port: int):
    sock = socket.create_connection(("127.0.0.1", port), timeout=10)
    startup = b"user\x00root\x00database\x00x\x00\x00"
    sock.sendall(struct.pack("!ii", 4 + len(startup), 196608) + startup)
    return sock


def pg_until_ready(sock) -> list[bytes]:
    messages = []
    while True:
        message = read_pg_message(sock)
        messages.append(message)
        if message[0:1] in (b"Z",):
            return messages
        if message[0:1] == b"E" and not messages[:-1]:
            return messages


def pg_query(sock, sql: str) -> tuple[list[str], str]:
    """Runs one simple query: the first column of each row, and the error text."""
    send_pg_message(sock, b"Q", sql.encode() + b"\x00")
    rows: list[str] = []
    error = ""
    while True:
        message = read_pg_message(sock)
        kind = message[0:1]
        if kind == b"D":
            length = struct.unpack_from("!i", message, 7)[0]
            rows.append("" if length < 0 else message[11 : 11 + length].decode())
        elif kind == b"E":
            error = message[5:].decode(errors="replace")
        elif kind == b"Z":
            return rows, error


def start(work_db: str, port: int, *extra: str) -> subprocess.Popen:
    return subprocess.Popen(
        [SERVER, work_db, f"--port={port}", *extra],
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def stop(server: subprocess.Popen) -> tuple[str, str]:
    if server.poll() is None:
        server.terminate()
    try:
        return server.communicate(timeout=10)
    except subprocess.TimeoutExpired:
        server.kill()
        return server.communicate()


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
        print(f"missing server binary: {SERVER}; run scripts/build.py first")
        return 2
    work = os.path.join(ROOT, "_auth_tmp")
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work, exist_ok=True)
    database = "_auth_tmp/db"

    # --- Open: no password, no token. ---------------------------------------
    port = free_port()
    server = start(database, port)
    try:
        check("the open server starts", wait_healthy(port, server))
        status, result = http_query(port, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
        check("an open server answers an anonymous statement", status == 200 and isinstance(result, dict), result)
        status, result = http_query(port, "SELECT value FROM _meta")
        check("HTTP: the token key is not a client's to read",
              status == 200 and isinstance(result, str) and "credentials" in result, result)
        status, result = http_query(port, "CREATE TABLE _role (role TEXT, identity TEXT)")
        check("HTTP: a client does not write itself a role",
              isinstance(result, str) and "host's" in result, result)
        status, result = http_query(port, f"SET identity = '{ANA}'")
        check("HTTP: a client does not name its identity", isinstance(result, str) and "host's" in result, result)
        sock = pg_startup(port)
        pg_until_ready(sock)
        rows, error = pg_query(sock, "SELECT value FROM _meta")
        check("PostgreSQL: the token key is not a client's to read", not rows and "credentials" in error, (rows, error))
        rows, error = pg_query(sock, "GRANT admin TO '*'")
        check("PostgreSQL: a client does not GRANT", "host's" in error, error)
        sock.close()
    finally:
        out, err = stop(server)
    check("an open server warns when it starts", "warning: no password and no tokens" in err, err)
    check("an open server says it is open", "open)" in out, out)

    # --- A token closes it. -------------------------------------------------
    issued = subprocess.run(
        [SERVER, database, f"--issue-token={ANA}"], cwd=ROOT, capture_output=True, text=True, timeout=30
    )
    token = issued.stdout.strip()
    check("--issue-token prints a token", issued.returncode == 0 and token.startswith("mt_"), (issued.returncode, issued.stderr))
    refused = subprocess.run(
        [SERVER, database, "--issue-token=nothex"], cwd=ROOT, capture_output=True, text=True, timeout=30
    )
    check("--issue-token refuses an identity that is not hex", refused.returncode == 2, refused.stderr)

    port = free_port()
    server = start(database, port)
    try:
        check("the closed server starts", wait_healthy(port, server))
        status, _ = http_query(port, "SELECT 1")
        check("HTTP: no token is 401", status == 401, status)
        status, _ = http_query(port, "SELECT 1", "mt_" + "0" * 64)
        check("HTTP: a wrong token is 401", status == 401, status)
        status, result = http_query(port, "SELECT CAST(current_identity() AS TEXT) AS who", token)
        check("HTTP: a request runs as its token's identity",
              status == 200 and isinstance(result, dict) and result["rows"] == [[ANA]], result)
        status, _ = http_query(port, "SELECT 1")
        check("HTTP: the next anonymous request is still 401", status == 401, status)
        # The engine's `_` catalogs and the pragmas that are the whole
        # database's are the host's: a client wrote `_triggers` to run its SQL
        # as another identity and turned off every commit's sync (AUDIT-16
        # NET-2, NET-6).
        status, result = http_query(port, "CREATE VIEW mine AS SELECT 1 AS one", token)
        check("HTTP: a client creates a view, which the engine records in _view", status == 200 and "is the host's" not in str(result), (status, result))
        for statement in ("CREATE TABLE _policy (v TEXT)", "UPDATE _view SET sql = 'SELECT 2' WHERE name = 'mine'",
                          "PRAGMA synchronous = OFF", "PRAGMA history_retention = 'commits=1'"):
            status, result = http_query(port, statement, token)
            check(f"HTTP: a client may not run {statement}", "is the host's" in str(result), (status, result))
        # A name with a leading `_` that is none of the engine's is the
        # client's own table (DE-115).
        status, result = http_query(port, "CREATE TABLE __EFMigrationsHistory (id TEXT PRIMARY KEY)", token)
        check("HTTP: a client creates its own table named with a leading _", status == 200 and "is the host's" not in str(result), (status, result))

        connection, status_line, pending = ws_connect(port)
        check("WebSocket: the upgrade completes", b"101" in status_line, status_line)
        kind, _, pending = ws_ask(connection, pending, query_message("SELECT 1"))
        check("WebSocket: a query before AUTH is refused", kind == WIRE_ERROR, kind)
        kind, _, pending = ws_ask(connection, pending, auth_message("mt_" + "0" * 64))
        check("WebSocket: a wrong token is refused", kind == WIRE_ERROR, kind)
        kind, _, pending = ws_ask(connection, pending, auth_message(token))
        check("WebSocket: AUTH with the token is accepted", kind == WIRE_RESULT, kind)
        kind, data, pending = ws_ask(connection, pending, query_message("SELECT CAST(current_identity() AS TEXT)"))
        check("WebSocket: after AUTH it runs as the token's identity",
              kind == WIRE_RESULT and decode(data)["rows"] == [[ANA]], kind)
        connection.close()
        connection, status_line, pending = ws_connect(port, token)
        kind, _, pending = ws_ask(connection, pending, query_message("SELECT 1"))
        check("WebSocket: a token on the upgrade proves it", b"101" in status_line and kind == WIRE_RESULT, (status_line, kind))
        connection.close()
        _, status_line, _ = ws_connect(port, "mt_" + "0" * 64)
        check("WebSocket: a wrong token on the upgrade is 401", b"401" in status_line, status_line)

        sock = pg_startup(port)
        greeting = read_pg_message(sock)
        sock.close()
        check("PostgreSQL: a closed server with no password refuses the startup",
              greeting[0:1] == b"E" and b"28000" in greeting, greeting[:60])
    finally:
        out, err = stop(server)
    check("a closed server does not warn", "warning" not in err, err)
    check("a closed server says it is closed", "closed)" in out, out)

    # --- A password: PostgreSQL proves it, and runs as nobody. ---------------
    port = free_port()
    server = start(database, port, "--password=s3cret")
    try:
        check("the password server starts", wait_healthy(port, server))
        status, _ = http_query(port, "SELECT CAST(current_identity() AS TEXT)", token)
        check("HTTP: the token still works beside the password", status == 200, status)
        final, sock = scram_login(port, "s3cret", keep=True)
        pg_until_ready(sock)
        rows, error = pg_query(sock, "SELECT CAST(current_identity() AS TEXT)")
        check("PostgreSQL: the session runs as nobody, not as the last HTTP identity",
              not error and len(rows) == 1 and ANA not in rows[0], (rows, error))
        rows, error = pg_query(sock, f"SET identity = '{ANA}'")
        check("PostgreSQL: SET identity is refused", "host's" in error, error)
        sock.close()
    finally:
        stop(server)

    # --- --closed with no credentials at all. --------------------------------
    shutil.rmtree(os.path.join(work, "empty"), ignore_errors=True)
    port = free_port()
    server = start("_auth_tmp/empty", port, "--closed")
    try:
        check("the --closed server starts", wait_healthy(port, server))
        status, _ = http_query(port, "SELECT 1")
        check("HTTP: --closed refuses an anonymous client", status == 401, status)
    finally:
        out, err = stop(server)
    check("--closed does not warn", "warning" not in err, err)

    # --- A client idle in a transaction (AUDIT-14 C-4). --------------------
    # Its BEGIN holds the store's writer, not the server: /health, an HTTP read
    # and another PostgreSQL read answer at once, another writer fails with
    # "database is locked" after its wait, and the COMMIT lands afterwards.
    # The idle client used to keep the statement lock until its COMMIT, and
    # every other request waited for it.
    shutil.rmtree(os.path.join(work, "idle"), ignore_errors=True)
    port = free_port()
    server = start("_auth_tmp/idle", port)
    try:
        check("the idle-transaction server starts", wait_healthy(port, server))
        status, _ = http_query(port, "CREATE TABLE t (id INTEGER PRIMARY KEY)")
        status, _ = http_query(port, "INSERT INTO t VALUES (1)")
        idle = pg_startup(port)
        pg_until_ready(idle)
        _, error = pg_query(idle, "BEGIN")
        _, error2 = pg_query(idle, "INSERT INTO t VALUES (2)")
        check("PG: a transaction opens and writes", not error and not error2, error + error2)
        started = time.time()
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
        connection.request("GET", "/health")
        healthy = connection.getresponse().status == 200
        connection.close()
        check("/health answers beside an idle transaction", healthy and time.time() - started < 2)
        status, result = http_query(port, "SELECT count(*) FROM t")
        check("HTTP reads the committed rows beside it", status == 200 and "1" in str(result), result)
        other = pg_startup(port)
        pg_until_ready(other)
        rows, error = pg_query(other, "SELECT count(*) FROM t")
        check("PG: another connection reads beside it", rows == ["1"] and not error, (rows, error))
        started = time.time()
        _, error = pg_query(other, "INSERT INTO t VALUES (3)")
        waited = time.time() - started
        check("PG: another writer gives up with database is locked", "database is locked" in error and waited < 10, (error, waited))
        # An HTTP write waits as the PostgreSQL one does. Its session had no
        # wait: it held the statement lock while it waited for the writer
        # forever, and the COMMIT below never got in.
        started = time.time()
        status, result = http_query(port, "INSERT INTO t VALUES (4)")
        waited = time.time() - started
        check("HTTP: a writer gives up with database is locked", "database is locked" in str(result) and waited < 10, (status, result, waited))
        # So do the pragmas that write the header and VACUUM: they waited for
        # the writer without a limit, holding the statement lock, and the whole
        # server hung (AUDIT-16 CON-1).
        for statement in ("PRAGMA user_version = 7", "PRAGMA application_id = 3", "VACUUM"):
            started = time.time()
            _, error = pg_query(other, statement)
            waited = time.time() - started
            check(f"PG: {statement} gives up with database is locked", "database is locked" in error and waited < 10, (error, waited))
        _, error = pg_query(idle, "COMMIT")
        check("PG: the idle transaction commits", not error, error)
        rows, error = pg_query(other, "SELECT count(*) FROM t")
        check("PG: the commit is there", rows == ["2"], (rows, error))
        idle.close()
        other.close()
    finally:
        stop(server)

    # --- Limits (AUDIT-14 Z-7). ----------------------------------------------
    # A client that connects and says nothing gives its place back when the
    # authentication timeout ends: 64 silent sockets used to keep every other
    # client out for as long as they stayed open. A PostgreSQL message is
    # bounded at 16 MiB: a length past it closes the connection.
    shutil.rmtree(os.path.join(work, "limits"), ignore_errors=True)
    port = free_port()
    server = start("_auth_tmp/limits", port, "--auth-timeout-ms=500")
    silent = []
    try:
        check("the limits server starts", wait_healthy(port, server))
        for _ in range(70):
            try:
                silent.append(socket.create_connection(("127.0.0.1", port), timeout=5))
            except OSError:
                break
        time.sleep(0.2)
        answered = False
        deadline = time.time() + 5
        while time.time() < deadline and not answered:
            try:
                connection = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
                connection.request("GET", "/health")
                answered = connection.getresponse().status == 200
                connection.close()
            except OSError:
                pass
            if not answered:
                time.sleep(0.1)
        check("silent sockets give their place back", answered)
        big = socket.create_connection(("127.0.0.1", port), timeout=5)
        startup = struct.pack("!i", 196608) + b"user\0u\0database\0d\0\0"
        big.sendall(struct.pack("!i", len(startup) + 4) + startup)
        read_pg_message(big)  # the authentication answer
        big.sendall(b"Q" + struct.pack("!i", 20 * 1024 * 1024))
        big.settimeout(5)
        closed = False
        while True:
            try:
                data = big.recv(1024)
            except socket.timeout:
                break  # still open: the message was waited for
            except OSError:
                closed = True  # reset
                break
            if data == b"":
                closed = True
                break
        big.close()
        check("a 20 MiB PostgreSQL message closes the connection", closed)
    finally:
        for sock in silent:
            sock.close()
        stop(server)

    # --- The authentication deadline (AUDIT-16 NET-3). -------------------------
    # The timeout used to apply to each read, and a WebSocket dropped it at the
    # upgrade: a client that upgraded without a token and said nothing, or one
    # that sent a byte now and then, held its place on a closed server for good.
    # Every read before the client proves who it is now shares one deadline.
    shutil.rmtree(os.path.join(work, "deadline"), ignore_errors=True)
    port = free_port()
    server = start("_auth_tmp/deadline", port, "--closed", "--auth-timeout-ms=500")
    try:
        check("the deadline server starts", wait_healthy(port, server))
        connection, status_line, _ = ws_connect(port)
        check("WebSocket: an upgrade without a token completes", b"101" in status_line, status_line)
        check("WebSocket: a silent client without a token is cut off at the deadline", closed_within(connection, 3.0))
        drip = socket.create_connection(("127.0.0.1", port), timeout=5)
        cut_after = None
        started = time.time()
        for byte in b"POST /query HTTP/1.1\r\nHost: x\r\nContent-Length: 100000\r\n\r\n" + b"x" * 64:
            if time.time() - started > 4:
                break
            try:
                drip.sendall(bytes([byte]))
                time.sleep(0.2)
                drip.settimeout(0.01)
                if drip.recv(100) == b"":
                    cut_after = time.time() - started
                    break
            except socket.timeout:
                continue
            except OSError:
                cut_after = time.time() - started
                break
        drip.close()
        check("HTTP: a client that drips its request is cut off at the deadline", cut_after is not None and cut_after < 2.0, cut_after)
    finally:
        stop(server)

    # --- A revoked grant closes an open subscription (AUDIT-16 DE-54). ------
    # It kept receiving the rows its grant no longer allowed. The server ends
    # that subscription with SUBSCRIPTION_CLOSED; the connection and its other
    # subscription stay. --allow-host lets a connection REVOKE, as the host.
    database = "_auth_tmp/revoke"
    shutil.rmtree(os.path.join(work, "revoke"), ignore_errors=True)
    port = free_port()
    server = start(database, port, "--allow-host")
    try:
        check("the revoke server starts", wait_healthy(port, server))
        for statement in ("CREATE TABLE board (v TEXT)", "CREATE TABLE open_board (v TEXT)",
                          "GRANT member TO '*'", "GRANT all ON board TO member", "GRANT all ON open_board TO member"):
            status, result = http_query(port, statement)
            check(f"revoke setup: {statement}", status == 200 and isinstance(result, dict), result)
        connection, status_line, pending = ws_connect(port)
        check("revoke: the subscriber's WebSocket opens", b"101" in status_line, status_line)
        kind, data, pending = ws_ask(connection, pending, subscribe_message("SELECT v FROM board"))
        board_id = struct.unpack_from("<Q", data, 4)[0] if kind == WIRE_SNAPSHOT else None
        kind, data, pending = ws_ask(connection, pending, subscribe_message("SELECT v FROM open_board"))
        open_id = struct.unpack_from("<Q", data, 4)[0] if kind == WIRE_SNAPSHOT else None
        check("revoke: both subscriptions open", board_id is not None and open_id is not None, kind)
        status, result = http_query(port, "REVOKE all ON board FROM member")
        check("revoke: the grant is revoked", status == 200 and isinstance(result, dict), result)
        frames, pending = ws_read_frames(connection, pending, 1)
        data = frames[0][1]
        kind = struct.unpack_from("<I", data, 0)[0]
        closed_id = struct.unpack_from("<Q", data, 4)[0] if kind == WIRE_SUBSCRIPTION_CLOSED else None
        check("revoke: the subscription over the revoked table is closed",
              kind == WIRE_SUBSCRIPTION_CLOSED and closed_id == board_id and b"board" in data, (kind, closed_id, board_id))
        status, result = http_query(port, "INSERT INTO open_board VALUES ('still served')")
        frames, pending = ws_read_frames(connection, pending, 1)
        data = frames[0][1]
        kind = struct.unpack_from("<I", data, 0)[0]
        check("revoke: the other subscription still receives its delta",
              kind == WIRE_DELTA and struct.unpack_from("<Q", data, 4)[0] == open_id, kind)
        connection.close()
    finally:
        stop(server)

    shutil.rmtree(work, ignore_errors=True)
    print(f"{'FAIL' if failures else 'ok'}: {failures} failure(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
