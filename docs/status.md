# Status

What the engine does today, what is partial, and what it does not attempt. The
feature matrix is closed (101 rows); [roadmap.md](roadmap.md) orders what is left
and [backlog.md](backlog.md) carries the detail of every item. This file is the
honest measurement: every number here was produced by a command in this tree, and
the gaps are named rather than left to be discovered.

## Done

### Storage and recovery

- Typed rows in one slice per table, in id order, one table per relation.
- Ordered indexes (B-trees) with equality, prefix and range scans.
- Primary keys (single or composite), named multi-column `UNIQUE`, `NOT NULL`,
  `DEFAULT` and `AUTOINCREMENT` with start/increment/range, independent of the
  row id.
- Segmented append-only commit log (64 MiB per segment by default, configurable), one record per
  transaction, CRC32C per record.
- In-memory log (`in_memory_log`): the same append path writes to a buffer, for
  simulation and tests without a disk.
- Offset index (`log.index`): a derived seq -> offset sidecar so replay starts
  at the snapshot boundary; validated lookups and rebuild on demand.
- Recovery coverage: a torn tail and a flipped payload bit both stop the replay
  at the previous record and repair the file.
- Full-text search: `CREATE VIRTUAL TABLE … USING fts5` keeps the postings, the
  document lengths and the corpus totals in shadow tables created in the same
  transaction. `MATCH` walks the term index, narrows the scan to the matching
  documents, ranks with BM25 (`rank`, best first) and marks matches with
  `snippet()`/`highlight()`.
- Fault injection: `Fault_Vfs` fails the nth call of open/read/write/seek/
  truncate/sync/remove/rename, or makes a write land part of its bytes. The walks
  arm the fault at every operation of a workload — the log and its rotation, a
  snapshot and a compaction, a `.sqlite` file's rewrites, journal and page
  patches — and `page_fault_arm` kills a paged database at any page write; each
  reopens without the fault and finds exactly the commits that reported success
  (backlog D8). A short write is an error, never a silent success.
- A benchmark baseline (`benchmarks/baseline.json`) records bytes per row, insert
  rate, read cost and compaction; `scripts/bench.py --check` runs as a CI gate.
- Durability modes: `Full` (fsync per commit), `Batched` (every 64 commits and
  on close) and `None`; the CLI exposes `--durability=full|batched|none`.
- **A `.sqlite` file stays current, page by page.** Opening a database from a
  `.sqlite` file reads that file's layout once and keeps it a valid SQLite
  database: after a commit only the leaf of each changed row and page 1 are
  rewritten, and a parent when a page splits — three pages, 12 KiB, at 10k, 100k
  and 250k rows, where re-encoding the state would write 172 KiB, 1.8 MB and
  4.8 MB. A table's tree and each index's are edited in place at any depth: a
  full page splits (in three around a row that fills a page by itself), the
  root keeps its page, a leaf left empty leaves the tree with its pointer and
  its page goes back on the free list, an interior page left with no entry
  merges with a sibling, and every row that leaves goes before any row that
  comes in, so rows that trade rowids in one commit keep both. A commit that the
  patcher cannot express (a schema change, a write to a WITHOUT ROWID table, a
  write-ahead log) re-encodes the file instead; a commit that leaves such a
  table alone patches the file around it. Each index of a table a commit
  wrote is patched where its entries sort: the entry of the row a change
  replaced leaves and the new row's comes in, a page that overflows splits, a
  leaf left empty gives its place back and an interior page left with no entry
  merges with a sibling, so a one-row commit to a table with a 70-page index
  writes a few of its pages. The automatic `sqlite_autoindex_*` a key
  declaration implies is patched the same way. `scripts/mirror_cost.py --check`
  is the gate and it verifies the result with real `sqlite3`; `PRAGMA stats`
  reports `mirror_pages`, `mirror_rewrites`, each re-encoding's cause
  (`mirror_rewrite:<cause>`) and `mirror_index_patches` (the index entries
  patched), and `miraidb sql --mirror-report` prints them with the time the
  file took (`mirror-us`).
  `mirror_cost.py` and `scripts/mirror_fuzz.py` hold those counts at a
  baseline, so a fallback that answers right still shows.
