# Serving a database to other machines

`miraidb-server` puts one database on a socket. This page states what it trusts,
what it refuses, and what it does not defend against, so a deployment does not
have to read the source to find out.

## The model

Inside one process, the caller *is* the host: an embedded `store_open` may
`ATTACH` any file, load an extension, or export a copy, because the code holding
the handle already runs with the process's authority. Nothing on this page
applies to that use.

A socket changes who the caller is. A client sends a statement and a token, and
the server decides. Three statements reach past the database into the machine
that owns it:

| Statement | What it reaches |
|---|---|
| `ATTACH '<path>' AS name` | any file path the process can read |
| `LOAD EXTENSION name AT 'host:port'` | host code (a module in another process) or a network peer |
| `VACUUM INTO '<path>'` | any file path the process can write |

A client chooses the path or the module name, so the server refuses all three
unless it was started with `--allow-host`. The refusal is
`Permission_Denied` with a message that says so, it changes nothing, and the
commit sequence does not move. An embedded caller, and any statement that names
the database rather than the machine (`SELECT`, `INSERT`, DDL), is unaffected.

```text
$ miraidb-server data/db --port=8080        # ATTACH / LOAD EXTENSION / VACUUM INTO refused
$ miraidb-server data/db --port=8080 --allow-host   # every client is trusted
$ miraidb-server data/db --port=8080 --statement-timeout-ms=2000 --budget=10000000
```

## Identity and grants

A request runs under the identity its bearer token authenticated, or under none,
never under the identity a previous request left behind. Policies are checked
against that identity when the database has any: `CREATE POLICY` and `GRANT`
decide who may read or write what.

**Credentials close the server.** It is closed when it has a PostgreSQL password
(`--password` or `MIRAIDB_PG_PASSWORD`), when its database has a token key (it
issued a token or signed a JWT, even if every token has since expired), or with
`--closed`. Checking a credential never creates the key, so a refused bearer
does not change an open server. A closed server answers a client that
does not prove who it is with nothing but `GET /health`:

| Front | Proof | Without it |
|---|---|---|
| HTTP | `Authorization: Bearer mt_...` on every request | `401` |
| WebSocket | the bearer token on the upgrade, or an `AUTH` message first | every other message answers an error |
| PostgreSQL | SCRAM-SHA-256 with the server's password | the startup is refused (`28000`); a closed server with no password refuses every PostgreSQL client |

A token that does not check out is refused on every server, open or closed: the
client asked to be someone and is not. A server without credentials accepts
every client and says so on stderr when it starts.

```text
$ miraidb-server data/db --issue-token=<64 hex digits>   # prints mt_..., then exits
$ miraidb-server data/db --port=8080                     # closed: the database has a token
```

A JWT is HS256, signed with the database's key, and names its identity in
`sub`. It must carry an `exp` and is refused before its `nbf`, with a minute of
leeway for clocks that disagree; a server started with `--jwt-audience=AUD` or
`--jwt-issuer=ISS` also requires its `aud` (a string or an array) and its `iss`
to name them. A token without an `exp` used to be valid forever. The header and
the claims are parsed as JSON: the header must say `"alg":"HS256"` and carry no
`crit`, only top-level claims count, and an `exp` or `nbf` that is not a number,
or lies past any reachable date, makes the token invalid.

A WebSocket keeps the credential it proved itself with. Past its expiry no delta
is sent and the next message is refused and the connection closed (1008); a
revoked token is noticed the same way, checked again at most once a second. A
failed SCRAM proof is answered after a one-second pause.

A PostgreSQL session proves the password, not an identity, so it runs as no
identity: the grants and policies it meets are those of `'*'`.

**What a client never reaches.** Grants decide only if a client cannot rewrite
them, so a server's client, closed or open, is refused (`Permission_Denied`,
nothing changes) when it:

- reads `_token` or `_meta`: `_meta` holds the key that signs every token and
  JWT, and reading it was minting any identity;
