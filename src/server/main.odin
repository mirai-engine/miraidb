// miraidb-server: the HTTP front end. It owns the socket loop; all protocol
// logic lives in the engine (http.odin, wire.odin).
package main

import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import db "../engine"

USAGE :: `miraidb-server - HTTP front end for a miraidb database

Usage:
  miraidb-server <database> [--port=8080] [--any] [--allow-host] [--closed]
                            [--password=PASS] [--statement-timeout-ms=N] [--budget=N]
                            [--jwt-audience=AUD] [--jwt-issuer=ISS] [--auth-timeout-ms=N]
  miraidb-server <database> --issue-token=IDENTITY [--token-ttl-seconds=N]

A server with credentials is closed: when it has a PostgreSQL password, when its
database has issued a token or signed a JWT (it has a token key), or with
--closed, a client that does not prove who
it is gets nothing but GET /health. An HTTP request carries a bearer token
("Authorization: Bearer mt_..."), a WebSocket sends it on the upgrade or in an
AUTH message before anything else, and a PostgreSQL client answers SCRAM. A
server without credentials accepts every client and says so when it starts.

A client has --auth-timeout-ms (60000 by default, as PostgreSQL's
authentication_timeout) to send its request, its WebSocket upgrade or its
PostgreSQL startup and password; one that stays silent gives its place back.
At most 64 clients are served at once; one more is answered 503.

A JWT (HS256, with the database's key) must carry an exp and is refused before
its nbf; with --jwt-audience or --jwt-issuer its aud or iss must name them too.

--issue-token prints a token for IDENTITY (64 hex digits) and exits; the server
must not be running, since it holds the database.

The PostgreSQL front end authenticates with SCRAM-SHA-256 when --password is
given (or MIRAIDB_PG_PASSWORD is in the environment): the password never crosses
the socket, only proofs over a transcript the server salts. A closed server with
no password refuses PostgreSQL clients, which have no other way to prove who they
are. A password on the command line is visible to whoever lists the processes:
prefer the environment variable.

The three statements that reach outside the database are refused to clients
unless --allow-host is given: ATTACH reads a file path, LOAD EXTENSION runs host
code, and VACUUM INTO writes a file. A client can name any path or module, so the
default is to believe none of them.

A statement that runs longer than --statement-timeout-ms is cancelled and the
client gets "cancelled"; --budget caps the work one statement may spend (a
statement that overspends is refused instead of answered). Both are off by
default.

Each connection is served on its own thread, so a subscription that stays open
does not stop another client from connecting. Statements are still run one at a
time (the store carries the caller's identity as it executes), and a statement's
result is written back to the socket it belongs to under that socket's lock.

Endpoints:
  POST /call         wire message: reducer call with a request id
  POST /query        wire message: one-off query
  POST /subscribe    wire message: subscription set
  POST /unsubscribe  wire message: drop a subscription
  POST /wire         any of the above, dispatched by the message kind
  GET  /health       liveness probe
  GET  /metrics      counters in the Prometheus text format
  GET  /schema       the user tables with their columns and indexes

Bodies are the binary messages described in src/engine/wire.odin.
`