- An interrupted mirror commit is rolled back, not guessed at: the pages are
  journalled in SQLite's own rollback-journal format (magic, nonce, per-page
  checksum, sector-padded records), page 1 is written last, and whoever owns the
  file applies the journal and deletes it. A plain reader applies it in memory
  and leaves it on disk. A commit that finishes truncates the journal instead of
  deleting it (`journal_mode=truncate`, as SQLite's pager does in that mode) and
  keeps the file open between commits: a one-row commit with an index over
  10 000 rows went from 3.99 to 2.83 ms with the same durability (A4.4). `PRAGMA
  synchronous=OFF` reaches the file too: its commits are written with no fsync,
  0.96 ms. NORMAL and FULL both sync (the journal's record count is written
  before its one sync, so FULL's extra header sync has nothing left to do).
- Replay on open, torn-tail detection and truncation.
- Log compaction (`store_compact`, `miraidb compact`) with continuous commit
  sequences; compaction also writes a snapshot.
- Snapshot files (`store_snapshot`, `miraidb snapshot`) and startup from
  snapshot plus the records after it.
- Per-table and per-database memory accounting (`store_table_memory`,
  `store_memory`, and the totals `miraidb inspect` prints).

### History

- `SELECT ... FROM t AS OF <seq>` reads the rows as they were at that commit,
  using the versions the table keeps; an index is not used for a past read.
- The store's retention (`PRAGMA history_retention`: everything, readers,
  commits=N, seconds=N) drops after each commit the versions it no longer keeps;
  the C ABI and the `sqlite3_*` facade keep only what a reader needs (backlog
  D3). `AS OF` names a commit for each table of a join.

### Transactions

- One writer, many readers, staged writes, read-your-writes.
- A read transaction copies nothing: it takes one reference per table, and a
  commit that has to change a table a reader holds copies **that** table first.
  Opening a read after a commit costs 38 µs on the gate (21 µs over 50 000 rows,
  where it cost 24 ms); the commit that pays for a live reader costs 16.9 ms over
  20 000 rows (46 ms over 50 000), once per read generation, because after the
  copy the store owns the table again. A table a reader holds outlives the store
  and a `DROP`.
- Deterministic operation order in the log.
- Validation before logging: a rejected statement never reaches the log.
- Rewind of the log if applying a validated transaction ever fails.

### SQL

- `CREATE TABLE`, `DROP TABLE`, `CREATE [UNIQUE] INDEX`, `DROP INDEX`.
- `INSERT` (multi-row), `UPDATE`, `DELETE`, positional `?` parameters.
- `ORDER BY` breaks ties by row id, so a query with equal keys answers the same
  sequence on every run; `min`/`max` with two or more arguments are scalar
  comparisons, and `trim`/`ltrim`/`rtrim` take a set of characters.
- `CASE`, in both the simple and the searched form, wherever an expression is
  allowed (a projection, a predicate, a grouping expression, a policy or a
  trigger).
- `SELECT` with aliases, `INNER`/`LEFT`/`CROSS` joins, `WHERE`, `DISTINCT`,
  `GROUP BY`, `HAVING`, `ORDER BY`, `LIMIT`/`OFFSET`, `LIKE`/`ILIKE` with
  `ESCAPE`.
- Aggregates `count/sum/avg/min/max/total`; scalar `lower`, `upper`, `length`,
  `abs`, `coalesce`/`ifnull`, `now`.
- Index-assisted filtering on the base table, and for `UPDATE`/`DELETE` targets.
- Every result reports the commit sequence that produced it.
- `TRUNCATE` (one table-level op) and a broad scalar function set.
- `SET`/`SHOW` for process-local variables, `SHOW tables`, `DESCRIBE` for the
  catalog and `EXPLAIN` for the access plan.
- `CREATE VIEW` / `DROP VIEW`: the body is stored in `_view` and materialized as
  a temporary table when queried.
- Row-level security: `CREATE POLICY ... USING/CHECK` stored in `_policy`,
  enforced on reads and writes; `current_identity()` and `SET identity`.

### Programmable layer

- Reducers: statically linked Odin procedures, one transaction per call.
- Idempotent calls: `host_call_once` records the request id in the same
  transaction as the changes.
- Subscriptions: a `SELECT` (including joins) plus row-level insert/delete
  deltas published after each commit.
- Scheduler: persisted reducer calls (`_schedule`) with one-shot, immediate and
  interval schedules, driven by
  `host_tick`.

### Tooling

- `python3 scripts/ci.py` runs every gate in one command and reports each one;
  it is what "green" means. 62 gates (`--list` prints them): the suite (also under
  AddressSanitizer, on Windows and on a glibc Linux), the corpus, the fuzzers (SQL, damaged native files,
  damaged PostgreSQL streams), the smokes, CPython's own sqlite3 tests on the
  facade, psycopg and SQLAlchemy against the server, SQLAlchemy, Alembic and
  Django on the facade against SQLite, rusqlite, Go's go-sqlite3,
  Microsoft.Data.Sqlite, Entity Framework Core, better-sqlite3, Drizzle and
  Prisma on the facade against SQLite, the SQLite face against SQLite
  statement by statement and every scalar function with arguments of every
  storage class, the measurements, the SQLite surface count,
  the heap sanitizer and the document check.
- `miraidb` has 18 commands: `create`, `sql`, `sqlite`, `import-sqlite`,
  `export-sqlite`, `repl`, `inspect`, `describe`, `bench`, `bench-read`,
  `codegen`, `export`, `call`, `subscribe`, `check`, `compact`, `snapshot`,
  `repair`.
- The command line is decoded as UTF-8 (from the wide command line on Windows,
  where the usual argument path is the ANSI code page), and `--json` escapes a
  byte that does not form UTF-8 as `\u00XX`, so a document it prints always
  parses (`scripts/shell_smoke.py` sends `SELECT hex('é'), length('é'), char(233)`
  and checks both).
- `miraidb sql --json <db> <statement>` prints a result as one JSON array of
  rows, which is how `scripts/differential.py` compares answers against SQLite:
  one schema, one set of rows and 260 queries through both engines, with the
  rejections and intentional differences listed in the script. SQLite is asked
  through Python's `sqlite3` module, which hands back typed values: the
  `sqlite3 -json` shell used before prints `90.0` as `90`, and with the
  type-aware comparison below that read as thirteen false differences. A row is compared
  position by position only when the statement's own top-level `ORDER BY` decides
  the order, and a cell is compared by type as well as by value, so a query that
  returns a real where SQLite returns an integer is a difference (the second
  audit pass measured both defects, `AUDIT-10` P-B4/P-B5). `--json` keeps the
  `.0` on a real, so the type survives even before the comparison sees it.
- `scripts/build.py` builds both binaries and the shared libraries with `-o:speed` (what CI times and `scripts/package.py` ships) and runs the suite.
- Every package passes `odin check -vet` on Windows, and the suite runs on Linux
  under WSL (`scripts/ci.py`): on Alpine's musl, and under AddressSanitizer on
  glibc in the `archlinux` distribution. macOS is paused. Other targets (`linux_arm64`, `darwin_arm64`) are
  not checked by any gate. The POSIX lock carried a missing `core:sys/posix`
  import and two wrong integer types until the Linux build ran it.
- 758 integration tests covering CRUD, recovery, constraints, transactions,
  aggregates, indexes, joins, window functions, triggers, bind parameters,
  snapshots, compaction, migrations, reducers, subscriptions, the scheduler,
  the SQLite reader and writer, the C ABI facade and idempotency.
- A sanitizer build (`odin build src/cli -debug -sanitize:address`) turns a
  silent abort into a source line; it found the read-after-free in the SELECT
  projection loop.
- `odin check <package> -no-entry-point -vet` prints nothing for every package;
  this gate catches unused declarations, shadowed names and casts that should
  be transmutes.
- HTTP and WebSocket caps (body, header, frame) are enforced before allocation
  and answer `413`/refuse instead of crashing; a reply is written with
  `host_set_request_limits`/`host_set_frame_limit`.
- `Store_Options.compact_after_bytes` starts an opt-in background compactor that
  rewrites the log past a threshold and waits for it to double before repeating.
- `scripts/fuzz.py` feeds seeded random SQL (valid and broken) to one REPL
  process per chunk and requires the engine to survive and stay consistent;
  `scripts/soak.py` keeps writing, reading, compacting and reopening for a
  while.

### Rows on disk (opt-in)

- `Store_Options.paged_tables` (CLI `--paged`, `--page-frames=N`) puts each table
  created from then on in a page file under `<db>/tables`; a table that already
  exists stays in memory. Internal tables (the catalogs, the full-text shadow
  tables) stay in memory because the engine reads them whole.
- Pages are 4 KiB, slotted, checksummed per page, with a free list that survives
  a crash and a buffer pool with a clock hand, pins and write-back. Frame 0 is
  reserved for the header: a flush writes the dirty data pages, then page 0 with
  `applied_seq`, then syncs. The fault test breaks each write of a flush.
- The page file is a **cache over the log**, and opening proves it before
  trusting it: the catalog (below) names the sequence the log index says is the
  last record, every table and index file carries that same sequence in its own
  header, and only then does the open read the pages instead of the log. Any
  disagreement — a crash, a stale file, a torn catalog — discards the page and
  index files and rebuilds them by replay, which is what every open did before.
  `store.replays_skipped` counts the opens that did not read the log at all and
  `store.replay_records` the ones that did.
- **The catalog is `<db>/catalog`**: the schema of every table plus the counters a
  page file does not carry (`next_row_id`, `next_sequence`, `next_int_key`), all
  at one sequence. It is written after the pages of a commit are durable and
  before the commit is reported, and it is only trusted when its checksum holds,
  its sequence is exactly the log's last, and every table in it is paged (a table
  without a page file keeps its rows nowhere else, so a catalog with one is
  refused). A failed write costs a replay, never the commit.