- creates, writes, alters, renames or drops any table whose name starts with
  `_` (the engine's catalogs: tokens, grants, owners, triggers, views and the
  rest), directly or through a trigger or a view, or puts a trigger on one. The
  engine keeps those catalogs in step with what a client may do (CREATE VIEW,
  CREATE TRIGGER on its own table, ALTER TABLE, full-text tables), but a client
  never writes them itself. A client's trigger runs as the client even when the
  engine's own write fires it (a full-text table's `_content` shadow);
- sets a pragma that is the whole database's: `synchronous`,
  `history_retention` or `page_size`;
- runs `GRANT`, `REVOKE`, `CREATE`/`ALTER`/`DROP POLICY` or `ALTER TABLE ... ROW
  LEVEL SECURITY` on a table it does not own (on its own table it may, as an
  owner may in PostgreSQL), or any of `CREATE`/`ALTER`/`DROP ROLE`, a role's
  membership, `GRANT ... ON ALL TABLES` over a table it does not own and `ALTER
  DEFAULT PRIVILEGES`, which are the superuser's (src/engine/pg_access.odin);
- takes a role its identity does not hold, by `SET [LOCAL] ROLE`, `SET role =`
  or `set_config('role', ...)` (after `SET ROLE` a session has that role's
  grants and nothing else, the host's too);
- runs `SET identity`, which named any identity without a token.

The host sets these up: the CLI or an embedded `store_open` on the directory
while the server is stopped, or a server started with `--allow-host`, which
trusts every client with them as it does with files. An embedded caller is the
host and is not refused.

**Grants are opt-in.** A database with no grant rows allows everything to every
client that is let in: create, read, write and drop. A deployment that must keep
an authenticated client from reading or writing creates its grants first, and
then the same statements are refused for a client without the right: `SELECT`
for a read (a subquery, a view and a subscription read too), `insert`,
`update` or `delete` for a write. A table's owner has every right on it
without a grant, and the host reads every table, as PostgreSQL's superuser
does; the host's writes ask the grants as a client's do.

**A table has an owner.** A table a client creates is that client's (`_owner`);
one the host creates is the host's. Once the database grants anything, or the
table has a row policy, only its owner (or the host) may alter, rename, drop,
index or put a trigger on it, as in PostgreSQL. A client still creates tables,
which are its own. A table's policies, grants and owner follow it when it is
renamed and go with it when it is dropped, and a column a policy reads cannot
be dropped or renamed. Before this, any client could rename a table out of its
policy, or put a trigger on it that copied the rows the policy hid into a table
of its own (AUDIT-14 Z-2 to Z-4).

**A subscription reads as its subscriber.** A change is re-read for each
subscription with the identity that made the subscription, whoever committed
it, so a row policy filters every delta as it filters the snapshot (Z-1).
A commit that changes who may read what (a grant, a role, a table's owner or
its row policy) ends the subscriptions it affects: one whose subscriber may no
longer select a table it reads, or one over a table whose row policy changed,
receives `SUBSCRIPTION_CLOSED` (message 14, with its id and the reason) and no
more deltas; the connection and its other subscriptions stay. Before, an open
subscription kept receiving the rows a revoked grant no longer allowed
(AUDIT-16 DE-54). A client that may still read subscribes again.

## What is not defended

- **Transport.** The socket is plain TCP: no TLS, no HTTP/2, no certificate
  pinning (backlog D15). Anything that must not be read in transit needs a
  tunnel in front of this server.
- **Work per statement.** `--statement-timeout-ms` cancels a statement that
  outlives it (the client gets `cancelled` and the server keeps serving) and
  `--budget` caps the work one statement may spend, refusing it *after* the work
  is done rather than during. One statement at a time runs per database, so a
  slow query delays the others. Neither flag is on by default, and the row quota
  (`max_rows_per_query`, `--row-quota` on the CLI) has no server flag yet.
- **Memory.** Expression depth is bounded (100 levels, refused by the parser and
  the evaluator), and so are nested SELECTs (20), compound terms (500) and the
  nesting of a stored value (64). SQLite's own limits hold with its messages:
  2000 columns in a table, an index, a result set and a SET list, 2000 terms
  in an ORDER BY or a GROUP BY, 32766 parameters; and an allocation the system refuses fails its statement with
  `out of memory` instead of ending the process (backlog D23): a 4 MiB ballast
  carries the statement to its next checkpoint. The temporary allocator and a
  few registries are outside that guard.
- **One writer.** The server holds the directory lock; a second server on the
  same directory is refused with the owner's pid. Readers may open beside it with
  `--read-only`.
- **The client registry and network input.** `max_clients`, the request,
  header and frame caps limit what one client can make the server hold, and the
  buffers grow only up to those caps. A body sent with `Content-Encoding: zlib`
  must inflate within the request cap (413 otherwise); a request with two
  `Content-Length` headers or a `Transfer-Encoding` is refused. Before it
  authenticates, a PostgreSQL message is at most 10 000 bytes; after, one COPY
  holds at most 64 MiB and a connection at most 1024 prepared statements and
  1024 portals (64 MiB together), and a portal ends with its Sync outside a
  transaction. What a message used on a connection's thread is freed once it is
  answered, so a long connection does not grow. A subscriber whose socket stops
  taking writes is cut off after one send timeout (5 s) instead of holding every
  commit; a subscription, a LISTEN and an UNSUBSCRIBE belong to the connection
  that made them, and go with it. A client that has not authenticated is cut off after
  `--auth-timeout-ms` (60 s by default), counted from its connection, not from
  its last read; a WebSocket on a closed server stays under that deadline until
  its AUTH. A client over `max_clients` is refused before a thread starts.

## Connections

Each accepted socket is served on its own thread. A subscription stays open and
receives a delta frame per commit that touches its tables, while other clients
connect, read and write. Statements are serialised: the store carries the
caller's identity while a statement executes, so two statements at once could see
each other's. The delta of a commit is written to the subscriber's socket under
that socket's lock, never by two threads at once.

A frame may arrive in pieces and a read may carry several frames; the loop waits
for the rest of a frame and drains what it has, rather than closing the
connection. Client frames follow RFC 6455: unmasked frames, reserved bits or
opcodes, and fragmented or oversized control frames close the connection with
1002; a message may come in fragments; a ping is answered with its pong and a
close with a close. The upgrade and the bearer token are read from the header
lines only. NOTIFY reaches PostgreSQL connections only: it has no WebSocket
message.

## Misuse of a handle

A handle the embedding layer hands out is a pointer, and a host may keep one
after it stopped being valid. The entry points check it against the layer's set
of live handles before dereferencing, so a statement used after `finalize`, a
statement whose connection was closed, and a second `finalize` all answer a
misuse error (`MIRAIDB_MISUSE`, `SQLITE_MISUSE`) and do nothing. A bind index past
the statement's parameters is `SQLITE_RANGE`, not a silent growth of the list.
Each handle is live as one kind only (connection, statement, blob, backup, and
the `miraidb_*` connection and statement), so a statement passed where a
connection goes is misuse too. The lifetimes are SQLite's, and
`scripts/sqlite_abi_handles.py` compares them with SQLite's own:

- a connection whose open failed answers its error and closes, and every other
  call on it is misuse;
- a column name lives until finalize, and `sqlite3_errmsg` keeps its pointer
  across another `sqlite3_errmsg`;
- `sqlite3_close` answers `SQLITE_BUSY` while a blob or a backup is open on the
  connection (a backup holds both of its connections), and `sqlite3_close_v2`
  leaves it open until the last one ends;
- blob I/O and backup steps hold the connections' mutexes.

The error text `miraidb_errmsg(NULL)` answers is each thread's own.

What this does not defend against: a pointer that was never handed out by this
layer, or a host that keeps a stale handle long enough for the allocator to hand
the same address to a new statement — the old handle then names the new one, as it
would in any C library. The guarantee is that a handle this layer forgot answers
an error instead of touching freed memory.