main :: proc() {
	// A refused allocation fails its statement, not the process (D23).
	context.allocator = db.oom_heap_allocator()
	path := ""
	port := 8080
	any_interface := false
	allow_host := false
	statement_timeout_ms := i64(0)
	budget := u64(0)
	password := ""
	jwt_audience, jwt_issuer := "", ""
	auth_timeout_ms := i64(60_000)
	closed := false
	issue_for := ""
	token_ttl_seconds := i64(0)
	for arg in os.args[1:] {
		switch {
		case strings.has_prefix(arg, "--port="):
			parsed, ok := strconv.parse_int(arg[len("--port="):])
			if !ok {
				fmt.eprintln("miraidb-server: --port needs a number")
				os.exit(2)
			}
			port = int(parsed)
		case arg == "--any":
			any_interface = true
		case arg == "--allow-host":
			allow_host = true
		case arg == "--closed":
			closed = true
		case strings.has_prefix(arg, "--issue-token="):
			issue_for = arg[len("--issue-token="):]
		case strings.has_prefix(arg, "--token-ttl-seconds="):
			parsed, ok := strconv.parse_int(arg[len("--token-ttl-seconds="):])
			if !ok || parsed < 0 {
				fmt.eprintln("miraidb-server: --token-ttl-seconds needs a number of seconds")
				os.exit(2)
			}
			token_ttl_seconds = i64(parsed)
		case strings.has_prefix(arg, "--password="):
			password = arg[len("--password="):]
		case strings.has_prefix(arg, "--auth-timeout-ms="):
			parsed, ok := strconv.parse_int(arg[len("--auth-timeout-ms="):])
			if !ok || parsed < 0 {
				fmt.eprintln("miraidb-server: --auth-timeout-ms needs a number of milliseconds")
				os.exit(2)
			}
			auth_timeout_ms = i64(parsed)
		case strings.has_prefix(arg, "--jwt-audience="):
			jwt_audience = arg[len("--jwt-audience="):]
		case strings.has_prefix(arg, "--jwt-issuer="):
			jwt_issuer = arg[len("--jwt-issuer="):]
		case strings.has_prefix(arg, "--statement-timeout-ms="):
			parsed, ok := strconv.parse_int(arg[len("--statement-timeout-ms="):])
			if !ok || parsed < 0 {
				fmt.eprintln("miraidb-server: --statement-timeout-ms needs a number of milliseconds")
				os.exit(2)
			}
			statement_timeout_ms = i64(parsed)
		case strings.has_prefix(arg, "--budget="):
			parsed, ok := strconv.parse_int(arg[len("--budget="):])
			if !ok || parsed < 0 {
				fmt.eprintln("miraidb-server: --budget needs a number of work units")
				os.exit(2)
			}
			budget = u64(parsed)
		case strings.has_prefix(arg, "-"):
			fmt.eprintfln("miraidb-server: unknown option %s", arg)
			os.exit(2)
		case:
			path = arg
		}
	}
	if len(path) == 0 {
		fmt.eprintln(USAGE)
		os.exit(2)
	}
	store, err := db.store_open(path, {persistent = true, create = true, durable = true})
	if store != nil {
		store.jwt_audience = strings.clone(jwt_audience)
		store.jwt_issuer = strings.clone(jwt_issuer)
	}
	if !db.error_ok(err) {
		fmt.eprintfln("miraidb-server: %s: %s", db.error_kind_name(err.kind), err.message)
		os.exit(1)
	}
	defer db.store_close(store)
	if len(issue_for) > 0 {
		os.exit(issue_token(store, issue_for, token_ttl_seconds))
	}
	// The default refuses the statements that reach outside the database; a
	// deployment that trusts every client it serves says so on the command line.
	db.store_set_host_access(store, allow_host)
	if budget > 0 do db.store_set_work_budget(store, budget)
	host := db.host_init(store)
	defer db.host_destroy(host)
	server := Server{host = host}
	server.pg_password = password
	if len(server.pg_password) == 0 {
		server.pg_password = os.get_env("MIRAIDB_PG_PASSWORD", context.allocator)
	}
	server.timeout_us = statement_timeout_ms * 1000
	server.auth_timeout = time.Duration(auth_timeout_ms) * time.Millisecond
	host.writer_wait = server_writer_wait
	// Credentials close the server: a client that does not prove who it is gets
	// refused. Without them every client may do everything, which is worth
	// saying where the operator reads.
	// Any credential closes it, a JWT key too: a database that only signs JWTs
	// has no _token rows and started open (AUDIT-16 NET-15).
	server.closed = closed || len(server.pg_password) > 0 || db.store_has_tokens(store, time.now()._nsec / 1000) || db.store_has_token_key(store)
	if !server.closed {
		reach := any_interface ? "every network this machine is on" : "this machine"
		fmt.eprintfln(
			"miraidb-server: warning: no password and no tokens: every client on %s may read and write everything (give --password, issue a token with --issue-token, or pass --closed)",
			reach,
		)
	}
	// NOTIFY reaches a listener through the connection the server registered under
	// the owner the statement carried.
	host.store.on_notify = server_deliver_notification
	host.store.on_notify_ctx = &server
	server.connections = make(map[u64]^Connection)
	defer delete(server.connections)
	host.on_update = server_on_update
	host.on_update_ctx = &server
	// One watchdog for the whole server: it watches the statement in flight and
	// cancels it when it has spent its time, which no other thread can do because
	// the thread running the statement is inside it.
	if server.timeout_us > 0 do _ = thread.create_and_start_with_data(&server, statement_watchdog, {})

	address := any_interface ? net.IP4_Any : net.IP4_Loopback
	endpoint := net.Endpoint{address = address, port = port}
	listener, listen_err := net.listen_tcp(endpoint)
	if listen_err != nil {
		fmt.eprintfln("miraidb-server: cannot listen on port %d: %v", port, listen_err)
		os.exit(1)
	}
	defer net.close(listener)
	fmt.printfln("miraidb-server listening on port %d (database %s, %s)", port, path, server.closed ? "closed" : "open")
	client_counter := u64(0)
	for {
		client, _, accept_err := net.accept_tcp(listener)
		if accept_err != nil do continue
		// The cap is checked before a thread exists: every client got a thread
		// first and was counted inside it, so a flood of sockets was a flood of
		// threads (AUDIT-14 Z-7).
		if sync.atomic_load(&server.threads) >= db.HOST_MAX_CLIENTS {
			reject := transmute([]u8)string("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
			net.set_option(client, .Send_Timeout, time.Second)
			_, _ = net.send(client, reject)
			net.close(client)
			continue
		}
		sync.atomic_add(&server.threads, 1)
		client_counter += 1
		connection := new(Connection)
		connection^ = Connection{port = &server, socket = client, owner = client_counter}
		// The thread owns the connection record once it starts: it registers the
		// socket, serves it until the peer leaves, and frees the record.
		_ = thread.create_and_start_with_data(connection, serve_connection, {})
	}
}

// Server is what every connection thread shares: the host, the one statement
// lock (the store carries one identity while a statement runs) and the registry
// that routes a delta to the socket the subscriber is reading.
Server :: struct {
	host:        ^db.Host,
	statements:  sync.Mutex,
	// watch guards statement_running and statement_started_ns between the
	// statements and the watchdog.
	watch:       sync.Mutex,
	// threads counts the connection threads alive; auth_timeout is how long a
	// client may take to say who it is before its socket is closed.
	threads:      int,
	auth_timeout: time.Duration,
	// registry guards `connections`. It is not the statement lock: a connection
	// has to be able to register, and to finish its startup, while another
	// connection runs a statement or waits inside a transaction. Sharing one
	// mutex made a new client block on a transaction it has nothing to do with.
	registry:    sync.Mutex,
	connections: map[u64]^Connection,
	// pg_password is what the PostgreSQL front end verifies with SCRAM; empty
	// means it asks for nothing.
	pg_password: string,
	// closed refuses a client that has not proved who it is (a token or the
	// password): set when the server has credentials, or by --closed.
	closed:      bool,
	// timeout_us is how long one statement may run before the watchdog cancels
	// it; zero leaves it unbounded. The three fields below are the watchdog's
	// view of the statement in flight.
	timeout_us:            i64,
	statement_running:     bool,
	// statement_started_ns is a monotonic tick in nanoseconds, not a wall clock:
	// a clock jump must not look like a statement running for an hour.
	statement_started_ns:  i64,
}

// statement_begin takes the statement lock and tells the watchdog a statement
// started. Every path that runs one goes through here and through
// statement_end, so the watchdog can never see a stale "running".
@(private)
statement_begin :: proc(server: ^Server) {
	sync.mutex_lock(&server.statements)
	// A cancellation belongs to the statement that was running when it was asked
	// for; the next one starts clean. The watchdog decides under the same small
	// lock, so it never cancels a statement that began after it looked.
	sync.mutex_lock(&server.watch)
	db.store_clear_cancel(server.host.store)
	server.statement_started_ns = time.tick_now()._nsec
	server.statement_running = true
	sync.mutex_unlock(&server.watch)
}

@(private)
statement_end :: proc(server: ^Server) {
	sync.mutex_lock(&server.watch)
	server.statement_running = false
	sync.mutex_unlock(&server.watch)
	sync.mutex_unlock(&server.statements)
}

// statement_watchdog cancels a statement that has spent its time. Cancellation
// is cooperative: the executor checks the flag between rows and answers
// `cancelled`, so the client gets an error instead of a dead server.
@(private)
statement_watchdog :: proc(data: rawptr) {
	// Every thread of the server allocates on the counted heap (A6), as the
	// main thread does: a thread on the default context allocated on the plain
	// heap, and a block one heap made and the other freed crashed the server.
	context = db.oom_context()
	server := (^Server)(data)
	for {
		time.sleep(2 * time.Millisecond)
		// What it reads and what it cancels are one statement's: it read the
		// start of one and the flag of the next, and cancelled the next one,
		// a statement that had just begun (AUDIT-14 C-7).
		sync.mutex_lock(&server.watch)
		if server.statement_running {
			elapsed_us := (time.tick_now()._nsec - server.statement_started_ns) / 1000
			if elapsed_us >= server.timeout_us do db.store_cancel(server.host.store)
		}
		sync.mutex_unlock(&server.watch)
	}
}

// Connection is one accepted socket. send_mutex serialises writes: the thread
// that serves the requests and the thread that commits a change another
// subscription is watching both write to it.
Connection :: struct {
	port:       ^Server,
	socket:     net.TCP_Socket,
	owner:      u64,
	send_mutex: sync.Mutex,
	// deadline is when a client that has not proved who it is gets cut off,
	// while has_deadline holds (until it proves itself, or has nothing to prove).
	deadline:     time.Tick,
	has_deadline: bool,
	// dead is set once a write to the socket failed: a client that stopped
	// reading, or left. Its socket is shut, so its own thread ends and drops
	// its subscriptions, and no commit waits on it again. A subscriber that did
	// not read held every commit for the send timeout, for good (AUDIT-16 NET-5).
	dead:         bool,
	// postgres marks a connection that speaks the PostgreSQL protocol: the only
	// one a NOTIFY can be written to.
	postgres:     bool,
	// credential is what a WebSocket proved itself with, and expires_us when it
	// stops being valid (zero: never). A live connection kept its identity after
	// its token expired or was revoked (AUDIT-16 NET-17): it is checked again,
	// at most once a second, before a message is served, and a delta is not sent
	// past the expiry.
	credential:   string,
	expires_us:   i64,
	checked:      time.Tick,
}

// recv_bounded reads as net.recv does, except that before the client has proved
// who it is, a read waits only for what is left of the authentication deadline.
// The timeout used to apply to each read, so a client that sent a byte now and
// then held its place for good, and a WebSocket dropped it at the upgrade, before
// AUTH (AUDIT-16 NET-3). Past the deadline it answers no bytes, which every
// caller takes as the end of the connection.
@(private)
recv_bounded :: proc(connection: ^Connection, buffer: []u8) -> (int, net.Network_Error) {
	if connection.has_deadline {
		left := time.tick_diff(time.tick_now(), connection.deadline)
		if left <= 0 do return 0, nil
		net.set_option(connection.socket, .Receive_Timeout, left)
	}
	return net.recv(connection.socket, buffer)
}

// connection_proved ends the authentication deadline: the client proved who it
// is, or had nothing to prove, and may now wait in silence for as long as it
// likes.
@(private)
connection_proved :: proc(connection: ^Connection) {
	if !connection.has_deadline do return
	connection.has_deadline = false
	net.set_option(connection.socket, .Receive_Timeout, time.Duration(0))
}

@(private)
serve_connection :: proc(data: rawptr) {
	// Every thread of the server allocates on the counted heap (A6), as the
	// main thread does: a thread on the default context allocated on the plain
	// heap, and a block one heap made and the other freed crashed the server.
	context = db.oom_context()
	connection := (^Connection)(data)
	server := connection.port
	defer sync.atomic_sub(&server.threads, 1)
	defer free(connection)
	defer delete(connection.credential)
	serve(connection)
}

// server_register records a connection so a delta can find its socket. The map
// is guarded by the statement lock: registrations are few and the same lock
// already serialises the registry walk in a commit.
@(private)
server_register :: proc(server: ^Server, connection: ^Connection) {
	sync.mutex_lock(&server.registry)
	server.connections[connection.owner] = connection
	sync.mutex_unlock(&server.registry)
}

@(private)
server_forget :: proc(server: ^Server, connection: ^Connection) {
	sync.mutex_lock(&server.registry)
	delete_key(&server.connections, connection.owner)
	sync.mutex_unlock(&server.registry)
}

// server_on_update is called from the thread that ran the commit. It finds the
// connection that owns the subscription and writes one delta frame into it.
@(private)
server_on_update :: proc(ctx: rawptr, update: ^db.Subscription_Update) {
	server := (^Server)(ctx)
	if server == nil do return
	owner := db.host_subscription_owner(server.host, update.subscription_id)
	if owner == 0 do return
	sync.mutex_lock(&server.registry)
	connection, exists := server.connections[owner]
	sync.mutex_unlock(&server.registry)
	if !exists || sync.atomic_load(&connection.dead) do return
	if expires := sync.atomic_load(&connection.expires_us); expires != 0 && db.host_now(server.host) > expires {
		sync.atomic_store(&connection.dead, true)
		_ = net.shutdown(connection.socket, .Both)
		return
	}
	message := update.closed ? db.wire_encode_subscription_closed(update) : db.wire_encode_delta(update)
	defer delete(message)
	framed := db.ws_frame(message)
	defer delete(framed)
	_ = policy_send(connection, framed)
}

// send writes one message to the socket under the connection's lock.
@(private)
send :: proc(connection: ^Connection, bytes: []u8) -> bool {
	sync.mutex_lock(&connection.send_mutex)
	defer sync.mutex_unlock(&connection.send_mutex)
	if sync.atomic_load(&connection.dead) do return false
	_, err := net.send(connection.socket, bytes)
	if err != nil {
		// Part of a frame may have gone: nothing after it could be read right,
		// so the connection ends here.
		sync.atomic_store(&connection.dead, true)
		_ = net.shutdown(connection.socket, .Both)
		return false
	}
	return true
}

@(private)
serve :: proc(connection: ^Connection) {
	host := connection.port.host
	client := connection.socket
	owner := connection.owner
	defer net.close(client)
	// Until the client has said who it is, its reads share one deadline: a
	// silent socket used to hold its place forever.
	if connection.port.auth_timeout > 0 {
		connection.deadline = time.tick_add(time.tick_now(), connection.port.auth_timeout)
		connection.has_deadline = true
	}
	// A delta or a response is sent from inside a statement: a client that
	// stops reading makes the send fail after a while instead of holding the
	// statement lock forever (AUDIT-14 C-4), and the outbox drops it.
	net.set_option(client, .Send_Timeout, 5 * time.Second)
	if !db.host_client_connect(host, owner) {
		reject := transmute([]u8)string("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
		_ = send(connection, reject)
		return
	}
	server_register(connection.port, connection)
	defer server_forget(connection.port, connection)
	// Dropping the subscriptions touches the list a commit walks, so it waits for
	// the statement in flight, exactly like a request does.
	defer {
		statement_begin(connection.port)
		db.host_client_disconnect(host, owner)
		statement_end(connection.port)
	}
	// What has arrived grows by reads up to the caps the parser checks: a fixed
	// 64 KiB buffer cut off a request the limits allowed (AUDIT-16 NET-13).
	data := make([dynamic]u8, 0, 64 * 1024)
	defer delete(data)
	chunk: [64 * 1024]u8
	n, recv_err := recv_bounded(connection, chunk[:])
	if recv_err != nil || n <= 0 do return
	append(&data, ..chunk[:n])
	if db.pg_is_startup(data[:]) {
		// A startup that begins with an SSLRequest is a question, not a session:
		// the answer is one byte, 'S' to continue with TLS or 'N' to continue in
		// the clear. Answering the authentication request instead desynchronises
		// libpq, whose default sslmode is `prefer`, so psql and psycopg could not
		// connect at all without sslmode=disable. This server has no TLS, so the
		// answer is N and the loop waits for the real startup that follows.
		for {
			probe, probe_ok := db.pg_parse_startup(data[:])
			if !probe_ok || !probe.ssl_request do break
			refusal := []u8{'N'}
			_ = send(connection, refusal[:])
			n, recv_err = recv_bounded(connection, chunk[:])
			if recv_err != nil || n <= 0 do return
			clear(&data)
			append(&data, ..chunk[:n])
		}
		if db.pg_is_startup(data[:]) {
			serve_postgres(connection)
			return
		}
		return
	}
	// A bearer token decides the identity the request (or the WebSocket) runs
	// under. A token that does not check out is refused rather than ignored: the
	// client asked to be someone and is not.
	identity: db.Identity
	proved := false
	// An HTTP request with a wrong token is refused once it has been read
	// whole: a socket closed with its body still unread is reset, and the
	// client then read the reset instead of the 401 (the body comes after the
	// headers, often in a segment of its own).
	token_refused := false
	if token, has_token := db.http_bearer_token(data[:]); has_token {
		statement_begin(connection.port)
		identity, proved = db.host_authenticate(host, token)
		statement_end(connection.port)
		if !proved {
			if db.ws_is_upgrade(data[:]) {
				refuse_unauthorized(connection, "invalid or expired token")
				return
			}
			token_refused = true
		}
	}
	if db.ws_is_upgrade(data[:]) {
		if handshake, ok := db.ws_handshake(data[:]); ok {
			defer delete(handshake)
			_ = send(connection, handshake)
			// A connection that proved a token runs as its identity (A5).
			if proved {
				if session := db.host_client_session(host, owner); session != nil do db.session_set_identity(session, identity)
				token, _ := db.http_bearer_token(data[:])
				connection_remember(connection, token)
			}
			// A subscriber may listen in silence for as long as it likes, once it
			// has nothing left to prove: on a closed server, its AUTH ends the
			// deadline (serve_frames).
			if proved || !connection.port.closed do connection_proved(connection)
			// Frames the client sent right behind its upgrade are the first ones:
			// they were dropped with the upgrade's buffer.
			upgrade_end := strings.index(string(data[:]), "\r\n\r\n")
			early := upgrade_end >= 0 ? data[upgrade_end + 4:] : data[len(data):]
			serve_frames(connection, proved, early)
			return
		}
	}
	// A request may arrive in more than one segment. Reading once and parsing
	// would reject a body that has not landed yet, so the loop keeps reading
	// while the parser says the message is incomplete.
	request: db.Http_Request
	parse_err: db.Error
	used := 0
	for {
		request, used, parse_err = db.http_parse_request_within(
			data[:],
			host.max_header_bytes,
			host.max_request_bytes,
		)
		if db.error_ok(parse_err) do break
		// Only the kind is read: every message goes, incomplete or not.
		kind := parse_err.kind
		db.error_free(&parse_err)
		if kind != .Incomplete {
			status := 400
			if kind == .Quota_Exceeded do status = 413
			body := text_bytes("bad request")
			response := db.http_response(status, "text/plain", body)
			delete(body)
			_ = send(connection, response)
			delete(response)
			linger_close(connection)
			return
		}
		// The parser refuses a header or a body past its limit, so what is read
		// here stays within them.
		read, more_err := recv_bounded(connection, chunk[:])
		if more_err != nil || read <= 0 do return
		append(&data, ..chunk[:read])
	}
	_ = used
	if token_refused {
		db.http_request_destroy(&request)
		refuse_unauthorized(connection, "invalid or expired token")
		return
	}
	if connection.port.closed && !proved && !(request.method == "GET" && request.path == "/health") {
		db.http_request_destroy(&request)
		refuse_unauthorized(connection, "this server needs a bearer token")
		return
	}
	statement_begin(connection.port)
	// The request runs in its connection's session, which is new, as its
	// token's identity or as nobody, never as the identity a previous request
	// left (A5). What it subscribes to or listens on is the connection's, and
	// goes with it (AUDIT-16 NET-8).
	if session := db.host_client_session(host, owner); session != nil do db.session_set_identity(session, identity)
	response := db.http_handle_owned(host, request, owner)
	db.http_request_destroy(&request)
	statement_end(connection.port)
	_ = send(connection, response)
	delete(response)
}

// serve_frames runs the WebSocket loop: each binary or text frame carries one
// wire message and the answer goes back in one binary frame.
// Pg_Auth is where a PostgreSQL connection is in its startup.
Pg_Auth :: enum {
	// Password: the SASL initial response is expected.
	Password,
	// Challenge: the client's proof is expected.
	Challenge,
	// Ready: authenticated (or nothing was asked for), queries are handled.
	Ready,
	// Failed: an error was sent and the connection must close.
	Failed,
}

// pg_ready_bytes is AuthenticationOk, the parameters every PostgreSQL server
// reports, and ReadyForQuery, in one buffer.
@(private)
pg_ready_bytes :: proc() -> []u8 {
	out := make([dynamic]u8, 0, 256)
	hello := db.pg_authentication_ok()
	append(&out, ..hello)
	delete(hello)
	// Drivers read these without checking: psycopg's C build crashed on a null
	// `client_encoding` when only `server_version` was sent.
	for parameter in db.PG_STARTUP_PARAMETERS {
		status := db.pg_parameter_status(parameter[0], parameter[1])
		append(&out, ..status)
		delete(status)
	}
	ready := db.pg_ready_for_query('I')
	append(&out, ..ready)
	delete(ready)
	return out[:]
}

// pg_authenticate advances the SCRAM exchange by one message and answers the
// bytes to send. It touches no database state, so it runs without the statement
// lock: a client must be able to authenticate while another one runs a query.
@(private)
pg_authenticate :: proc(
	scram: ^db.Pg_Scram,
	state: Pg_Auth,
	message: []u8,
) -> (
	response: []u8,
	next: Pg_Auth,
) {
	if len(message) == 0 || message[0] != 'p' {
		return db.pg_error_response("expected a SASL message", "08P01"), .Failed
	}
	switch state {
	case .Password:
		mechanism, initial, parsed := db.pg_sasl_initial(message)
		if !parsed || mechanism != db.PG_SCRAM_MECHANISM {
			return db.pg_error_response("only SCRAM-SHA-256 is supported", "28000"), .Failed
		}
		if err := db.pg_scram_client_first(scram, initial); err.kind != .None {
			return db.pg_error_response(err.message, db.pg_sqlstate(err.kind)), .Failed
		}
		challenge := db.pg_scram_server_first(scram)
		defer delete(challenge)
		return db.pg_authentication_sasl_continue(challenge), .Challenge
	case .Challenge:
		text, parsed := db.pg_sasl_response(message)
		if !parsed {
			return db.pg_error_response("malformed SASL response", "08P01"), .Failed
		}
		answer, err := db.pg_scram_finish(scram, text)
		if err.kind != .None {
			// One message for a wrong password and for a malformed proof: a
			// client learns that it failed, not why.
			return db.pg_error_response("invalid username or password", "28P01"), .Failed
		}
		defer delete(answer)
		final := db.pg_authentication_sasl_final(answer)
		defer delete(final)
		ready := pg_ready_bytes()
		defer delete(ready)
		joined := make([dynamic]u8, 0, len(final) + len(ready))
		append(&joined, ..final)
		append(&joined, ..ready)
		return joined[:], .Ready
	case .Ready, .Failed:
		return nil, state
	}
	return nil, state
}

// server_deliver_notification writes one NOTIFY to the connection that listens for
// it, as the asynchronous message the protocol defines.
@(private)
server_deliver_notification :: proc(ctx: rawptr, owner: u64, channel, payload: string) {
	server := (^Server)(ctx)
	sync.mutex_lock(&server.registry)
	connection, found := server.connections[owner]
	sync.mutex_unlock(&server.registry)
	// A notification is a PostgreSQL message: written to a WebSocket it was
	// bytes the client could not read as a frame (AUDIT-16 NET-14).
	if !found || !connection.postgres do return
	message := db.pg_notification_response(channel, payload)
	defer delete(message)
	// A notification is not the answer to a message; it goes out on its own, under
	// the send lock the connection already takes for every write.
	_ = send(connection, message)
}

// serve_postgres answers the startup and then handles simple-query messages.
@(private)
serve_postgres :: proc(connection: ^Connection) {
	host := connection.port.host
	connection.postgres = true
	// A configured password is checked before the session exists: SCRAM proves
	// it without sending it, and the connection is refused until it does.
	auth := Pg_Auth.Ready
	scram: db.Pg_Scram
	defer db.pg_scram_destroy(&scram)
	if connection.port.closed && len(connection.port.pg_password) == 0 {
		refusal := db.pg_error_response("this server needs credentials, and a PostgreSQL client proves itself with the password the server was started with (--password)", "28000")
		_ = send(connection, refusal)
		delete(refusal)
		return
	}
	if len(connection.port.pg_password) > 0 {
		scram = db.pg_scram_start(connection.port.pg_password)
		offer := db.pg_authentication_sasl()
		_ = send(connection, offer)
		delete(offer)
		auth = .Password
	} else {
		ready := pg_ready_bytes()
		_ = send(connection, ready)
		delete(ready)
		// Nothing to prove: a session may now wait for its next query.
		connection_proved(connection)
	}
	session := db.pg_session_init()
	session.owner = connection.owner
	// The statement lock is held for one message at a time, a transaction's
	// too. An open BEGIN holds the store's writer, not its lock: the other
	// connections' reads run, and a write waits for the writer at most
	// SERVER_WRITER_WAIT_MS and fails, so a client idle in a transaction holds
	// up the writers for that long and never the server, /health included. It
	// used to keep the statement lock until its COMMIT (AUDIT-14 C-4).
	defer {
		// A connection that goes away inside a transaction loses it under the
		// statement lock, as a commit would run.
		statement_begin(connection.port)
		db.pg_session_destroy(session)
		statement_end(connection.port)
	}
	// A read is not a message: a driver sends Parse, Bind, Describe, Execute and
	// Sync in one packet, and a large Query arrives in several. `pending` holds
	// what has arrived, and each complete message (a type byte and a length that
	// counts itself) is handled in order. Treating one read as one message lost
	// everything after the first, and psycopg waited forever for its Sync.
	pending := make([dynamic]u8, 0, 64 * 1024)
	defer delete(pending)
	buffer: [64 * 1024]u8
	for {
		n, recv_err := recv_bounded(connection, buffer[:])
		if recv_err != nil || n <= 0 do return
		append(&pending, ..buffer[:n])
		for len(pending) >= 5 {
			length := int(u32(pending[1]) << 24 | u32(pending[2]) << 16 | u32(pending[3]) << 8 | u32(pending[4]))
			if length > PG_MAX_MESSAGE do return
			// Before it has proved itself a client sends SASL messages of a few
			// hundred bytes; it could make the server hold 16 MiB each, 1 GiB over
			// 64 connections (AUDIT-16 NET-10).
			if auth != .Ready && length > PG_MAX_AUTH_MESSAGE do return
			total := length >= 4 ? 1 + length : len(pending)
			if len(pending) < total do break
			if auth != .Ready {
				// Authentication runs outside the statement lock, so a client can
				// connect and prove itself while another one is mid-transaction.
				response, next := pg_authenticate(&scram, auth, pending[:total])
				// A failed proof is answered after a pause, as PostgreSQL's auth_delay
				// does: guessing passwords was as fast as the socket (AUDIT-16
				// NET-24). The pause holds no lock, only this connection.
				if next == .Failed do time.sleep(PG_AUTH_FAILURE_DELAY)
				auth = next
				remove_range(&pending, 0, total)
				if len(response) > 0 {
					_ = send(connection, response)
					delete(response)
				}
				if auth == .Failed do return
				if auth == .Ready do connection_proved(connection)
				continue
			}
			statement_begin(connection.port)
			// The statement runs in the connection's own session (A5): LISTEN and
			// NOTIFY name it, and it runs as nobody until it proves otherwise,
			// never as whoever ran the previous statement.
			response, close := db.pg_handle_session_message(host, session, pending[:total])
			statement_end(connection.port)
			remove_range(&pending, 0, total)
			if len(response) > 0 {
				_ = send(connection, response)
				delete(response)
			}
			// What the message used on the thread's temp allocator is over with
			// its answer: a long connection kept every message's (AUDIT-16 NET-4).
			free_all(context.temp_allocator)
			if close do return
		}
	}
}

// SERVER_WRITER_WAIT_MS is how long a connection's write waits for another
// connection's transaction to end before it fails with "database is locked".
SERVER_WRITER_WAIT_MS :: 5000

@(private)
server_writer_wait :: proc(ctx: rawptr, count: int, started: time.Tick) -> bool {
	if time.tick_since(started) >= SERVER_WRITER_WAIT_MS * time.Millisecond do return false
	time.sleep(time.Millisecond)
	return true
}

// PG_MAX_MESSAGE bounds one frontend message, so a length field cannot make the
// server buffer without limit. PostgreSQL's own limit for a query is 1 GiB; this
// engine has no use for one larger than this. It was 64 MiB, which 64 clients
// could make 4 GiB of buffers (AUDIT-14 Z-7); COPY sends its rows in messages
// of their own.
PG_MAX_MESSAGE :: 16 * 1024 * 1024

// PG_MAX_AUTH_MESSAGE bounds a message before authentication, as PostgreSQL
// bounds its startup packet to 10000 bytes.
PG_MAX_AUTH_MESSAGE :: 10_000

// PG_AUTH_FAILURE_DELAY is how long a failed authentication waits for its answer.
PG_AUTH_FAILURE_DELAY :: time.Second

// policy_send queues `bytes` in the client's outbox and writes them. When the
// outbox budget is exceeded the message is discarded and the connection is
// closed on the next write, which is the drop policy.
@(private)
policy_send :: proc(connection: ^Connection, bytes: []u8) -> bool {
	host := connection.port.host
	owner := connection.owner
	if owner == 0 do return send(connection, bytes)
	if !db.host_client_enqueue(host, owner, u64(len(bytes))) do return false
	_ = send(connection, bytes)
	db.host_client_dequeue(host, owner, u64(len(bytes)))
	return !db.host_client_should_drop(host, owner)
}

@(private)
serve_frames :: proc(connection: ^Connection, proved: bool, early: []u8) {
	host := connection.port.host
	proved := proved
	// A read may carry several frames, or the first half of one: the loop keeps
	// the bytes it has not used and reads again until a whole frame is here. The
	// buffer grows up to a frame the limit allows; a fixed 64 KiB one closed the
	// connection on a frame of 100 KB (AUDIT-16 NET-13).
	buffer := make([dynamic]u8, 0, 64 * 1024)
	defer delete(buffer)
	append(&buffer, ..early)
	chunk: [64 * 1024]u8
	// message gathers a message the client sent in fragments; message_opcode is
	// its first frame's, zero while none is open.
	message := make([dynamic]u8)
	defer delete(message)
	message_opcode := u8(0)
	for {
		frame, frame_err := db.ws_read_client_frame(buffer[:], host.max_frame_bytes)
		if frame_err.kind == .Incomplete {
			db.error_free(&frame_err)
			n, recv_err := recv_bounded(connection, chunk[:])
			if recv_err != nil || n <= 0 do return
			append(&buffer, ..chunk[:n])
			continue
		}
		if !db.error_ok(frame_err) {
			// A frame against the protocol (1002), or past the size limit (1009),
			// ends the connection with a close frame that says which.
			code := frame_err.kind == .Quota_Exceeded ? u16(1009) : u16(1002)
			db.error_free(&frame_err)
			ws_close(connection, code)
			return
		}
		// Keep what followed this frame for the next turn of the loop.
		remove_range(&buffer, 0, frame.consumed)
		payload := frame.payload
		defer delete(payload)
		switch frame.opcode {
		case 8:
			// A close is answered with a close, as the protocol asks.
			ws_close(connection, 1000)
			return
		case 9:
			pong := db.ws_frame_with(payload, 10)
			_ = send(connection, pong)
			delete(pong)
			continue
		case 10:
			continue
		case 0:
			if message_opcode == 0 {
				ws_close(connection, 1002)
				return
			}
			if len(message) + len(payload) > host.max_frame_bytes && host.max_frame_bytes > 0 {
				ws_close(connection, 1009)
				return
			}
			append(&message, ..payload)
			if !frame.fin do continue
			message_opcode = 0
			if !serve_message(connection, &proved, message[:]) do return
			clear(&message)
		case 1, 2:
			if message_opcode != 0 {
				ws_close(connection, 1002)
				return
			}
			if !frame.fin {
				message_opcode = frame.opcode
				append(&message, ..payload)
				continue
			}
			if !serve_message(connection, &proved, payload) do return
		}
		// The message is answered: what it used on the thread's temp allocator
		// goes, or a long WebSocket kept every message's (AUDIT-16 NET-4).
		free_all(context.temp_allocator)
		// A fresh connection delivers nothing until it is asked; block here when
		// the buffer is empty rather than spinning on an empty read.
		if len(buffer) == 0 {
			n, recv_err := recv_bounded(connection, chunk[:])
			if recv_err != nil || n <= 0 do return
			append(&buffer, ..chunk[:n])
		}
	}
}

// serve_message answers one wire message a WebSocket sent, and says whether the
// connection goes on. On a closed server a WebSocket that did not bring a token
// on its upgrade sends AUTH first; anything else is answered with an error until
// it does.
@(private)
serve_message :: proc(connection: ^Connection, proved: ^bool, payload: []u8) -> bool {
	host := connection.port.host
	response: []u8
	is_auth := len(payload) >= 4 && u32(payload[0]) | u32(payload[1]) << 8 | u32(payload[2]) << 16 | u32(payload[3]) << 24 == db.WIRE_AUTH
	if !is_auth && !connection_still_valid(connection) {
		refusal := db.wire_encode_error(db.errf(.Permission_Denied, "the token this connection proved itself with has expired or was revoked"))
		framed := db.ws_frame(refusal)
		_ = send(connection, framed)
		delete(framed)
		delete(refusal)
		ws_close(connection, 1008)
		return false
	}
	if connection.port.closed && !proved^ && !is_auth {
		response = db.wire_encode_error(db.errf(.Permission_Denied, "this server needs a token: send AUTH first"))
	} else {
		statement_begin(connection.port)
		response = db.wire_request_owned(host, payload, connection.owner)
		statement_end(connection.port)
		if is_auth && len(response) >= 4 && response[0] == u8(db.WIRE_RESULT) {
			proved^ = true
			connection_proved(connection)
			// The AUTH message is a kind and a string: the token, kept to check again.
			if len(payload) >= 8 {
				length := int(u32(payload[4]) | u32(payload[5]) << 8 | u32(payload[6]) << 16 | u32(payload[7]) << 24)
				if length >= 0 && 8 + length <= len(payload) do connection_remember(connection, string(payload[8:8 + length]))
			}
		}
	}
	framed := db.ws_frame(response)
	sent := policy_send(connection, framed)
	delete(framed)
	delete(response)
	return sent
}

// connection_remember keeps the credential a connection proved itself with, and
// when it expires. It runs the check, so it takes the statement lock.
@(private)
connection_remember :: proc(connection: ^Connection, token: string) {
	statement_begin(connection.port)
	_, expires, valid := db.host_authenticate_until(connection.port.host, token)
	statement_end(connection.port)
	if !valid do return
	delete(connection.credential)
	connection.credential = strings.clone(token)
	sync.atomic_store(&connection.expires_us, expires)
	connection.checked = time.tick_now()
}

// connection_still_valid says whether the credential a connection proved itself
// with still holds: not past its expiry, and, checked again once a second, not
// revoked. A connection that proved nothing has nothing to lose.
@(private)
connection_still_valid :: proc(connection: ^Connection) -> bool {
	if len(connection.credential) == 0 do return true
	host := connection.port.host
	expires := sync.atomic_load(&connection.expires_us)
	if expires != 0 && db.host_now(host) > expires do return false
	if time.tick_since(connection.checked) < time.Second do return true
	statement_begin(connection.port)
	_, _, valid := db.host_authenticate_until(host, connection.credential)
	statement_end(connection.port)
	connection.checked = time.tick_now()
	return valid
}

// ws_close sends a close frame with its status code; the caller then closes.
@(private)
ws_close :: proc(connection: ^Connection, code: u16) {
	status := [2]u8{u8(code >> 8), u8(code)}
	frame := db.ws_frame_with(status[:], 8)
	defer delete(frame)
	_ = send(connection, frame)
}

// linger_close ends a connection whose request was refused before it was read
// whole: it stops sending and reads what the client still sends, for a short
// while. Closing with bytes unread makes the system reset the connection, and
// the client then reads the reset instead of the answer.
@(private)
linger_close :: proc(connection: ^Connection) {
	_ = net.shutdown(connection.socket, .Send)
	net.set_option(connection.socket, .Receive_Timeout, 200 * time.Millisecond)
	started := time.tick_now()
	drained := 0
	scratch: [16 * 1024]u8
	for drained < 4 << 20 && time.tick_since(started) < 2 * time.Second {
		n, err := net.recv(connection.socket, scratch[:])
		if err != nil || n <= 0 do break
		drained += n
	}
}

// refuse_unauthorized answers 401 and closes: the client did not prove who it is.
@(private)
refuse_unauthorized :: proc(connection: ^Connection, reason: string) {
	body := text_bytes(reason)
	defer delete(body)
	response := db.http_response(401, "text/plain", body)
	defer delete(response)
	_ = send(connection, response)
}

// issue_token prints a token for `identity_hex` and answers the exit code: the
// operator hands it to a client, which sends it as its bearer token.
@(private)
issue_token :: proc(store: ^db.Store, identity_hex: string, ttl_seconds: i64) -> int {
	identity, ok := db.identity_from_hex(identity_hex)
	if !ok {
		fmt.eprintln("miraidb-server: --issue-token needs an identity of 64 hex digits")
		return 2
	}
	token, err := db.store_issue_token(store, identity, ttl_seconds * 1_000_000, time.now()._nsec / 1000)
	if !db.error_ok(err) {
		fmt.eprintfln("miraidb-server: %s: %s", db.error_kind_name(err.kind), err.message)
		return 1
	}
	defer delete(token)
	fmt.println(token)
	return 0
}

@(private)
text_bytes :: proc(text: string) -> []u8 {
	out := make([]u8, len(text))
	copy(out, text)
	return out
}