- A single-table `SELECT` streams: rows are filtered and projected as they leave
  the pages, aggregates accumulate (`count`, `sum`, `total`, `avg`, `min`, `max`,
  `group_concat`) and `LIMIT` stops the scan. `ORDER BY`, `GROUP BY`, `DISTINCT`,
  a window, `AS OF`, a join, staged writes or an index that answers the filter
  fall back to collecting the table.
- **The directory is on disk too.** Page 0 of the table file carries the root of
  a B+tree that maps `Row_Id → {page, slot}`, so opening a table reads its root
  instead of walking every page: `page_rows_open` sets
  `opened_from_directory` and the row map is gone. A file without that marker
  (written before this change) is walked once and the directory is written back,
  which is the migration.
- `scripts/page_rss.py --check` is a CI gate over an 8-frame pool: the table file
  is 36 times the pool at 15k rows and 145 times at 60k (it holds the rows and the
  directory), and the whole process peaks at **6.4 MiB with 60k rows**, down from
  33.9 MiB when every open rebuilt the pages from the log. The statement grows
  the process by ~410 KiB either way (the 2344 KiB of the previous round included
  the peak of the one-transaction load, which the trusted open no longer pays).
- **Indexes on disk.** Each index of a paged table is a B+tree of the same 4 KiB
  pages, one file under `<db>/indexes/<table>/<index>` with a 32-frame pool. A
  leaf holds `key | row id` in key order and points to the next leaf, so a range
  scan is one pass and a cursor needs no parent stack; a branch holds a separator
  and a child per cell. Point lookups, range scans, `UNIQUE`/primary-key checks,
  updates that move a key, deletes and `TRUNCATE` all go through those pages.
  `table_memory` reports the pool, not one entry per row, and `page_rss.py`
  checks the index file grows with the rows (688 KiB → 2756 KiB for 4× the rows)
  while the statement stays near 300 KiB.
- Index files are opened, not rebuilt, on a trusted open: each one is checked
  against the sequence the catalog names and its tree is used as it stands.

**Not claimed.** An index leaf that loses its last entry is not merged back into
its neighbour, so an index that loses most of its keys keeps the leaves until it
is rebuilt (a delete never leaves a wrong answer: the cursor walks past empty
leaves, and the test deletes a third of 5000 keys); a paged table keeps one
version, so `AS OF` and `ALTER` refuse it; a read transaction of a store with
pages holds the shared lock (writers wait); a **read-only** open replays, because
a reader cannot know whether the writer beside it has pages still in flight, so
the trusted open belongs to the process that owns the directory; a key longer
than 1000 bytes cannot be indexed and the insert says so.


- **Planning.** `ANALYZE` measures each table once — row count, distinct non-null
  values and NULLs per column, the numeric range and a sixteen-bucket histogram
  over it — and the planner prices every way to read a relation with those
  numbers: a scan pays one row per row of the table, a probe pays a descent plus
  a row per id it hands over, and the cheaper one wins (`src/engine/plan.odin`).
  `EXPLAIN` prints the estimate and the cost (`est. N rows, cost C`), and the
  executor takes the same decision. Statistics are a cache in `<db>/stats`
  (checksummed, loaded on open, dropped with their table); a table nobody ran
  `ANALYZE` on keeps the old behaviour of using its index.
- **Join order and the inner probe.** A join is a nested loop, and its order is
  planned: the relation that keeps the fewest rows per outer row runs first, and
  each ON condition runs with the step that completes the relations it names, so
  a relation may run before the join it was written with. LEFT joins, `AS OF` and
  table functions keep the written order. The inner side is **probed** when the ON
  clause binds a column that leads one of its indexes: the loop reads the rows one
  outer row matches instead of the whole relation, so the same join over 200
  authors and 1 000 books reads about 1 200 rows where the scan read 200 200
  (`test_join_probes_the_inner_index`). `EXPLAIN` prints `join <name> using index
  <index> …`, `join order: …` when it changed (the order is searched by cost, so the
  step that can filter is preferred over the one that only looks small), and
  `scripts/plan_check.py` is a CI
  gate over the plans a measured fixture must produce.
- **An index can serve the order.** When the ORDER BY names the whole key of one
  in-memory index, in the index's own order and all in one direction, the executor
  walks the index instead of collecting and sorting: 342 ms to 137 ms over 50 000
  rows, and `ORDER BY id LIMIT 5` reads five rows in 4.6 ms instead of passing over
  the table in 115 ms. A LIMIT ends the walk only when nothing else can drop a row
  (a filter or a policy does, so those keep the full pass). Descending needs a
  unique index, because a reversed walk would order the ties the other way.
  `test_order_by_comes_from_the_index` checks the sequence against the sorted one,
  ties included, and counts the rows a LIMIT reads.
- **The plan reads the values it is given.** A statement is priced per execution,
  with the parameters that came with it, so `n < ?` bound to 50 keeps the estimate
  `n < 50` gets and the same access decision (`test_plan_reads_a_bound_value`); a
  statement that binds nothing keeps the old fallback of a third of the table.
- **A view is priced from its own FROM.** A view has no rows to measure until the
  statement runs, so the planner follows its query to the relation it reads (and
  follows a view over a view), and `EXPLAIN` says where the number came from
  instead of passing a guess off as a measurement
  (`test_plan_prices_a_view_from_its_own_from`).
- **The cost constants are measured.** A scan row costs 100.8 ns, a row fetched
  through an index 456.3 ns (4.5 of them) and one descent through the tree 600 ns
  (6 of them), measured over a 200 000-row table; the three constants in
  `plan.odin` are those numbers, written down with the measurement beside them, and
  an index therefore wins while it keeps under about a fifth of the table.
- **A range written as two comparisons is one range.** `v >= a AND v < b` is priced
  and answered exactly like `v BETWEEN a AND b`: one band of the table, one range
  scan, each bound keeping its own inclusivity, and the bounds written the other way
  round (`b > v AND a <= v`) are the same band
  (`test_plan_reads_a_range_written_as_two_comparisons`). One range per estimate is
  combined; two ranges on two different columns still multiply.
- **A subscription walks the planned order.** A join subscription indexes its walk
  with the same order the planner chooses for the same query, and keeps that order
  for its life (the tuple index is keyed by source position): a subscription over
  `big JOIN small` written big-first walks the small relation and probes the big
  one, instead of walking the big one and probing the small one per row. `SELECT *`
  still expands its columns in the written order.
  `test_join_subscription_walks_the_planned_order` counts the candidates walked and
  checks that the two spellings answer the same set. Staleness is no longer silent: `EXPLAIN` reprices with the
  numbers it has and names their age.
- **A join the grammar does not implement is refused, not approximated.**
  `NATURAL`, `RIGHT` and `FULL` joins used to parse as an alias for the table
  before them, which turned the first into a cross join and the other two into
  inner joins: rows came back and the answer was wrong. They now fail at parse
  time with a reason (`test_unsupported_joins_are_refused`), and `JOIN … USING`
  was already refused. `LEFT [OUTER]`, `INNER`, `CROSS` and the comma form work.
- **The suite reports no bad free.** The debug allocator used to print 3058
  unfreed-or-mis-freed lines; the last causes were a pinned read that freed the
  read cache's snapshot a second time, a test that freed the metric strings its
  result still owned, and every `EXPLAIN`, `DESCRIBE` and `SHOW` result, which
  handed a read-only literal to a caller that frees what it gets
  (`result_own`). Seven bad frees had come back since (a `ROLLBACK TO` that
  restored writes staged in the transaction arena, which `tx_discard` then
  freed on the heap); they are gone, and the unit-test gate of `scripts/ci.py`
  now fails on a bad free instead of passing over it.
- **A closed store leaves nothing behind.** The `+++ leak` lines were real
  leaks: 127,201 per suite run at `0f1e942`, 10,777 now. They were the implicit
  indexes a key declares, type names uppercased for a comparison, the log and
  snapshot paths, statistics errors and ANALYZE's scratch, every operation a
  replay decoded, every GROUP BY key after a group's first row, the tables an
  ALTER built, the error an UPSERT answered, the rows a SQLite file was
  imported from, the `sqlite_master` rows an export wrote, and the error each
  "is this catalog table there yet" probe dropped. One was worse than a leak: a
  full-text table's set of new documents was grown through a copy of its map,
  so the transaction kept pointing at storage the growth had freed.
  `src/tests/memory_test.odin` runs each of these under a tracking allocator of
  its own and fails on any block left. Then the tests stopped leaking their own
  results (a result no test reads is freed, a scalar and a formatted string
  live in the test's temporary memory), a failed SELECT frees what it built,
  and a JSON function, a variable and a PRAGMA no longer lower a name into the
  heap. Last, what a function, an operator (`||`) or a `CAST` answers lives in
  the transaction's memory, as SQLite's result lives in its statement: the
  caller copies what it keeps, and `upper('abc')` no longer leaves its text in
  the heap once per call. A program's function, and anything that opens a
  module's table or reads the catalog, still runs in the caller's memory,
  since it may keep what it makes. 5,104 lines a run, the rest test code; in a
  long explicit transaction the answers accumulate until it ends.
- **Schema changes.** `ALTER TABLE` renames the table, adds and drops columns,
  and renames a column (keeping the rows and the indexes); the CHECK
  constraints, views, trigger bodies and `UPDATE OF` lists that name the table
  or the column are rewritten, as SQLite rewrites them.
- **Triggers.** `BEFORE` and `AFTER` for `INSERT`, `UPDATE` and `DELETE`, with
  `WHEN`, `NEW` and `OLD`; a `BEFORE` body that fails stops the write. A
  column-specific (`UPDATE OF`) trigger fires when the `SET` names one of its
  columns.
- **Window frames.** `ROWS`, `RANGE` and `GROUPS` work for aggregates and value
  functions, with offsets measured in the ordering value where the unit says so.
  A window beside `GROUP BY` is refused, and so is `FILTER (WHERE …)`.
- **Ordering.** `ORDER BY` sorts after projection, and reads an index order when
  the clause names a whole index key in one direction (`LIMIT` then stops the
  walk early); otherwise it sorts.
- **Types.** One 64-bit integer width, one float width, no decimal, no
  interval, no nested row types in columns.
- **Memory.** Deleted rows are freed, but index key bytes stay in the table
  arena until the table is dropped or the process exits. There is no arena
  reset.
- **Cancellation.** `store_cancel` ends a running statement with `.Cancelled` and
  is tested, but nothing outside the tests calls it: the CLI, the server and the C
  ABI have no cancel handle or statement timeout, and `store_set_work_budget` is
  in the same state. A long query holds the read lock until it finishes.
- **Limits.** An expression may nest 100 levels and no more
  (`MAX_EXPRESSION_DEPTH`, enforced by the parser and by the evaluator, which used
  to die by stack overflow at 155-178 levels of nesting with no message). A
  chain of postfix or prefix operators (`ISNULL`, `COLLATE`, `BETWEEN`, `NOT`, `-`)
  counts as deep as it is long. SELECTs nest 20 levels (`MAX_SELECT_DEPTH`:
  subqueries, derived tables), a compound has at most 500 terms
  (`MAX_COMPOUND_TERMS`, SQLite's), and a stored value nests 64 levels
  (`MAX_VALUE_DEPTH`): each used to overflow the stack (AUDIT-14 R-6, R-9). A
  string or blob is at most 10^9 bytes, SQLite's `SQLITE_MAX_LENGTH`: `||`,
  `replace`, `concat`, `group_concat`, `printf`, `zeroblob` and `randomblob`
  answer "string or blob too big" before building a longer one (R-11). A
  statement without `LIMIT`/`OFFSET` stops producing rows as soon as it passes
  `max_rows_per_query` instead of refusing after the result exists. What is left:
  a join still builds its intermediate before the projection sees it, `LIMIT` is
  not pushed into the scan. An allocation the system refuses fails its statement
  with `.Out_Of_Memory` instead of ending the process (`AUDIT-9` A5, backlog D23,
  `test_allocation_failure_walk`).
- **The server serves many clients, one statement at a time.** Each accepted
  socket gets its own thread, so a subscriber no longer blocks anyone: a
  subscription stays open while another client writes and the write's delta is
  written to the subscriber's socket under that socket's lock
  (`scripts/broker_smoke.py` runs both at once and reads the delta).
  `host_on_commit` was never wired to the transport before this, so a live
  subscription delivered its snapshot and then nothing. Statements still run one
  at a time — the store carries the caller's identity while it executes — so a
  slow query queues the others instead of running beside them.
  **What it refuses:** `ATTACH`, `LOAD EXTENSION` and `VACUUM INTO` to a client,
  because each names a path or a module the client chose; `--allow-host` turns
  them back on for a deployment that trusts every client. A server with a
  password or an issued token (or `--closed`) refuses a client that does not
  prove who it is on HTTP (401), WebSocket and PostgreSQL; an open one warns when
  it starts. No client reads the token key or the token digests, writes the
  roles, grants or policies, or runs `SET identity` (`scripts/auth_smoke.py`).
  A misbehaving client cannot grow it or reach another client: memory stays
  flat over a long connection, every input cap holds, and a subscription or a
  LISTEN is its connection's (`scripts/net_abuse_smoke.py`).
  Reading, writing and DDL stay available, and grants still decide who may do
  them (a database with no grants allows every client let in, which is the
  default). `docs/security.md` states the model. `--statement-timeout-ms` cancels a statement that outlives it — the
  watchdog sets the store's atomic cancel flag, the executor answers `cancelled`,
  and the next statement runs — while `--budget` refuses a statement that
  overspends (after the work, not during). **What is still open:** the transport
  is plain TCP (D15) and the row quota is unreachable from the server.
- **A mirrored `.sqlite` file stays readable through DDL, and loses what the
  engine does not model.** `DROP TABLE`, `ALTER TABLE`, `DROP INDEX` and `CREATE
  INDEX` all leave a file `sqlite3` opens: the rewrite used to leave a file whose
  `sqlite_master` had no b-tree when the last table was dropped (an empty
  database, and a dropped table that held rows), and an imported index is read and
  recreated now, so a plan walks one and `DROP INDEX` finds it
  (`scripts/sqlite_abi_smoke.py` checks all of it against Python's `sqlite3`).
  **A schema change now keeps every object it was not asked to change**: a
  rewrite re-emits the file's own text for tables whose schema the engine did not
  touch, and for every view and trigger, so `ALTER TABLE parent …` no longer
  strips `child`. A table whose declaration SQLite backs with an automatic index
  — a `UNIQUE` column, a text or composite `PRIMARY KEY` — keeps its text too:
  the rewrite writes those indexes with the number the declaration gives them,
  which is what a rebuild could not do. Only the table the DDL itself changed and a
  `GENERATED` column are rebuilt (a `WITHOUT ROWID` table keeps its text and
  is written as SQLite stores it, an index b-tree keyed by its primary key), and
  `--mirror-report` prints a `mirror-lost:` line naming each. The file keeps its
  rows and its integrity; a rebuilt table loses the rules it had, loudly.
- **A written file carries the keys the model holds.** A primary key is declared
  in the table text — text, composite or the `INTEGER` rowid alias — and its
  index is written the way SQLite writes the index a declaration implies, as a
  `sqlite_autoindex_<table>_1` row with no SQL. A `UNIQUE` column travels as a
  named index row instead, because a declaration would ask for a second,
  automatic index. Before this, a text key or a `UNIQUE` column produced a file
  SQLite called malformed, or accepted duplicates in. Going the other way, an
  import reads `UNIQUE`, `PRIMARY KEY` and composite keys out of the table text
  and recreates them, so a duplicate the source refused is refused after the
  import too (`test_keys_cross_a_sqlite_file_both_ways`,
  `test_import_keeps_the_keys_sqlite_declared`, and the `keys.sqlite` fixture
  whose automatic indexes carry no SQL).
- **Three wrong answers the second audit found are fixed.** Text positions are
  characters, `substr` counts a negative start from the end, `WHERE` converts a
  text to a number first, `--json` keeps the `.0` on a real, and `INSERT OR
  REPLACE` is implemented instead of refused by accident (`AUDIT-10` P-B1/P-B2/
  P-B3/P-B7). `OR IGNORE`, `OR FAIL` and `OR ROLLBACK` followed (roadmap S2).
- **The leak report was real, and now a statement leaves nothing.** A tracking
  allocator around the store (`tools/leakcheck`) showed five live allocations per
  read where the suite printed nine lines per statement, and it now shows **zero**
  for every read shape, including `EXPLAIN` and a subquery. Three of the defects
  were error messages nobody kept: a statement asked whether `_view`, `_policy`,
  `_triggers`, `_grant`, `_attach` and `_virtual` were tables, and every answer
  built a formatted message to say "no" (`tx_table_probe` asks the same question
  without building anything). The rest were the lexer's quoted text, the read set,
  the plan's steps, the projection names, a `to_lower` copy per comparison, the
  `EXPLAIN` fragments, `PRAGMA`'s lowered name and its rows array, and the slices
  an `INSERT`/`UPDATE`/`DELETE` builds for a `RETURNING` it never uses. A write now
  keeps exactly the row it wrote (two to four blocks) and does not grow per
  statement, and `INSERT OR REPLACE` repeated 2 000 times went from 1.25 KiB to
  about 250 bytes per statement (the commit log's own growth).
- **An error message belongs to whoever receives the error.** `errf` allocates it,
  and `error_free` gives it back; a caller that inspects the kind and drops the
  error frees it there. That was the largest single source of the remaining leak
  lines: a `REPLACE` that collided built one message per statement to explain the
  first attempt and threw it away.
- **A tombstone owns nothing.** `table_prune_versions` dropped a deleted row from
  the map without freeing its values or the array that held its versions, so every
  `INSERT OR REPLACE` left the replaced row behind.
- **Row history is the caller's decision.** A commit used to keep the version of
  every row it replaced for the life of the process, because a read may be pinned
  to an older sequence at any time. `store_prune_history` drops it when no read is
  pinned, `store_pin_read`/`store_unpin_read` track the pins so a pinned read keeps
  what it needs, and the CLI prunes after every statement because it keeps no
  history: `INSERT OR REPLACE` repeated 2 000 times went from 1.6 KiB to 1.2 KiB
  per statement (`test_prune_history_respects_a_pin`).
- **Two defects a Linux build found.** `uuid_format` answered a slice of a local
  array - a string pointing into a frame the caller had already left, which works
  only while nothing overwrites that stack - and the newer toolchain refuses it
  outright. And `filepath.abs` on POSIX fails when the file does not exist yet, so
  the *first* open of a database failed on Linux (the lock file is created by the
  open itself): the directory is resolved and the name appended. Windows never saw
  either, which is the point of building elsewhere.
- **A collation can come from the program.** `store_register_collation` (and
  `miraidb_create_collation`) registers a comparison, and `COLLATE <name>` asks it
  wherever a comparison happens: `WHERE`, `ON`, `HAVING`, `CASE`. The three
  built-in names stay the engine's and cannot be replaced; an unknown name is now
  refused (it used to fall back to `BINARY`, which answered a question nobody
  asked). A host comparison has no folded form, so `ORDER BY`, `GROUP BY`,
  `DISTINCT`, a window's own ordering and a column declaration refuse it with a
  message instead of sorting by bytes while comparing differently
  (`test_host_collations`).
- **A window can sit inside a larger expression.** The executor fills the window
  into a hidden slot of the row and evaluates the projection afterwards, so
  `count(*) * 100.0 / sum(count(*)) OVER ()` answers, with or without `GROUP BY`.
  Writing it found that the `LIMIT` pushdown only looked for a window at the top of
  a projection: a nested one let the scan stop early and the window answered from
  the rows it was allowed to read (`test_windows_inside_expressions`).
- **A program can make its own code callable from SQL.** A scalar function
  registered on the store is looked up only where a name would otherwise be
  unknown, so the builtins keep their names; the arity is checked before the
  handler runs; the arguments are the engine's, so the function works per row, in
  `WHERE` and as the argument of an aggregate. `miraidb_create_function` carries
  the same thing across the C boundary, with text copied in both directions
  (`test_host_functions`, `scripts/capi_smoke.py`).
- **The C ABI reaches every lever the engine has.** 33 `miraidb_*` exports and
  the `sqlite3_*` facade (all 306 of SQLite's functions, S8): open with flags (read-only, in-memory, no-sync, paged),
  interrupt, the row quota and work budget with `miraidb_work_used`, an identity
  and a token (`miraidb_set_identity`, `miraidb_identity`, `miraidb_issue_token`,
  `miraidb_authenticate`, which answers `MIRAIDB_DENIED` for an unknown or expired
  token and changes nobody), SQLite's primary result codes and, when asked, the
  narrow constraint ones. The threading contract is written in
  `include/miraidb.h`: one connection and its statements to one thread at a time,
  two threads may use two connections on the same file, `miraidb_interrupt` is the
  one call that may run against a busy connection.
- **A token is a property of the database, not of a host.** The lookups moved from
  `Host` to `Store` (`store_token_key`, `store_token_digest`, `store_issue_token`,
  `store_authenticate`) with the clock passed in, so an embedded connection can
  authenticate without building a reducer catalog. The key cache moved with them —
  which also stopped `host_destroy` from leaking it — and `_meta` is created on
  first use, because without that every connection invented its own key and no
  token survived a reopen (`test_credential_without_a_host`,
  `scripts/capi_smoke.py`).
- **The embedding layers answer misuse instead of reading freed memory.** A
  statement used after `finalize`, or through a connection already closed, gets
  `MIRAIDB_MISUSE` (2) from the C ABI and `SQLITE_MISUSE` from the facade; a bind
  past the statement's parameters gets `SQLITE_RANGE` (25) instead of growing the
  list. Both were measured as an access violation and a silent acceptance in
  `AUDIT-10` P-A3/P-B6.

## Not implemented: a second writer, and replication

- **One process writes one log.** A second process that opens the same directory
  for writing is refused with `locked` and the owner's pid: an OS lock on
  `<directory>/lock` (Windows `LockFileEx`, POSIX `fcntl`) is taken on open and
  released on close or death. A second process can still **use** the database,
  through the owner:
  `miraidb-server` serves HTTP wire messages, WebSocket frames and Postgres, and
  each connection has its own subscriptions and byte budget
  (`scripts/broker_smoke.py` proves it with two processes). The identity a
  connection authenticated as is kept **per connection** (`test_connection_identity`):
  two clients never share the identity policies see, and `SET identity` inside a
  request persists for that client only.
- **Two soak tests shared a directory.** `test_soak_workload` and
  `test_soak_update_delete_prune` both opened `_test_soak`, so when the second found
  the first's handle still alive it refused with "already open by pid N". The prune
  soak has its own directory now, and the refusal it produced was a name collision
  rather than a lock that outlives its owner.
- **A reader can open beside the writer (D18b).** The lock file has two bytes: the
  writer byte is taken exclusively, the reader byte shared by readers and writers
  alike. `store_open(..., read_only = true)` (CLI `--read-only`) therefore opens
  while another process is writing. A reader replays the log into memory, so it
  never touches the writer's page files; it cannot write (`Transaction_Read_Only`
  from every mutation path, including DDL and `compact`); and it is a snapshot of
  the state at open, not a follower. While a reader is open the writer keeps
  committing but a **compaction is refused** with `locked`, because compaction
  replaces the log file the reader may be replaying. Two writers are still
  refused, and `scripts/lock_smoke.py` proves all of it with two processes
  (`test_read_only_opens_beside_a_writer` covers the in-process cases).

What is still missing is opening the directory *directly* with the page files
trusted instead of replayed, and streaming commits to a follower.

- **Nothing streams commits between processes**; a reader sees the state at open
  and has to reopen to see later commits. The second *writer* is refused, not
  queued.
- **No follower.** There is no way to run a read-only copy that catches up, and
  no way to promote one.
- **No failover, no leader election, no consistency story for a partition.**
  Those are deliberately out of scope until log shipping exists.

What is already in place to build on: a segmented commit log with a CRC32C per
record, a replay path that applies records in order, a snapshot plus an offset
index to start replay from, and a wire/HTTP layer that can carry bytes. The plan
is in `docs/backlog.md` (D14): serve `GET /log?since=<seq>`, run
`miraidb replica <db> <url>` as a read-only follower applying records through the
same replay path, and test a lagging follower and a dead leader. Failover stays
unclaimed.

Everything else that is missing is listed in `docs/roadmap.md`, by goal: speed
against the reference (R1–R4), SQLite's surface (S1–S7) and depth and hardening
(the D items), each detailed in `docs/backlog.md`. The feature matrix is closed
and every row has a test.

## Invariants to keep when extending

1. A commit is durable before it is visible.
2. Nothing that fails validation is written to the log.
3. Replay of the same log always produces the same state.
4. SQL and reducers share one insert/update path.
5. The engine depends only on Odin's `core`.
6. No embedded scripting runtime: SQL plus linked Odin code.
