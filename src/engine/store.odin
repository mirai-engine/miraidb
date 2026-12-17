package engine

import "core:os"
import "core:fmt"
import "base:runtime"
import "core:sync"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:thread"
import "core:time"

// Store_Options controls how a database is opened.
Store_Options :: struct {
	// persistent keeps the database in a commit log on disk. When false the
	// database is purely in memory and disappears on close.
	persistent: bool,
	// create makes the database directory and log when they are missing.
	create: bool,
	// durable gates the durability mode. When false the log never fsyncs
	// (Durability.None); when true it uses `durability`, which defaults to
	// Full (fsync every commit).
	durable:    bool,
	durability: Durability,
	// checksum defaults to CRC32C; Checksum.None disables record digests.
	checksum:   Checksum,
	// in_memory_log records commits in a buffer instead of a file. The tables are
	// already in memory, so the database is ephemeral either way; this mode is
	// for simulation and tests that want the commit path without a disk.
	in_memory_log: bool,
	// vfs replaces the file system the log talks to. The default is the OS.
	// in-memory Vfs keeps a persistent database in RAM, which is how a host
	// builds a scratch database without a disk.
	vfs: ^Vfs,
	// compact_after_bytes starts the background compactor: when the log grows
	// past this many bytes a worker rewrites it as one snapshot. Zero leaves it
	// off. It only applies to a persistent database on the OS file system.
	compact_after_bytes: u64,
	// paged_tables puts the rows of tables created from now on in page files
	// under <path>/tables instead of the in-memory row map. The page file is a
	// cache of the log: it is rebuilt from the log when it is opened, so a
	// crash never leaves it as the only copy. Existing tables stay in memory.
	paged_tables: bool,
	// read_only opens the directory as a reader: it takes the shared side of the
	// lock, so it can run beside a writer, and it refuses to write. A reader
	// replays the log into memory, so it never touches the writer's page files.
	read_only: bool,
	// repair_log opens a database whose log is damaged with committed records
	// after the damage: the log is cut at the damage, and those records are
	// lost. Without it such an open is refused and the log left as it is
	// (AUDIT-16 DUR-3); `miraidb repair` is the explicit way to cut it.
	repair_log: bool,
	// page_frames is how many 4 KiB pages of each table file stay in the buffer
	// pool. Zero means the default.
	page_frames: int,
	// log_segment_bytes is where the log opens its next file; zero means
	// LOG_SEGMENT_MAX.
	log_segment_bytes: i64,
}

// STORE_DEFAULT_PAGE_FRAMES is the pool size when the caller does not set one.
STORE_DEFAULT_PAGE_FRAMES :: 256

// BACKGROUND_COMPACT_INTERVAL is how often the worker looks at the log size.
BACKGROUND_COMPACT_INTERVAL_MS :: 100

// Store is one database: a set of tables plus the commit sequence that orders
// every change. It is safe for one writer and many readers; the write lock is
// held for the whole duration of a write transaction.
// Cached_Expression is one parsed expression and the query that owns its nodes.
Cached_Expression :: struct {
	query: Query,
	expr:  ^Expr,
}

Store :: struct {
	// default_session is the session of the calls that come with no connection
	// (session.odin): the engine's own reads, and the tests and tools that run
	// SQL on a store.
	default_session: Session,
	// log_segment_bytes is the store's Store_Options.log_segment_bytes, given
	// to the log again whenever it is reopened.
	log_segment_bytes: i64,
	// host is the process that owns this store, when there is one. It lets a
	// statement reach the module registry (LOAD EXTENSION); a store used without a
	// host simply records the catalog row.
	host: ^Host,
	// lock is the ownership of the database directory, when it is on the OS file
	// system. A virtual file system and an in-memory log have no second process.
	lock: Db_Lock,
	mutex:         sync.RW_Mutex,
	// writer serializes the write transactions: one holds it from its BEGIN
	// through its commit's flush, and takes `mutex` exclusively only while the
	// commit applies. Readers start and run while a write transaction is open,
	// where an open BEGIN used to keep every new reader waiting (AUDIT-14 C-3).
	writer:        sync.Mutex,
	// The commits' deltas go out in commit order once the writer is let go
	// (AUDIT-14 C-5), through a queue a commit joins while it still holds the
	// writer (store_publish_enqueue): one thread at a time hands them out,
	// `publish_drainer`, and a commit of another thread waits for its turn
	// without the writer. A recursive mutex taken with the writer held put a
	// subscriber that commits from its callback (it held the mutex and asked
	// for the writer) against a writer waiting for the mutex: both hung
	// (DE-49, CON-4).
	publish_mutex:   sync.Mutex,
	publish_cond:    sync.Cond,
	publish_queue:   [dynamic]^Publish_Item,
	publish_drainer: int,
	// side guards what a statement changes outside its transaction, which a
	// reader may walk at the same time: the connected virtual tables and the
	// listeners.
	side:          sync.Recursive_Mutex,
	tables:        map[string]^Table,
	// spare_txs are closed transactions handed back with their arenas emptied,
	// ready for the next one. Opening an arena maps and commits fresh pages
	// (VirtualAlloc on Windows), which was most of the cost of a small
	// transaction: an empty write transaction took 14 us. Keeping the Tx with it
	// saves its heap allocation too, ~110 ns of a ~490 ns empty commit (T10b).
	// arena_mutex guards the list, not the store, since readers open
	// transactions concurrently.
	spare_txs:     [dynamic]^Tx,
	arena_mutex:   sync.Mutex,
	// expr_cache holds the parsed CHECK and per-row DEFAULT expressions, keyed by
	// their text (store_expression).
	expr_cache:       map[string]^Cached_Expression,
	expr_cache_mutex: sync.Mutex,
	// apply_validated is set while tx_commit applies a transaction that held the
	// write lock from its first statement: its inserts need no second unique
	// probe. Replay and grouped commits leave it false.
	apply_validated: bool,
	// traded holds, while a commit is applied, the rows whose unique key an
	// earlier update of the same commit took (table_update): rows that trade
	// keys meet halfway through the apply, each update in turn. Every one is
	// updated later in the commit, or the commit is refused
	// (store_trades_settled).
	traded: map[Store_Traded]bit_set[0 ..< 64],
	commit_seq:    u64,
	// last_commit_us is the wall clock of the last applied commit, fixed when
	// the commit lands (not when the transaction started).
	last_commit_us: i64,
	// latency histograms: bucket i counts the commits and queries that took
	// between 2^(i-1) and 2^i microseconds (bucket 0 is under one microsecond).
	commit_latency: [LATENCY_BUCKETS]u64,
	query_latency:  [LATENCY_BUCKETS]u64,
	commit_count:   u64,
	query_count:    u64,
	next_table_id: u32,
	path:          string,
	// alloc is the allocator the store was opened with. A worker thread (the
	// background compactor) has its own context, so it must allocate and free
	// with the same allocator the store's memory came from.
	alloc:         mem.Allocator,
	// registry holds the functions, aggregates and collations a program
	// registered on the store, which every connection sees; a connection's own
	// are its session's (Session.registry). They live in this process, not in
	// the log: a reopen starts without them.
	registry:      Registry,
	// commit_ops is the buffer a commit lists its ops in, kept from commit to
	// commit (tx_commit); commit_ops_busy marks it taken, so a commit inside
	// another makes its own.
	commit_ops:      [dynamic]Store_Op,
	commit_ops_busy: bool,
	// statement_cache keeps the parse of the queries run by their text
	// (sql_execute), up to STATEMENT_CACHE_SIZE, behind statement_cache_mutex.
	statement_cache:       map[string]Statement_Entry,
	statement_cache_mutex: sync.Mutex,
	// tree_cache keeps the trees a statement reads beside its own (a view's
	// query, a policy's predicate) by their use and text, up to
	// TREE_CACHE_SIZE, behind tree_cache_mutex (tree_cache.odin).
	tree_cache:            map[string]Tree_Entry,
	tree_cache_mutex:      sync.Mutex,
	// trigger_lists keeps the triggers a write fires, by table, event and
	// timing, for a catalog generation, behind trigger_lists_mutex
	// (trigger_list).
	trigger_lists:         map[string]Trigger_List,
	trigger_lists_mutex:   sync.Mutex,
	// catalog_generation moves on with every commit that changes what a
	// statement's names resolve to (store_op_changes_catalog), and with every
	// ATTACH and DETACH. A tree resolved at one generation is parsed again at
	// another (store_catalog_generation), as SQLite prepares a statement again
	// after a schema change. Atomic: a reader compares it without the lock,
	// which a statement prepared inside a BEGIN holds already.
	catalog_generation: u64,
	// catalog_parent is the store this one is attached to: a change to this
	// catalog changes what the parent's statements resolve to, so it moves the
	// parent's generation too.
	catalog_parent: ^Store,
	// vtab_modules are the virtual table modules a program registered, and
	// vtabs the tables connected through them (vtab.odin). Process state, like
	// the collations.
	vtab_modules:  map[string]Vtab_Module,
	vtabs:         [dynamic]^Vtab,
	// cancelled asks every statement on the store to stop at its next row: the
	// server's statement timeout. One connection's interrupt is its session's
	// (Session.cancelled). It is cooperative: a running statement checks it
	// between rows, so the caller still owns the outcome.
	cancelled:     bool,
	// grants_state caches whether the permission catalog has any rows, so a
	// database that never granted anything skips the check entirely: 0 not
	// known, 1 none, 2 some. Atomic: readers fill it while a writer runs, and a
	// commit that writes the catalog clears it.
	grants_state: int,
	// advisory_locks are PostgreSQL's advisory locks: which session holds
	// each key, and how many times (pg_dialect.odin).
	advisory_mutex: sync.Mutex,
	advisory_locks: map[i64]Advisory_Hold,
	// sequences_given is what each sequence's nextval or setval gave last in
	// this process, outside any transaction: a rollback does not take a value
	// back, as PostgreSQL's does not (pg_objects.odin).
	sequences_mutex: sync.Mutex,
	sequences_given: map[string]Sequence_Given,
	// counter_floors_read says the table counters' floors `_pg_sequence` keeps
	// were read into sequences_given (pg_counter_floor), once per process.
	counter_floors_read: bool,
	// advisory_xact_holds counts the holds transactions took, so a
	// transaction's end looks for its own only while there are any. Atomic.
	advisory_xact_holds: int,
	// token_key is the HMAC key credential digests are built with, loaded on
	// first use. It lives here rather than on the Host because a token is a
	// property of the database: an embedded connection that never built a Host
	// still has to authenticate a credential.
	token_key:     []u8,
	// jwt_audience and jwt_issuer, when set (the server's --jwt-audience and
	// --jwt-issuer), are what a JWT's aud and iss must name (AUDIT-14 Z-6).
	jwt_audience: string,
	jwt_issuer:   string,
	// pinned_reads holds the sequences pinned read transactions are reading at. A
	// row version is only needed by a reader at an older sequence, so a read that is
	// pinned keeps the history it can still see, and with none pinned the caller may
	// drop all of it. Before this, a commit kept every version it replaced for the
	// life of the process: an UPDATE cost ~900 bytes per statement.
	pinned_reads:  [dynamic]u64,
	// retention is how much row history the store keeps, and commit_times when
	// its commits landed, for a retention in seconds (retention.odin, D3).
	retention:     Retention,
	commit_times:  [dynamic]Commit_Time,
	// host_access allows the statements that reach outside the database: ATTACH
	// reads a file path, LOAD EXTENSION runs host code, VACUUM INTO writes one.
	// An embedded caller is the host and starts with it enabled; a server turns it
	// off unless it was started to trust its clients, because these statements
	// believe whatever path or module name the statement holds.
	host_access:   bool,
	// work_used accumulates the work every statement on the store spent: a
	// measure of the database, like rows_scanned. The cap on one statement is
	// its session's (Session.max_work_per_call).
	work_used:         u64,
	// listeners is who asked to hear about a channel: LISTEN adds an owner,
	// UNLISTEN takes it away, and NOTIFY delivers to everyone but the sender. One
	// map of pairs, not a map of maps: a map stored in another map is a copy here
	// and a write to it is lost.
	listeners: map[Listener_Key]bool,
	// on_notify delivers one notification to one listener. The server installs it
	// and turns it into the wire's NotificationResponse; an embedded session has
	// none and the delivery is dropped.
	on_notify:     Notification_Deliver,
	on_notify_ctx: rawptr,
	// rows_scanned is how many rows every scan visited since the last reset. It is
	// what proves a predicate narrows a scan instead of being checked per row.
	rows_scanned: u64,
	// stream_scans counts the queries answered by the page-streaming path: they
	// never collected the table, which is the claim the memory test rests on.
	stream_scans: u64,
	// apply_seq is the commit being applied; table versions are stamped with it.
	apply_seq:           u64,
	// mirror_guard runs around each write of the mirrored SQLite file (begin,
	// then end): the shared-file layer takes SQLite's EXCLUSIVE lock there
	// (sqlite_share.odin).
	// The begin answers whether it took the lock: a commit that did not get
	// it within the connection's busy timeout writes nothing.
	mirror_guard:        proc(ctx: rawptr, begin: bool) -> bool,
	// mirror_vfs is what the mirrored file is written through (nil: the
	// operating system), and mirror_failed says the last commit could not write
	// it, so the connection reads the file again before its next statement (D8).
	mirror_vfs:          ^Vfs,
	mirror_failed:       bool,
	// temp_used says the temp schema has been read or written: SQLite makes
	// it on first use, and PRAGMA database_list lists it from then on.
	temp_used:           bool,
	mirror_guard_ctx:    rawptr,
	// statement_tx is the transaction a write outside BEGIN runs in, and
	// statement_thread the thread running it: a function that runs SQL on
	// its connection mid-statement runs it there (sql_run_statement).
	statement_tx:        ^Tx,
	statement_thread:    int,
	// sqlite_rules makes a statement answer as SQLite does where the engine's
	// own rules differ: a division by zero is NULL, an overflowing integer a
	// REAL, a CAST reads a number's prefix, case folds ASCII only
	// (docs/sqlite-semantics.md). The sqlite3_* face and a SQLite file set it.
	sqlite_rules:        bool,
	// sqlite_mirror is the .sqlite file this database was opened from. After a
	// commit the pages the commit touched are written back to it, so the file
	// stays a SQLite database a client can open. The commit log is still the
	// truth; the mirror is a cache of it in another format.
	sqlite_mirror:       string,
	// sqlite_page_size_pending is a PRAGMA page_size waiting for the next VACUUM.
	// It is the connection's, as SQLite's is, and is not logged.
	sqlite_page_size_pending: int,
	// mirror is that file's layout, read once and then patched page by page.
	mirror:              ^Sqlite_Mirror,
	// super_journal is the super-journal of the transaction over several
	// databases this store is committing its part of, "" outside one
	// (super_journal.odin); super_entered says its part reached the disk.
	super_journal:       string,
	super_entered:       bool,
	// super_crash is the test seam that stops such a commit around its
	// commit point.
	super_crash:         Super_Crash,
	// The cost of the mirror, in pages: what a commit had to write, and how many
	// commits fell back to re-encoding the whole file.
	mirror_pages_written: int,
	mirror_bytes_written: u64,
	mirror_full_writes:   int,
	// mirror_rewrite_causes counts those re-encodings by what made the patcher
	// give up (Sqlite_Mirror.fallback_reason; "unpatchable table" when the file
	// has a table it cannot patch, a WITHOUT ROWID one, so that every commit
	// re-encodes it; "layout" when the file could not be read), and
	// mirror_index_patches the index entries commits took out or put in where
	// they sort (mirror_patch_indexes). mirror_flush_ns is
	// the time keeping the file current took, rewrites included. The gates read
	// them (scripts/mirror_cost.py, scripts/mirror_fuzz.py): a fallback that
	// still answers right is not a patch (A4.1).
	mirror_rewrite_causes: map[string]int,
	mirror_index_patches:  int,
	mirror_flush_ns:       u64,
	// mirror_reason says why the last commit re-encoded the mirrored file.
	mirror_reason:        string,
	// mirror_touched names what this store's commits to a shared file changed
	// since its connection last looked (store_mirror_note_touched).
	mirror_touched:       [dynamic]string,
	// mirror_kept holds the catalog text the imported file had (a table's
	// CREATE statement, a view, a trigger), so a rewrite can re-emit an object it
	// did not have to change instead of rebuilding it from a model that does not
	// hold its rules (D27).
	mirror_kept:          [dynamic]Mirror_Kept,
	// mirror_kept_lock guards mirror_kept: a rewrite rebuilds it while it
	// holds the store's lock shared, which readers of sqlite_schema hold too,
	// and they read freed or another table's text (CON-3). It guards
	// mirror_rewrite_causes too, which PRAGMA stats reads.
	mirror_kept_lock:     sync.RW_Mutex,
	// mirror_kept_indexes counts the entries of mirror_kept that are an index
	// the engine could not build, so a write to a table without one pays a
	// comparison and not a walk (tx_kept_index_refusal).
	mirror_kept_indexes:  int,
	// mirror_skip_reasons says, by index name, why the last import could not
	// build an index; store_mirror_keep moves each reason to its kept entry.
	mirror_skip_reasons:  map[string]string,
	// mirror_losses names the objects the last rewrite had to rebuild from the
	// engine's model, which drops whatever that model cannot express.
	mirror_losses:        [dynamic]string,
	log:           Commit_Log,
	vfs:           ^Vfs,
	persistent:    bool,
	last_error:    Error,
	// last_error_mutex guards last_error: the compactor's thread records its
	// failures there while a commit records its own (AUDIT-14 C-6).
	last_error_mutex: sync.Mutex,
	// damaged is why a commit stopped halfway through applying (a page it could
	// not read or write back): the rows in memory are then neither the old state
	// nor the new one, so every statement is refused until the database is
	// opened again from its log (D8).
	damaged:       Error,
	// compact_thread, compact_stop and compact_bytes drive the opt-in
	// background compactor. The worker holds the same write lock compaction
	// always takes, so a writer pauses instead of failing.
	compact_thread:     ^thread.Thread,
	compact_stop:       bool,
	compact_bytes:      u64,
	// compact_floor is the size right after the last rewrite. A snapshot of a
	// large database can be bigger than the threshold, so the worker waits for
	// the log to double before rewriting again instead of spinning.
	compact_floor:      u64,
	// compact_count counts successful background rewrites; a test can wait on it
	// instead of inferring from a file size.
	compact_count:      u64,
	// on_commit runs after a transaction is durable and visible, with what it
	// changed (Commit_Changes: its own copy of the list, TEMP marked), from
	// either commit path (store_publish). Subscriptions use it to publish deltas.
	on_commit:     proc(ctx: rawptr, store: ^Store, changes: ^Commit_Changes),
	// sqlite_names names an unaliased expression column by its text, as SQLite
	// does, instead of PostgreSQL's ?column?. The sqlite3_* facade sets it.
	sqlite_names:  bool,
	on_commit_ctx: rawptr,
	// replay_records and replay_buffer_bytes are what the last replay walked and
	// the largest record it had to hold. They are diagnostics a test reads to
	// prove the log is not loaded whole.
	replay_records:      u64,
	// repair_log is the open's Store_Options.repair_log; log_cut_bytes is how
	// many bytes the replay cut off the end of the log, a torn tail or, when
	// repairing, the damage and what followed it.
	repair_log:          bool,
	log_cut_bytes:       i64,
	// snapshot_ignored says the open found the snapshot damaged and rebuilt the
	// state from the log alone, which holds it whole (AUDIT-16 DUR-11).
	snapshot_ignored:    bool,
	replay_buffer_bytes: int,
	// stats holds what ANALYZE measured, keyed by table name, and stats_seq the
	// sequence it was measured at. It is a planner cache: see stats.odin.
	stats:     map[string]Table_Stats,
	// stats_lock guards `stats`: ANALYZE installs and frees entries while a
	// statement plans, without the store's lock, from the map (DE-47).
	stats_lock: sync.RW_Mutex,
	stats_seq: u64,
	// replays_skipped counts opens that used the catalog and the page files
	// instead of replaying. One means the database opened without walking the log.
	replays_skipped:     u64,
	// read_only says the directory is open as a reader: the lock is shared, the
	// page files are not touched, and every write is refused.
	read_only:           bool,
	// paged_tables and page_frames are the options new tables inherit, and
	// has_paged says whether any table of this store is paged: a read then keeps
	// the store lock for the whole transaction instead of taking a snapshot.
	paged_tables: bool,
	page_frames:  int,
	has_paged:    bool,
}

// Store_Op is one atomic change inside a transaction. The same representation
// is serialized into the commit log and applied at replay time.
Store_Op_Kind :: enum u8 {
	Create_Table = 1,
	Insert       = 2,
	Update       = 3,
	Delete       = 4,
	Truncate     = 5,
	Drop_Table   = 6,
	Create_Index = 7,
	Drop_Index   = 8,
	Alter_Table  = 9,
}

Store_Op :: struct {
	kind:   Store_Op_Kind,
	name:   string,
	schema: Table_Schema,
	index:  Index_Schema,
	row_id: Row_Id,
	values: []Value,
}

// store_path_is_memory reports whether a path names a database that lives in this
// process, the way SQLite spells one: ":memory:", the empty name, and the "file:"
// URIs that ask for memory ("file::memory:?cache=shared",
// "file:memdb1?mode=memory&cache=shared"). A program written against the sqlite3
// API starts with one of these, so refusing them meant such a program could not
// start at all (D28).
store_path_is_memory :: proc(path: string) -> bool {
	if len(path) == 0 do return true
	if strings.equal_fold(path, ":memory:") do return true
	if strings.has_prefix(path, "file:") {
		rest := path[len("file:"):]
		if at := strings.index_byte(rest, '?'); at >= 0 {
			query := rest[at:]
			rest = rest[:at]
			if strings.contains(query, "mode=memory") do return true
		}
		if strings.equal_fold(rest, ":memory:") do return true
	}
	return false
}

// store_is_database_directory reports a directory that holds an engine
// database: its log is there.
store_is_database_directory :: proc(path: string) -> bool {
	return os.exists(log_segment_path_temp(path))
}

@(private)
log_segment_path_temp :: proc(path: string) -> string {
	return strings.concatenate({path, "/log"}, context.temp_allocator)
}

// store_discard_unopened frees a store whose open stopped before its log was
// open: the maps and the session it starts with went with a bare free, and
// leaked (AUDIT-16 DUR-15).
@(private)
store_discard_unopened :: proc(store: ^Store) {
	session_destroy(&store.default_session)
	delete(store.tables)
	registry_destroy(&store.registry)
	delete(store.pinned_reads)
	delete(store.path)
	free(store)
}

store_open :: proc(path: string, options: Store_Options) -> (^Store, Error) {
	// The ballast an allocation the system refuses is answered from (D23).
	oom_hold()
	settings := options
	open_path := path
	// An in-memory spelling is not a directory to create. In memory there is no
	// log to be durable about, no directory to page and nothing to compact.
	if store_path_is_memory(open_path) {
		settings.persistent = false
		settings.create = !settings.read_only
		settings.durable = false
		settings.durability = .None
		settings.vfs = nil
		settings.paged_tables = false
		settings.compact_after_bytes = 0
		open_path = ""
	}
	store := new(Store)
	session_init(&store.default_session, store)
	store.alloc = context.allocator
	store.tables = make(map[string]^Table)
	store.registry.functions = make(map[string]Scalar_Function_Def)
	store.registry.aggregates = make(map[string]Aggregate_Function_Def)
	store.registry.collations = make(map[string]Collation_Def)
	store.pinned_reads = make([dynamic]u64)
	store.persistent = settings.persistent
	store.vfs = settings.vfs
	// The store keeps its own copy: an attached database's path is the text of
	// its ATTACH, which the statement frees, and the log's directory is this
	// copy too (DE-75).
	store.path = strings.clone(open_path)
	store.paged_tables = settings.paged_tables
	store.read_only = settings.read_only
	store.repair_log = settings.repair_log
	store.host_access = true
	if store.read_only {
		if settings.create {
			store_discard_unopened(store)
			return nil, errf(.Invalid_Argument, "a read-only open cannot create the database")
		}
		// The page files belong to the writer: a reader replays into memory.
		store.paged_tables = false
	}
	store.page_frames = settings.page_frames
	if store.page_frames <= 0 do store.page_frames = STORE_DEFAULT_PAGE_FRAMES
	if settings.in_memory_log {
		store.log = log_open_memory()
		memory_register(store)
		return store, ERROR_NONE
	}
	if !settings.persistent {
		memory_register(store)
		return store, ERROR_NONE
	}
	if len(open_path) == 0 {
		store_discard_unopened(store)
		return nil, errf(.Invalid_Argument, "a persistent database needs a path")
	}
	// A virtual file system has no directories: the log path names the file.
	if settings.vfs == nil && !os.exists(open_path) {
		if !settings.create {
			store_discard_unopened(store)
			return nil, errf(.Io, "database %s does not exist", open_path)
		}
		if mkdir_err := os.make_directory_all(open_path); mkdir_err != nil {
			store_discard_unopened(store)
			return nil, errf(.Io, "cannot create %s: %v", open_path, mkdir_err)
		}
		// The new directory is a name in its parent, durable once the parent is
		// synced (AUDIT-14 D-4); the log inside syncs the directory itself.
		if settings.durable {
			if dir_err := vfs_sync_parent(nil, open_path); dir_err.kind != .None {
				store_discard_unopened(store)
				return nil, dir_err
			}
		}
	}
	// The directory is owned from here on. A second process that finds it held is
	// refused with the owner's pid instead of appending to a log it does not own.
	if settings.vfs == nil {
		role := store.read_only ? Db_Lock_Role.Reader : Db_Lock_Role.Writer
		lock, lock_err := db_lock_acquire(open_path, role)
		if lock_err.kind != .None {
			store_discard_unopened(store)
			return nil, lock_err
		}
		store.lock = lock
	}
	durability := settings.durability
	if !settings.durable do durability = .None
	checksum := settings.checksum
	if checksum == .Default do checksum = .CRC32C
	// A transaction over several databases that never reached its commit
	// point is taken out of the log before anything reads it.
	if !store.read_only {
		if super_err := store_super_recover(open_path, settings.vfs); super_err.kind != .None {
			db_lock_release(&store.lock)
			store_discard_unopened(store)
			return nil, super_err
		}
	}
	log, log_err := log_open(store.path, settings.create, durability, checksum, settings.vfs)
	if log_err.kind != .None {
		// What the open got as far as (its path, at least) goes with it.
		error_drop(log_close(&log))
		db_lock_release(&store.lock)
		store_discard_unopened(store)
		return nil, log_err
	}
	store.log = log
	store.log_segment_bytes = settings.log_segment_bytes
	store.log.segment_max = store.log_segment_bytes
	// A paged database whose page files and catalog name the sequence the log
	// ends at needs no replay: the pages are the rows and the catalog is the
	// schema. Anything short of that falls back to discarding the pages and
	// rebuilding them from the log, which is what every open did before.
	trusted := false
	if store.paged_tables && store.vfs == nil && !store.read_only {
		trusted_ok, trusted_err := store_open_trusted(store)
		if trusted_err.kind != .None {
			// Through store_close, as a failed replay goes: what the open
			// loaded is freed and nothing is written (AUDIT-16 DUR-15).
			store.damaged = errf(.Io, "the open failed")
			store_close(store)
			return nil, trusted_err
		}
		trusted = trusted_ok
	}
	if !trusted {
		if discard_err := store_discard_pages(store); discard_err.kind != .None {
			// Through store_close, as a failed replay goes: what the open
			// loaded is freed and nothing is written (AUDIT-16 DUR-15).
			store.damaged = errf(.Io, "the open failed")
			store_close(store)
			return nil, discard_err
		}
		if snapshot_err := store_load_snapshot(store); snapshot_err.kind != .None {
			// Through store_close, as a failed replay goes: what the open
			// loaded is freed and nothing is written (AUDIT-16 DUR-15).
			store.damaged = errf(.Io, "the open failed")
			store_close(store)
			return nil, snapshot_err
		}
		if replay_err := store_replay(store); replay_err.kind != .None {
			// What the replay applied goes with the store, and nothing of it
			// is written: a damaged store flushes no page (store_close).
			store.damaged = errf(.Io, "the open failed during replay")
			store_close(store)
			return nil, replay_err
		}
	}
	// Statistics are a planner cache and load without a replay: the file carries
	// its own checksum, and a stale one only means plans read older numbers.
	stats_load(store)
	// A database attached is the connection's (Session.attached), as in
	// SQLite: none comes back with the principal. A file written before keeps
	// its _attach table, which nothing reads now.
	if settings.compact_after_bytes > 0 {
		// A database opened with the option always gets the worker; if the
		// thread cannot start, compaction stays available through the explicit
		// call and the failure is reported, not hidden.
		if !store_start_background_compaction(store, settings.compact_after_bytes) {
			store_note_error(store, errf(.Internal, "cannot start the background compactor"))
		}
	}
	memory_register(store)
	return store, ERROR_NONE
}

store_log_path :: proc(directory: string) -> string {
	return strings.concatenate({directory, "/log"})
}

// store_close closes the database and frees the store. Its error is the
// final sync of the log failing: the last commits a Batched log held may not
// be on the disk (DUR-12). The caller owns it.
store_close :: proc(store: ^Store) -> Error {
	if store == nil do return ERROR_NONE
	// A release from another thread no longer reaches what is about to go.
	memory_unregister(store)
	store_vtab_close(store)
	store_stop_background_compaction(store)
	// A paged table is flushed before it is closed so a clean shutdown leaves the
	// page files current; a crash leaves them stale, which the next open rebuilds.
	// A damaged store writes none of what it holds.
	if !store.read_only && store.damaged.kind == .None {
		if flush_err := store_flush_pages(store, store.commit_seq); flush_err.kind != .None {
			store_note_error(store, flush_err)
		}
	}
	// A table a read transaction still holds outlives the store: the reference
	// count frees it when the last reader ends.
	for _, table in store.tables {
		table_release(table)
	}
	delete(store.tables)
	mirror_destroy(store.mirror)
	store_mirror_kept_destroy(store)
	store_mirror_skip_reasons_clear(store)
	delete(store.mirror_skip_reasons)
	delete(store.token_key)
	delete(store.jwt_audience)
	delete(store.jwt_issuer)
	for loss in store.mirror_losses do delete(loss)
	delete(store.mirror_losses)
	clear(&store.mirror_losses)
	delete(store.mirror_reason)
	for cause in store.mirror_rewrite_causes do delete(cause)
	delete(store.mirror_rewrite_causes)
	delete(store.traded)
	delete(store.publish_queue)
	for name in store.mirror_touched do delete(name)
	delete(store.mirror_touched)
	delete(store.sqlite_mirror)
	session_destroy(&store.default_session)
	statement_cache_clear(store)
	delete(store.advisory_locks)
	for name in store.sequences_given do delete(name)
	delete(store.sequences_given)
	delete(store.commit_ops)
	tree_cache_clear(store)
	trigger_lists_clear(store)
	registry_destroy(&store.registry)
	for key in store.listeners do delete(key.channel)
	delete(store.listeners)
	delete(store.pinned_reads)
	delete(store.commit_times)
	for tx in store.spare_txs {
		virtual.arena_destroy(&tx.arena)
		free(tx, runtime.heap_allocator())
	}
	delete(store.spare_txs)
	for text, entry in store.expr_cache {
		delete(text)
		query_destroy(&entry.query)
		free(entry)
	}
	delete(store.expr_cache)
	stats_destroy(store)
	close_err := log_close(&store.log)
	db_lock_release(&store.lock)
	error_free(&store.last_error)
	error_free(&store.damaged)
	// A page failure no statement answered (one of the flush above) dies here.
	page_failure_clear()
	delete(store.path)
	free(store)
	return close_err
}

// store_damage records that a commit stopped halfway through its apply. The
// catalog goes, so the next open rebuilds the pages from the log rather than
// trust pages an eviction of that commit may have written.
store_damage :: proc(store: ^Store, cause: Error) {
	if store.damaged.kind != .None do return
	store.damaged = errf(.Io, "the database must be reopened: a commit failed halfway (%s)", cause.message)
	if !store.persistent do return
	path := store_catalog_path(store)
	defer delete(path)
	if log_file_exists(store.vfs, path) {
		fs := log_vfs_or_os(store.vfs)
		error_drop(fs.ops.remove(fs, path))
	}
}

// store_refusal is the error a damaged store answers every statement with.
store_refusal :: proc(store: ^Store) -> Error {
	if store == nil || store.damaged.kind == .None do return ERROR_NONE
	return errf(store.damaged.kind, "%s", store.damaged.message)
}

// store_note_error records a failure the store reports instead of returning: a
// cache that could not be written, a database ATTACH could not restore. The store
// owns `err` from here on, and the message it replaces is freed.
store_note_error :: proc(store: ^Store, err: Error) {
	if store == nil do return
	sync.mutex_lock(&store.last_error_mutex)
	defer sync.mutex_unlock(&store.last_error_mutex)
	error_free(&store.last_error)
	store.last_error = err
}

// store_last_error_kind is the kind of the last error a background step or a
// flush recorded, read under the lock the writers take.
store_last_error_kind :: proc(store: ^Store) -> Error_Kind {
	sync.mutex_lock(&store.last_error_mutex)
	defer sync.mutex_unlock(&store.last_error_mutex)
	return store.last_error.kind
}

// Mirror_Kept is one catalog entry as the imported file spelled it. `signature`
// is the model the engine built from it; while that signature still matches, the
// original text is what a rewrite emits.
Mirror_Kept :: struct {
	kind:      string,
	name:      string,
	table:     string,
	sql:       string,
	signature: string,
	// has_rules is true when the file's declaration carried something the engine's
	// model cannot express, so a rebuild is worth reporting and a plain table's is
	// not.
	has_rules: bool,
	// can_keep is false when the file's declaration and the engine's storage do
	// not describe the same record (mirror_text_keepable). Keeping such a
	// statement would declare a shape the pages do not have, which SQLite
	// rejects as a malformed schema.
	can_keep:  bool,
	// key_indexes names, in the order SQLite numbers them, the engine index that
	// carries each automatic index the kept text implies. Empty when the text
	// declares no key beyond the rowid.
	key_indexes: []string,
	// modelled is set for a view or a trigger the import made an engine
	// object: from then on the engine's catalog says whether it exists, so a
	// DROP removes it from the file too. One the engine could not read stays
	// text the file keeps.
	modelled:  bool,
	// An index the engine could not build (an expression over a function or a
	// collation only the program that wrote the file had) is kept as the file
	// had it: `payloads` are its entries' records in key order, which a rewrite
	// writes back unchanged, and `reason` is the error building it gave. Its
	// table refuses writes until the index can be built (D24), so the entries
	// stay the ones its rows imply.
	payloads:  [][]u8,
	reason:    string,
}

// store_mirror_keep records the file's catalog, so a later rewrite can put back
// what the engine does not model.
store_mirror_keep :: proc(store: ^Store, file: ^Sqlite_File) {
	// What the engine models is asked before the list is locked: the catalog
	// it reads may look the list up.
	modelled := store_catalog_objects(store, context.temp_allocator)
	sync.rw_mutex_lock(&store.mirror_kept_lock)
	defer sync.rw_mutex_unlock(&store.mirror_kept_lock)
	// Why a kept index could not be built outlives the list it is in: a rewrite
	// keeps the catalog again from the file it wrote, which no import read.
	reasons := make(map[string]string, 4, context.temp_allocator)
	for kept in store.mirror_kept {
		if kept.kind == "index" do reasons[strings.clone(kept.name, context.temp_allocator)] = strings.clone(kept.reason, context.temp_allocator)
	}
	for name, reason in store.mirror_skip_reasons {
		reasons[strings.clone(name, context.temp_allocator)] = strings.clone(reason, context.temp_allocator)
	}
	store_mirror_skip_reasons_clear(store)
	store_mirror_kept_clear(store)
	for &table in file.tables {
		schema, found := store.tables[table.name]
		if !found do continue
		keys, keys_ok := mirror_key_indexes(&table, &schema.schema)
		can_keep := mirror_text_keepable(&table, &schema.schema) && keys_ok
		if !can_keep {
			for name in keys do delete(name)
			delete(keys)
			keys = nil
		}
		append(
			&store.mirror_kept,
			Mirror_Kept {
				kind = strings.clone("table"),
				name = strings.clone(table.name),
				table = strings.clone(table.name),
				// The text is owned here: the caller destroys the Sqlite_File the
				// import read, and a borrowed slice would be freed with it.
				sql = strings.clone(table.sql),
				signature = schema_signature(&schema.schema),
				can_keep = can_keep,
				has_rules = mirror_text_has_rules(table.sql),
				key_indexes = keys,
			},
		)
	}
	for &object in file.others {
		known := false
		for row in modelled do known ||= row.type == object.kind && row.name == object.name
		append(
			&store.mirror_kept,
			Mirror_Kept {
				kind = strings.clone(object.kind),
				name = strings.clone(object.name),
				table = strings.clone(object.table),
				sql = strings.clone(object.sql),
				modelled = known,
			},
		)
	}
	for tree in file.index_trees {
		if strings.has_prefix(tree.name, "sqlite_autoindex_") do continue
		sql := ""
		for index in file.indexes do if index.name == tree.name do sql = index.sql
		if len(sql) == 0 do continue
		table, found := store.tables[tree.table]
		if !found do continue
		built := false
		for index in table.schema.indexes do built ||= strings.equal_fold(index.name, tree.name)
		if built do continue
		payloads, read := sqlite_index_payloads(file, tree.root)
		if !read do continue
		reason := reasons[tree.name] or_else ""
		append(
			&store.mirror_kept,
			Mirror_Kept {
				kind = strings.clone("index"),
				name = strings.clone(tree.name),
				table = strings.clone(table.schema.name),
				sql = strings.clone(sql),
				payloads = payloads,
				reason = len(reason) > 0 ? strings.clone(reason) : fmt.aprintf("index %s cannot be built", tree.name),
			},
		)
		store.mirror_kept_indexes += 1
	}
}

// store_mirror_skip_reasons_clear forgets why the last import skipped its
// indexes.
store_mirror_skip_reasons_clear :: proc(store: ^Store) {
	for name, reason in store.mirror_skip_reasons {
		delete(name)
		delete(reason)
	}
	clear(&store.mirror_skip_reasons)
}

// store_mirror_kept_index is the kept index named `name`, one the engine could
// not build.
store_mirror_kept_index :: proc(store: ^Store, name: string) -> (Mirror_Kept, bool) {
	if store == nil || store.mirror_kept_indexes == 0 do return {}, false
	sync.rw_mutex_shared_lock(&store.mirror_kept_lock)
	defer sync.rw_mutex_shared_unlock(&store.mirror_kept_lock)
	for kept in store.mirror_kept {
		if kept.kind == "index" && strings.equal_fold(kept.name, name) do return mirror_kept_copy(kept), true
	}
	return {}, false
}

// store_mirror_kept_lookup is the kept entry named `name`, copied into the
// temporary allocator: the list may be rebuilt as soon as the lock goes.
store_mirror_kept_lookup :: proc(store: ^Store, name: string) -> (Mirror_Kept, bool) {
	sync.rw_mutex_shared_lock(&store.mirror_kept_lock)
	defer sync.rw_mutex_shared_unlock(&store.mirror_kept_lock)
	for kept in store.mirror_kept {
		if kept.name == name do return mirror_kept_copy(kept), true
	}
	return {}, false
}

@(private)
mirror_kept_copy :: proc(kept: Mirror_Kept) -> Mirror_Kept {
	out := kept
	alloc := context.temp_allocator
	out.kind = strings.clone(kept.kind, alloc)
	out.name = strings.clone(kept.name, alloc)
	out.table = strings.clone(kept.table, alloc)
	out.sql = strings.clone(kept.sql, alloc)
	out.signature = strings.clone(kept.signature, alloc)
	out.reason = strings.clone(kept.reason, alloc)
	if kept.key_indexes != nil {
		out.key_indexes = make([]string, len(kept.key_indexes), alloc)
		for name, i in kept.key_indexes do out.key_indexes[i] = strings.clone(name, alloc)
	}
	if kept.payloads != nil {
		out.payloads = make([][]u8, len(kept.payloads), alloc)
		for payload, i in kept.payloads do out.payloads[i] = slice_clone_bytes(payload, alloc)
	}
	return out
}

@(private)
slice_clone_bytes :: proc(data: []u8, alloc: mem.Allocator) -> []u8 {
	out := make([]u8, len(data), alloc)
	copy(out, data)
	return out
}

// store_mirror_kept_destroy frees the list; nothing else may hold the store.
store_mirror_kept_destroy :: proc(store: ^Store) {
	store_mirror_kept_clear(store)
}

// store_mirror_kept_clear empties the list; the caller holds its lock
// exclusively, or the store alone.
@(private)
store_mirror_kept_clear :: proc(store: ^Store) {
	for kept in store.mirror_kept {
		// A view or a trigger has no signature, and freeing a string that was
		// never cloned would free the empty literal.
		if len(kept.kind) > 0 do delete(kept.kind)
		if len(kept.name) > 0 do delete(kept.name)
		if len(kept.table) > 0 do delete(kept.table)
		if len(kept.sql) > 0 do delete(kept.sql)
		if len(kept.signature) > 0 do delete(kept.signature)
		for name in kept.key_indexes do delete(name)
		delete(kept.key_indexes)
		for payload in kept.payloads do delete(payload)
		delete(kept.payloads)
		if len(kept.reason) > 0 do delete(kept.reason)
	}
	delete(store.mirror_kept)
	store.mirror_kept_indexes = 0
	// The array is gone: leaving its length behind would let the next append write
	// into freed memory.
	store.mirror_kept = nil
}

// mirror_text_has_rules reports whether a CREATE TABLE statement says something
// the engine's schema model does not hold, so that a rebuild of it is reported.
mirror_text_has_rules :: proc(sql: string) -> bool {
	for word in ([]string{"REFERENCES", "UNIQUE", "CHECK", "DEFAULT", "COLLATE", "GENERATED"}) {
		if sqlite_contains_word(sql, word) do return true
	}
	return false
}

// mirror_text_keepable reports whether the file's declaration and the engine's
// storage describe the same record, so the statement can be re-emitted verbatim.
//
// A text that declares as many columns as the engine's table is kept. A
// generated column in it is the engine's generated column (the import declares
// it so, and the facade's own text is the one it was made with): the writer
// leaves a VIRTUAL one out of the record (sqlite_virtual_mask), as SQLite
// stores it, and writes a STORED one in its place (DE-112).
//
// A key is a second question, answered by mirror_key_indexes: the text may declare
// it as long as every automatic index it implies can be written with the number
// the declaration gives it.
mirror_text_keepable :: proc(table: ^Sqlite_Table, schema: ^Table_Schema) -> bool {
	return len(table.columns) == len(schema.columns)
}

// mirror_key_indexes maps each automatic index the file's text implies, in the
// order SQLite numbers them, to the engine index that carries it. A group with no
// unique index of its own means the text cannot be kept: writing it would declare
// an automatic index the file does not have, and SQLite calls that malformed.
mirror_key_indexes :: proc(table: ^Sqlite_Table, schema: ^Table_Schema) -> ([]string, bool) {
	names := make([dynamic]string, 0, len(table.key_order))
	used := make([]bool, len(schema.indexes))
	defer delete(used)
	for group in table.key_order {
		matched := false
		for index, i in schema.indexes {
			if used[i] || !index.unique do continue
			if !schema_index_matches(&schema.indexes[i], group) do continue
			used[i] = true
			append(&names, strings.clone(index.name))
			matched = true
			break
		}
		if !matched {
			for name in names do delete(name)
			delete(names)
			return nil, false
		}
	}
	return names[:], true
}

// schema_signature is a stable text form of what the engine models about a table.
// Two schemas with the same signature produce the same engine table, so a rewrite
// may keep the file's original CREATE statement; any difference means the engine
// changed the table and the statement has to be rebuilt.
schema_signature :: proc(schema: ^Table_Schema) -> string {
	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	if schema.ephemeral do strings.write_string(&builder, "temporary ")
	for column in schema.columns {
		not_null := column.not_null ? "notnull" : "nullable"
		fmt.sbprintf(&builder, "%s:%v:%s;", column.name, column.type.kind, not_null)
	}
	for position in schema.primary_key do fmt.sbprintf(&builder, "pk:%d;", position)
	for index in schema.indexes {
		if index.implicit do continue
		fmt.sbprintf(&builder, "index:%s:%v:", index.name, index.unique)
		for position in index.columns do fmt.sbprintf(&builder, "%d,", position)
	}
	return strings.clone(strings.to_string(builder))
}

// store_set_sqlite_mirror makes every later commit write the state back to
// `path`, which must already hold this database. The caller owns `path`.
store_set_sqlite_mirror :: proc(store: ^Store, path: string) {
	if store == nil do return
	// A SQLite database keeps SQLite's default: its foreign keys are declared
	// and enforced after PRAGMA foreign_keys = ON (a connection opened on it
	// starts from its own session's); and its statements answer with SQLite's
	// rules.
	store.default_session.foreign_keys_off = true
	store.sqlite_rules = true
	delete(store.sqlite_mirror)
	store.sqlite_mirror = strings.clone(path)
	// The layout is read now, while every row the file holds is still in the
	// store: a delete is the one operation that has no values to name its row
	// with, so it needs the map a commit would otherwise build too late.
	mirror_destroy(store.mirror)
	store.mirror = nil
	built, build_err := mirror_build(store, store.sqlite_mirror)
	if build_err.kind == .None {
		store.mirror = built
	} else {
		error_free(&build_err)
	}
}

// store_sqlite_mirror_flush brings the mirrored file up to date with a commit.
// It patches the pages the commit touched; a commit it cannot express that way
// (a schema change, a table it cannot address by rowid, a page that no longer
// fits) re-encodes the file instead. It takes the read lock, so the commit path
// calls it after releasing its own write lock. A failure is the commit's failure
// when the file is the database's only copy (a store without a log of its own);
// a store with a log only reports it (D8). `changes` are the commit's durable
// changes, with the row each update and delete replaced
// (commit_changes_durable).
store_sqlite_mirror_flush :: proc(store: ^Store, changes: ^Commit_Changes = nil, guarded: ^bool = nil) -> Error {
	if store == nil || len(store.sqlite_mirror) == 0 do return ERROR_NONE
	sync.shared_lock(&store.mutex)
	defer sync.shared_unlock(&store.mutex)
	started := time.tick_now()
	defer store.mirror_flush_ns += u64(time.tick_since(started))
	// The guard (EXCLUSIVE, for a file other processes share) is taken right
	// before the first write, and `guarded` tells the caller to let it go.
	// A reader of another process that keeps its lock past the connection's
	// busy timeout makes the commit fail with "database is locked", as SQLite's
	// does: the engine wrote anyway after five seconds, under that reader's
	// open transaction, which then read a malformed file (SQF-7).
	exclusive :: proc(store: ^Store, guarded: ^bool) -> bool {
		if guarded == nil || guarded^ || store.mirror_guard == nil do return true
		if !store.mirror_guard(store.mirror_guard_ctx, true) do return false
		guarded^ = true
		return true
	}
	// A file another process keeps in WAL mode is not written: its commits
	// live in the -wal, which a later open plays back over whatever the engine
	// wrote into the file, so the engine's commit was lost (SQF-4). The engine
	// reads such a file with its WAL and refuses to write it while the WAL is
	// there (decision of 2026-12-13), as a second writer would wait.
	wal := strings.concatenate({store.sqlite_mirror, "-wal"}, context.temp_allocator)
	if log_file_exists(store.mirror_vfs, wal) {
		return errf(.Locked, "database is locked: %s is in WAL mode in another connection, and the engine does not write under its write-ahead log", store.sqlite_mirror)
	}
	// A journal a failed write left beside the file goes back into it first: the
	// next commit's pages would otherwise land on a torn file that no journal
	// covers any more (D8). The layout is then read again from the file.
	if store.mirror_vfs != nil || sqlite_journal_hot(nil, strings.concatenate({store.sqlite_mirror, "-journal"}, context.temp_allocator)) {
		if !exclusive(store, guarded) do return errf(.Locked, "database is locked")
	}
	recovered, recover_err := sqlite_journal_recover_file(store.sqlite_mirror, store.mirror_vfs)
	if recover_err.kind != .None do return recover_err
	if recovered {
		mirror_destroy(store.mirror)
		store.mirror = nil
	}
	if store.mirror == nil {
		built, build_err := mirror_build(store, store.sqlite_mirror, true)
		if build_err.kind != .None {
			// Damage SQLite would refuse to write is not rewritten away.
			if build_err.kind == .Corrupt_Log do return build_err
			delete(store.mirror_reason)
			store.mirror_reason = strings.clone(build_err.message)
			build_kind := build_err.kind
			error_free(&build_err)
			if !exclusive(store, guarded) do return errf(.Locked, "database is locked")
			return store_sqlite_mirror_rewrite(store, build_kind == .Sql_Unsupported ? "unpatchable table" : "layout")
		}
		store.mirror = built
	}
	before_pages := store.mirror.pages_written
	before_bytes := store.mirror.bytes_written
	needs_full, apply_err := mirror_apply_commit(store, store.mirror, changes)
	// A damaged free list fails the commit, as SQLite's does: the rewrite of
	// the whole file it fell back to made a file SQLite refuses whole again.
	if store.mirror.damaged do return errf(.Corrupt_Log, "database disk image is malformed")
	store.mirror_pages_written += store.mirror.pages_written - before_pages
	store.mirror_bytes_written += store.mirror.bytes_written - before_bytes
	if apply_err.kind != .None do return apply_err
	if !exclusive(store, guarded) do return errf(.Locked, "database is locked")
	if needs_full {
		delete(store.mirror_reason)
		store.mirror_reason = strings.clone(store.mirror.fallback_reason)
		return store_sqlite_mirror_rewrite(store, store.mirror.fallback_reason)
	}
	before_pages = store.mirror.pages_written
	before_bytes = store.mirror.bytes_written
	// PRAGMA synchronous=OFF reaches the file too (A4.4, DE-16).
	store.mirror.sync_off = store.log.durability == .None
	// Part of a transaction over several databases, the journal names the
	// super-journal and stays until it goes (super_journal.odin).
	store.mirror.super = store.super_journal
	if len(store.super_journal) > 0 do store.super_entered = true
	commit_err := mirror_commit_pages(store.mirror)
	store.mirror_pages_written += store.mirror.pages_written - before_pages
	store.mirror_bytes_written += store.mirror.bytes_written - before_bytes
	return commit_err
}

// store_set_mirror_vfs writes the mirrored file through vfs from now on: a
// wrapper that breaks it, in the tests (D8). Nil is the operating system.
store_set_mirror_vfs :: proc(store: ^Store, vfs: ^Vfs) {
	if store == nil do return
	store.mirror_vfs = vfs
	if store.mirror != nil {
		// The file stays open through the operating system only (mirror_file).
		mirror_close_file(store.mirror)
		store.mirror.vfs = vfs
	}
}

// store_mirror_failed answers a commit the file could not take, for a store
// whose only durable copy is that file: the journal goes back into the file now,
// while the commit still holds it (unless the failure was the crash seam, after
// which nothing runs), and the layout is read again at the next commit.
store_mirror_failed :: proc(store: ^Store) {
	crashed := store.mirror != nil && store.mirror.crashed
	if !crashed {
		_, recover_err := sqlite_journal_recover_file(store.sqlite_mirror, store.mirror_vfs)
		error_drop(recover_err)
	}
	mirror_destroy(store.mirror)
	store.mirror = nil
	store.mirror_failed = true
}

// store_mirror_crash_before_header arms the crash seam: the next mirror commit
// writes its data pages and stops, leaving the journal behind, which is what a
// process that dies mid-commit leaves on disk. Tests use it to prove the journal
// restores the previous state.
store_mirror_crash_before_header :: proc(store: ^Store) {
	if store == nil || store.mirror == nil do return
	store.mirror.crash_before_header = true
}

// store_sqlite_mirror_rewrite writes the whole state to the mirrored file and
// reads the layout back, which is how a commit the page patcher cannot express
// is handled.
store_sqlite_mirror_rewrite :: proc(store: ^Store, cause: string) -> Error {
	if store == nil || len(store.sqlite_mirror) == 0 do return ERROR_NONE
	store.mirror_full_writes += 1
	named := len(cause) > 0 ? cause : "unnamed"
	// PRAGMA stats reads the causes from other connections (CON-3).
	sync.rw_mutex_lock(&store.mirror_kept_lock)
	if _, counted := store.mirror_rewrite_causes[named]; counted {
		store.mirror_rewrite_causes[named] += 1
	} else {
		store.mirror_rewrite_causes[strings.clone(named)] = 1
	}
	sync.rw_mutex_unlock(&store.mirror_kept_lock)
	mirror_destroy(store.mirror)
	store.mirror = nil
	image, _, _, image_err := sqlite_file_image(store)
	if image_err.kind != .None do return image_err
	defer delete(image)
	sqlite_image_continue_counter(store.sqlite_mirror, image)
	if len(store.super_journal) > 0 do store.super_entered = true
	if write_err := sqlite_file_write_journaled(store.sqlite_mirror, image, store.mirror_vfs, store.super_journal); write_err.kind != .None do return write_err
	// The file is written. A layout this writer cannot patch (a WITHOUT ROWID
	// table) only means the next commit rewrites it again; it is no failure of
	// this one, whose file is whole; the next rewrite keeps the catalog again.
	built, build_err := mirror_build(store, store.sqlite_mirror, true)
	if build_err.kind != .None {
		error_free(&build_err)
		store.mirror_bytes_written += u64(len(image))
		return ERROR_NONE
	}
	store.mirror = built
	store.mirror_bytes_written += u64(store.mirror.page_count * store.mirror.page_size)
	// The file now says what the rewrite wrote, so the catalog it is compared
	// against next time is this one: a table rebuilt from the model is the model
	// from here on, and a table kept verbatim keeps its text (D27).
	refreshed, refreshed_err := sqlite_file_open(store.sqlite_mirror)
	if refreshed_err.kind == .None {
		store_mirror_keep(store, &refreshed)
		sqlite_file_destroy(&refreshed)
	} else {
		error_free(&refreshed_err)
	}
	return ERROR_NONE
}

// store_log_bytes reports the bytes the log currently occupies, counting the
// full earlier segments. An in-memory log reports its buffer.
store_log_bytes :: proc(store: ^Store) -> u64 {
	if store == nil do return 0
	sync.shared_lock(&store.mutex)
	defer sync.shared_unlock(&store.mutex)
	if store.log.memory_mode do return u64(len(store.log.memory))
	if !store.persistent do return 0
	total := u64(max(store.log.size, 0))
	// A segment closes once it is full, so each earlier one is about this size.
	if store.log.segment > 0 do total += u64(store.log.segment) * u64(log_segment_max(&store.log))
	return total
}

// store_background_compact_step compacts the log when it is past the threshold
// and reports whether it did. The worker runs it periodically; tests call it
// directly to keep timing out of the assertions.
store_background_compact_step :: proc(store: ^Store) -> bool {
	if store == nil || store.compact_bytes == 0 do return false
	if !store.persistent || store.vfs != nil || store.log.memory_mode do return false
	before := store_log_bytes(store)
	if before < store.compact_bytes do return false
	if store.compact_floor > 0 && before < store.compact_floor * 2 do return false
	if compact_err := store_compact(store); compact_err.kind != .None {
		store_note_error(store, compact_err)
		return false
	}
	store.compact_floor = store_log_bytes(store)
	store.compact_count += 1
	return true
}

@(private)
store_compact_worker :: proc(data: rawptr) {
	// The engine's context, as every thread of it has (A6): the counted heap
	// and the ballast an allocation the system refuses is answered from. A
	// plain default context missed both (AUDIT-14 C-6).
	context = oom_context()
	store := (^Store)(data)
	// The log, the tables and the paths were allocated with the store's
	// allocator; a thread's default context is not that allocator. A custom
	// allocator handed to a store with background compaction must therefore be
	// safe to use from another thread.
	context.allocator = store.alloc
	for {
		if sync.atomic_load(&store.compact_stop) do break
		time.sleep(BACKGROUND_COMPACT_INTERVAL_MS * time.Millisecond)
		if sync.atomic_load(&store.compact_stop) do break
		_ = store_background_compact_step(store)
	}
}

// store_start_background_compaction turns the worker on. It returns false when
// the database cannot compact (in memory, a virtual file system, or already
// running), so a caller can fall back to compacting explicitly.
store_start_background_compaction :: proc(store: ^Store, bytes: u64) -> bool {
	if store == nil || bytes == 0 do return false
	if !store.persistent || store.vfs != nil || store.log.memory_mode do return false
	if store.compact_thread != nil do return false
	store.compact_bytes = bytes
	sync.atomic_store(&store.compact_stop, false)
	started := thread.create_and_start_with_data(store, store_compact_worker, name = "miraidb-compact")
	if started == nil do return false
	store.compact_thread = started
	return true
}

// store_stop_background_compaction asks the worker to leave and waits for it, so
// nothing touches the log while it is being closed.
store_stop_background_compaction :: proc(store: ^Store) {
	if store == nil || store.compact_thread == nil do return
	sync.atomic_store(&store.compact_stop, true)
	thread.destroy(store.compact_thread)
	store.compact_thread = nil
}

// store_table returns a table by name. Callers must hold the store lock.
store_table :: proc(store: ^Store, name: string) -> (^Table, Error) {
	if table, ok := store.tables[name]; ok {
		return table, ERROR_NONE
	}
	return nil, errf(.Table_Not_Found, "table %s does not exist", name)
}

store_table_names :: proc(store: ^Store, alloc: mem.Allocator) -> []string {
	names := make([dynamic]string, 0, len(store.tables), alloc)
	for name in store.tables {
		append(&names, name)
	}
	names_sorted := names[:]
	slice_sort_strings(names_sorted)
	return names_sorted
}

// --- Cancellation ----------------------------------------------------------

// store_cancel stops every statement on the store at its next row (the
// server's statement timeout); one connection's interrupt is session_cancel.
// A cancellation is asked for by one thread (a watchdog, an embedder's signal
// handler) and obeyed by the thread inside the statement, so the flag is atomic
// and needs no lock the row loop would have to take.
store_cancel :: proc(store: ^Store) {
	sync.atomic_store(&store.cancelled, true)
}

store_clear_cancel :: proc(store: ^Store) {
	sync.atomic_store(&store.cancelled, false)
}

// --- Identity --------------------------------------------------------------

// store_set_identity sets who the calls with no connection run as: the store's
// own session (Store.default_session). A connection sets its own
// (session_set_identity).
store_set_identity :: proc(store: ^Store, identity: Identity) {
	session_set_identity(&store.default_session, identity)
}

store_identity :: proc(store: ^Store) -> Identity {
	return session_identity(&store.default_session)
}

// --- Replay ----------------------------------------------------------------

// Replay_Ctx carries the store and the first failure through the record visitor.
@(private)
Replay_Ctx :: struct {
	store: ^Store,
	err:   Error,
}

@(private)
replay_visit :: proc(ctx: rawptr, record: Log_Record) -> bool {
	replay := cast(^Replay_Ctx)ctx
	// A snapshot already covers everything at or below its base sequence.
	if record.seq <= replay.store.commit_seq do return true
	if err := store_apply_payload(replay.store, record.payload, record.seq); err.kind != .None {
		replay.err = error_wrap(err, .Corrupt_Log, "commit %d cannot be replayed: %s", record.seq, err.message)
		return false
	}
	replay.store.commit_seq = record.seq
	return true
}

// store_replay applies the commits the snapshot does not cover. It walks the log
// record by record: the buffer holds the largest commit it meets, not the whole
// file, so opening a database with a long history costs the largest record
// instead of the history.
store_replay :: proc(store: ^Store) -> Error {
	stats: Log_Stream_Stats
	ctx := Replay_Ctx{store = store}
	valid_len, last_path, read_err := log_stream_segments(
		store.path,
		store.commit_seq,
		store.vfs,
		&ctx,
		replay_visit,
		&stats,
		store.repair_log,
	)
	defer if len(last_path) > 0 do delete(last_path)
	if read_err.kind != .None do return read_err
	if ctx.err.kind != .None do return ctx.err
	store.replay_records = stats.records
	store.replay_buffer_bytes = stats.buffer_bytes
	// Drop a torn tail so the next append starts on a clean record boundary. A
	// reader never truncates: the log belongs to the writer.
	if len(last_path) > 0 && store.log.file != nil && !store.read_only {
		if log_file_size(store.log.file) != valid_len {
			store.log_cut_bytes = log_file_size(store.log.file) - valid_len
			if trunc_err := log_truncate(last_path, valid_len, store.vfs); trunc_err.kind != .None {
				return trunc_err
			}
			if _, seek_err := log_file_seek_end(store.log.file); seek_err.kind != .None {
				return error_wrap(seek_err, .Io, "cannot seek to the end of the log: %v", seek_err.message)
			}
			// The next append, and the undo of one that fails, start here: the
			// size still counted the cut tail, so a failed commit's undo kept it
			// whole and the next open replayed it (AUDIT-16 DUR-2).
			store.log.size = valid_len
		}
	}
	// The pages were rebuilt from the log, so they may now claim the sequence the
	// replay reached. Until this flush the header names a sequence no page
	// supports, which a later open would notice and rebuild.
	if !store.read_only {
		if flush_err := store_flush_pages(store, store.commit_seq); flush_err.kind != .None {
			return flush_err
		}
	}
	return ERROR_NONE
}

// --- Paged tables ----------------------------------------------------------

// store_paged_file_name turns a table name into a file name. Letters, digits and
// .-_ survive; every other byte becomes %XX, so a quoted identifier cannot name a
// path outside the directory.
store_paged_file_name :: proc(name: string, alloc: mem.Allocator = context.allocator) -> string {
	builder: strings.Builder
	strings.builder_init(&builder, alloc)
	for i in 0 ..< len(name) {
		c := name[i]
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '-', '_':
			strings.write_byte(&builder, c)
		case:
			fmt.sbprintf(&builder, "%%%02x", c)
		}
	}
	return strings.to_string(builder)
}

store_table_page_path :: proc(store: ^Store, name: string) -> string {
	file := store_paged_file_name(name)
	defer delete(file)
	return fmt.aprintf("%s/tables/%s", store.path, file)
}

store_table_index_dir :: proc(store: ^Store, name: string) -> string {
	file := store_paged_file_name(name)
	defer delete(file)
	return fmt.aprintf("%s/indexes/%s", store.path, file)
}

store_remove_page_file :: proc(store: ^Store, name: string) {
	path := store_table_page_path(store, name)
	defer delete(path)
	system := log_vfs_or_os(store.vfs)
	_ = system.ops.remove(system, path)
}

// store_table_new creates the table object for a .Create_Table op. With paging
// on, a user table gets a page file; internal tables stay in memory because the
// engine scans them whole (the full-text shadow tables, the catalogs) and paging
// them would add I/O without removing a scan.
store_table_new :: proc(store: ^Store, schema_in: Table_Schema) -> (^Table, Error) {
	schema := schema_in
	table, table_err := table_create(&schema)
	if table_err.kind != .None do return nil, table_err
	if !store.paged_tables do return table, ERROR_NONE
	if !store.persistent {
		table_destroy(table)
		return nil, errf(.Invalid_Argument, "paged tables need a persistent store")
	}
	if engine_table(table.schema.name) do return table, ERROR_NONE
	path := store_table_page_path(store, table.schema.name)
	defer delete(path)
	rows, rows_err := page_rows_create(store.vfs, path, store.page_frames)
	if rows_err.kind != .None {
		table_destroy(table)
		return nil, rows_err
	}
	table.paged = rows
	store.has_paged = true
	// Each index gets its own page file next to the table's, and the keys stop
	// living in the table arena. A store without a directory (a memory VFS) still
	// gets files, they just share one flat name space.
	index_dir := store_table_index_dir(store, table.schema.name)
	table.index_dir = index_dir
	table.index_vfs = store.vfs
	table.index_frames = store.page_frames
	table.page_log = &store.log
	rows.file.log = &store.log
	if store.vfs == nil {
		if mkdir_err := os.make_directory_all(index_dir); mkdir_err != nil {
			table_destroy(table)
			return nil, errf(.Io, "cannot create %s: %v", index_dir, mkdir_err)
		}
	}
	for _, i in table.indexes {
		if attach_err := table_index_attach_pages(table, i); attach_err.kind != .None {
			table_destroy(table)
			return nil, attach_err
		}
	}
	return table, ERROR_NONE
}

// store_discard_pages throws away the page and index files and recreates their
// directories. They are a cache over the log, so a file that does not match the
// log is dropped and rebuilt by the replay.
@(private)
store_discard_pages :: proc(store: ^Store) -> Error {
	if !store.paged_tables || store.vfs != nil do return ERROR_NONE
	dirs := [?]string{"/tables", "/indexes"}
	for suffix in dirs {
		dir := strings.concatenate({store.path, suffix})
		defer delete(dir)
		if remove_err := remove_tree(dir); remove_err != nil && os.exists(dir) {
			return errf(.Io, "cannot clear %s: %v", dir, remove_err)
		}
		if mkdir_err := os.make_directory_all(dir); mkdir_err != nil {
			return errf(.Io, "cannot create %s: %v", dir, mkdir_err)
		}
	}
	return ERROR_NONE
}

// store_open_trusted opens a paged database from its page files. It reports true
// only when the catalog validates, its sequence is the one the log ends at, and
// every table and index file carries that same sequence; anything else reports
// false with no error and the caller replays.
//
// The log index is what makes the test cheap: it names the last record without
// reading the log, so comparing three numbers decides whether the pages are the
// whole state.
@(private)
store_open_trusted :: proc(store: ^Store) -> (ok: bool, err: Error) {
	seq, entries, valid := catalog_read(store)
	if !valid do return false, ERROR_NONE
	defer catalog_entries_destroy(entries)
	// The catalog is current only if the log ends with its commit: any record
	// after it is a commit the pages may not hold, and the replay applies it.
	if seq == 0 || !log_ends_at(store.path, seq) do return false, ERROR_NONE
	last := seq
	opened := make([dynamic]^Table, 0, len(entries))
	defer {
		if !ok {
			for table in opened do table_destroy(table)
		}
		delete(opened)
	}
	for &entry in entries {
		table, open_err := store_table_open_paged(store, &entry, seq)
		if open_err.kind != .None {
			// A missing, stale or unreadable file is not an error: the log can
			// rebuild it.
			return false, ERROR_NONE
		}
		append(&opened, table)
	}
	for table in opened {
		store.tables[table.schema.name] = table
		store.next_table_id += 1
		table.schema.table_id = store.next_table_id
		store.has_paged = true
	}
	store.commit_seq = last
	store.apply_seq = last
	store.replays_skipped += 1
	return true, ERROR_NONE
}

// store_table_open_paged builds one table of a trusted open: the schema comes
// from the catalog, the rows and the index keys from the files the last commit
// flushed. Every file has to name `seq`, because that is the promise the catalog
// makes.
@(private)
store_table_open_paged :: proc(store: ^Store, entry: ^Catalog_Entry, seq: u64) -> (^Table, Error) {
	schema := entry.schema
	table, table_err := table_create(&schema)
	if table_err.kind != .None do return nil, table_err
	// A table the engine keeps for itself comes whole from the catalog.
	if entry.inline {
		for row in entry.rows {
			if insert_err := table_insert(table, row.id, row.values); insert_err.kind != .None {
				table_destroy(table)
				return nil, insert_err
			}
		}
		table.next_row_id = entry.next_row_id
		table.next_sequence = entry.next_sequence
		table.next_int_key = entry.next_int_key
		table.apply_seq = seq
		return table, ERROR_NONE
	}
	if engine_table(table.schema.name) {
		table_destroy(table)
		return nil, errf(.Corrupt_Log, "the catalog names the system table %s", entry.schema.name)
	}
	path := store_table_page_path(store, table.schema.name)
	defer delete(path)
	rows, rows_err := page_rows_open(store.vfs, path, store.page_frames)
	if rows_err.kind != .None {
		table_destroy(table)
		return nil, rows_err
	}
	if rows.file.applied_seq != seq {
		page_rows_close(rows)
		table_destroy(table)
		return nil, errf(.Io, "page file %s is at sequence %d, not %d", path, rows.file.applied_seq, seq)
	}
	table.paged = rows
	table.index_dir = store_table_index_dir(store, table.schema.name)
	table.index_vfs = store.vfs
	table.index_frames = store.page_frames
	table.page_log = &store.log
	rows.file.log = &store.log
	for _, i in table.indexes {
		if attach_err := table_index_open_pages(table, i); attach_err.kind != .None {
			table_destroy(table)
			return nil, attach_err
		}
		if page_seq, paged := table_index_applied_seq(table, i); paged && page_seq != seq {
			table_destroy(table)
			return nil, errf(.Io, "index %s is at sequence %d, not %d", table_index_schema(table, i).name, page_seq, seq)
		}
	}
	table.next_row_id = entry.next_row_id
	table.next_sequence = entry.next_sequence
	table.next_int_key = entry.next_int_key
	table.apply_seq = seq
	return table, ERROR_NONE
}

// store_flush_pages writes every dirty page and its header at `seq`. The log is
// already durable when the commit path calls it, so a header that names a
// sequence never promises a change the log does not have.
store_flush_pages :: proc(store: ^Store, seq: u64) -> Error {
	if !store.has_paged do return ERROR_NONE
	for _, table in store.tables {
		if table.paged == nil do continue
		if flush_err := page_rows_flush(table.paged, seq); flush_err.kind != .None {
			return flush_err
		}
		for &index in table.indexes {
			if flush_err := index_flush(&index, seq); flush_err.kind != .None {
				return flush_err
			}
		}
	}
	// The catalog names the sequence the pages now carry, so the next open can
	// read the schemas instead of replaying to find them. It is a cache: a failed
	// write costs a replay, never the commit.
	if catalog_err := catalog_write(store, seq); catalog_err.kind != .None {
		store_note_error(store, catalog_err)
	}
	return ERROR_NONE
}

// store_apply_payload decodes and applies one commit record. It is used both by
// replay and by the commit path (the latter already holds the write lock).
// store_apply_payload applies one commit record of the log. With `changes`,
// it also lists what the record changed as the commit published it: the
// changes in their order, each update's and delete's old row read from the
// table it applies to (a follower replaying another store's log sees the
// commits as their store did, D14). The caller frees it (commit_changes_free).
store_apply_payload :: proc(store: ^Store, payload: []u8, seq: u64, changes: ^Commit_Changes = nil) -> Error {
	store.apply_seq = seq
	r: Byte_Reader
	br_init(&r, payload)
	count := int(br_read_u32(&r))
	if r.bad do return errf(.Corrupt_Log, "commit payload is truncated")
	listed: [dynamic]Store_Op
	olds: [dynamic][]Value
	list_alloc := context.allocator
	if changes != nil {
		changes^ = commit_changes_make(nil, nil)
		changes.seq = seq
		if changes.copied.arena == nil do return errf(.Out_Of_Memory, "cannot list the changes of commit %d", seq)
		list_alloc = arena_allocator_guarded(changes.copied.arena)
		listed = make([dynamic]Store_Op, 0, count, list_alloc)
		olds = make([dynamic][]Value, 0, count, list_alloc)
	}
	defer if changes != nil && changes.copied.arena != nil {
		changes.ops = listed[:]
		changes.copied.ops = listed[:]
		changes.old = olds[:]
		changes.temp = make([]bool, len(listed), list_alloc)
	}
	// An operation is decoded into a scratch arena: applying it copies what the
	// store keeps (the table's schema, the row's values), so the arena is reset
	// after each one and a snapshot of the whole state costs one operation.
	scratch: virtual.Arena
	if arena_err := virtual.arena_init_growing(&scratch); arena_err != .None {
		return errf(.Out_Of_Memory, "cannot create the replay arena: %v", arena_err)
	}
	defer virtual.arena_destroy(&scratch)
	for _ in 0 ..< count {
		op, op_err := store_op_decode(&r, arena_allocator_guarded(&scratch))
		if op_err.kind != .None do return op_err
		old: []Value
		apply_err := store_apply(store, op, nil, changes != nil ? &old : nil, list_alloc)
		if changes != nil {
			append(&listed, store_op_clone(op, list_alloc))
			append(&olds, old)
		}
		virtual.arena_free_all(&scratch)
		if apply_err.kind != .None {
			clear(&store.traded)
			return apply_err
		}
	}
	// Rows that traded unique keys in the commit (table_update).
	if settle_err := store_trades_settled(store); settle_err.kind != .None do return settle_err
	if r.bad do return errf(.Corrupt_Log, "commit payload is truncated")
	return ERROR_NONE
}

// Store_Traded names a row of a table whose unique key a commit's update took.
Store_Traded :: struct {
	table: ^Table,
	id:    Row_Id,
}

// store_trades_settled ends the apply of a commit: a row whose key an update
// took and that no update of the commit gave a key of its own again would be
// left out of that index, so it is the unique violation the commit is.
store_trades_settled :: proc(store: ^Store) -> Error {
	if len(store.traded) == 0 do return ERROR_NONE
	for key, taken in store.traded {
		for i in 0 ..< len(key.table.indexes) {
			if i < 64 && i in taken {
				clear(&store.traded)
				return unique_violation(key.table, i)
			}
		}
	}
	clear(&store.traded)
	return ERROR_NONE
}

// store_table_writable returns the table a commit is about to change. When a
// read transaction holds it the commit takes a copy (table_cow_clone) and puts
// the copy in the map, so the readers keep the table they opened with. The copy
// costs the rows of the table this commit writes, and only while a reader is
// open; a commit nobody is reading pays nothing.
@(private)
store_table_writable :: proc(store: ^Store, name: string) -> (^Table, Error) {
	table, table_err := store_table(store, name)
	if table_err.kind != .None do return nil, table_err
	table.apply_seq = store.apply_seq
	if sync.atomic_load(&table.refs) == 1 do return table, ERROR_NONE
	clone := table_cow_clone(table)
	if clone == nil do return table, ERROR_NONE
	// The copy stamps the versions this commit supersedes: without the commit's
	// sequence it stamped them 0, a value no AS OF could see replaced and no
	// prune could drop (D3).
	clone.apply_seq = store.apply_seq
	// Every value the copy holds now is the readers' too, until they are gone.
	clone.shared_before = store.apply_seq
	// The map key lives in the old table's arena, so the entry is replaced by the
	// clone's own key.
	map_erase(&store.tables, name)
	table_release(table)
	store.tables[clone.schema.name] = clone
	return clone, ERROR_NONE
}

// Apply_Cache keeps the table the last row op of a commit wrote: the rows of
// one table follow each other, and each found it by its name (R2).
Apply_Cache :: struct {
	name:  string,
	table: ^Table,
}

// store_row_table is the writable table a row op names, from the cache when
// the op before it wrote the same one.
@(private)
store_row_table :: proc(store: ^Store, name: string, cache: ^Apply_Cache) -> (^Table, Error) {
	if cache != nil && cache.table != nil && cache.name == name do return cache.table, ERROR_NONE
	table, err := store_table_writable(store, name)
	if cache != nil && err.kind == .None do cache^ = Apply_Cache{name = name, table = table}
	return table, err
}

// store_apply applies one change. With `old`, an update or a delete hands back
// there the row it replaced or removed, in `old_alloc` (Commit_Changes.old).
store_apply :: proc(store: ^Store, op: Store_Op, cache: ^Apply_Cache = nil, old: ^[]Value = nil, old_alloc := context.allocator) -> Error {
	if store_op_changes_catalog(op) do store_catalog_changed(store)
	// The permission catalog changed: what grants_active cached is not known.
	if op.name == GRANT_TABLE do sync.atomic_store(&store.grants_state, 0)
	// Any other op may create, replace or drop a table: the cache forgets.
	if cache != nil && op.kind != .Insert && op.kind != .Update && op.kind != .Delete do cache^ = {}
	switch op.kind {
	case .Create_Table:
		if _, exists := store.tables[op.name]; exists {
			return errf(.Table_Exists, "table %s already exists", op.name)
		}
		schema := op.schema
		table, table_err := store_table_new(store, schema)
		if table_err.kind != .None do return table_err
		// The table arena owns its schema name; keying by it keeps the map entry
		// valid as long as the table exists.
		store.tables[table.schema.name] = table
		store.next_table_id += 1
		table.schema.table_id = store.next_table_id
		return ERROR_NONE
	case .Alter_Table:
		existing, exists := store.tables[op.name]
		if !exists do return errf(.Table_Not_Found, "table %s does not exist", op.name)
		if existing.paged != nil {
			return errf(.Sql_Unsupported, "alter a table that uses the page store")
		}
		schema := op.schema
		replacement, table_err := table_create(&schema)
		if table_err.kind != .None do return table_err
		// Each row is converted into a scratch arena and copied in by the insert;
		// converted texts in the heap were never freed.
		scratch: virtual.Arena
		if arena_err := virtual.arena_init_growing(&scratch); arena_err != .None {
			table_destroy(replacement)
			return errf(.Out_Of_Memory, "cannot convert the rows of %s", op.name)
		}
		defer virtual.arena_destroy(&scratch)
		row_rows := rows_iter(&existing.rows)
		for row in rows_next(&row_rows) {
			// A tombstone is for the readers of the table being replaced.
			if row.deleted_seq != 0 do continue
			id := row.id
			values, convert_err := alter_row_values(&existing.schema, op.schema, row.values, arena_allocator_guarded(&scratch))
			if convert_err.kind != .None {
				table_destroy(replacement)
				return convert_err
			}
			if insert_err := table_insert(replacement, id, values); insert_err.kind != .None {
				table_destroy(replacement)
				return insert_err
			}
			virtual.arena_free_all(&scratch)
		}
		replacement.next_row_id = existing.next_row_id
		replacement.next_sequence = existing.next_sequence
		replacement.schema.table_id = existing.schema.table_id
		map_erase(&store.tables, op.name)
		table_release(existing)
		store.tables[replacement.schema.name] = replacement
		return ERROR_NONE
	case .Drop_Table:
		if table, ok := store.tables[op.name]; ok {
			// Remove the map entry before destroying the table: the stored key
			// lives in the table's arena.
			map_erase(&store.tables, op.name)
			// The planner must not keep the shape of a table that is gone.
			stats_forget(store, op.name)
			paged := table.paged != nil
			if paged {
				system := log_vfs_or_os(store.vfs)
				for &index in table.indexes {
					if path, paged_index := index_file_path(&index); paged_index {
						_ = system.ops.remove(system, path)
					}
				}
			}
			table_release(table)
			if paged do store_remove_page_file(store, op.name)
		}
		return ERROR_NONE
	case .Insert:
		table, table_err := store_row_table(store, op.name, cache)
		if table_err.kind != .None do return table_err
		if insert_err := table_insert(table, op.row_id, op.values, store.apply_validated); insert_err.kind != .None {
			return insert_err
		}
		table.next_row_id = max(table.next_row_id, u64(op.row_id) + 1)
		// A counter written through sqlite_sequence (sqlite_sequence.odin).
		if op.name == SEQUENCE_TABLE do store_apply_sequence(store, op.values)
		return ERROR_NONE
	case .Update:
		table, table_err := store_row_table(store, op.name, cache)
		if table_err.kind != .None do return table_err
		update_err := table_update(table, op.row_id, op.values, old, old_alloc, &store.traded)
		if update_err.kind == .None && op.name == SEQUENCE_TABLE do store_apply_sequence(store, op.values)
		return update_err
	case .Delete:
		table, table_err := store_row_table(store, op.name, cache)
		if table_err.kind != .None do return table_err
		table_delete(table, op.row_id, old, old_alloc)
		return ERROR_NONE
	case .Truncate:
		table, table_err := store_table_writable(store, op.name)
		if table_err.kind != .None do return table_err
		table_truncate(table)
		return ERROR_NONE
	case .Create_Index:
		table, table_err := store_table_writable(store, op.name)
		if table_err.kind != .None do return table_err
		return table_add_index(table, op.index)
	case .Drop_Index:
		table, table_err := store_table_writable(store, op.name)
		if table_err.kind != .None do return table_err
		return table_drop_index(table, op.index.name)
	}
	return errf(.Corrupt_Log, "unknown operation %d", u8(op.kind))
}

// --- Operation serialization ----------------------------------------------

store_op_encode :: proc(w: ^Byte_Writer, op: Store_Op) {
	bw_write_u8(w, u8(op.kind))
	bw_write_string(w, op.name)
	switch op.kind {
	case .Create_Table, .Alter_Table:
		schema := op.schema
		schema_encode(w, &schema)
	case .Create_Index:
		index := op.index
		index_encode(w, &index)
	case .Drop_Index:
		bw_write_string(w, op.index.name)
	case .Insert, .Update:
		bw_write_u64(w, u64(op.row_id))
		bw_write_u32(w, u32(len(op.values)))
		for value in op.values {
			value_encode(w, value)
		}
	case .Delete:
		bw_write_u64(w, u64(op.row_id))
	case .Truncate, .Drop_Table:
	}
}

store_op_decode :: proc(r: ^Byte_Reader, alloc: mem.Allocator) -> (Store_Op, Error) {
	op: Store_Op
	op.kind = Store_Op_Kind(br_read_u8(r))
	op.name = br_read_string(r, alloc)
	if r.bad do return op, errf(.Corrupt_Log, "truncated operation")
	#partial switch op.kind {
	case .Create_Table, .Alter_Table:
		op.schema = schema_decode(r, alloc)
	case .Create_Index:
		op.index = index_decode(r, alloc)
	case .Drop_Index:
		op.index.name = br_read_string(r, alloc)
	case .Insert, .Update:
		op.row_id = Row_Id(br_read_u64(r))
		count := int(br_read_u32(r))
		if r.bad || count < 0 || count > br_remaining(r) {
			return op, errf(.Corrupt_Log, "truncated row")
		}
		values := make([]Value, count, alloc)
		for i in 0 ..< count {
			values[i] = value_decode(r, alloc)
		}
		op.values = values
	case .Delete:
		op.row_id = Row_Id(br_read_u64(r))
	case .Truncate, .Drop_Table:
	case:
		return op, errf(.Corrupt_Log, "unknown operation %d", u8(op.kind))
	}
	if r.bad do return op, errf(.Corrupt_Log, "truncated operation")
	return op, ERROR_NONE
}

// store_vacuum_into writes a standalone compacted log at path: one snapshot
// record holds the whole state, so the copy replays in one step. It works for
// in-memory databases too, which is how they escape to a file.
store_vacuum_into :: proc(store: ^Store, path: string) -> Error {
	if len(path) == 0 do return errf(.Invalid_Argument, "VACUUM INTO needs a file path")
	log_path := strings.concatenate({path, "/log"}, context.temp_allocator)
	if store.vfs == nil {
		if os.exists(path) do return errf(.Io, "%s already exists", path)
	} else if log_file_exists(store.vfs, log_path) {
		return errf(.Io, "%s already exists", path)
	}
	// The copy is written under a name of its own and renamed to `path` once
	// its log is synced, as SQLite writes it: a copy that failed or a crash
	// halfway left a database at `path` holding part of the state, or none,
	// that the next VACUUM INTO refused as existing (DUR-14). A staging copy a
	// crash left behind goes first.
	staging := strings.concatenate({path, ".partial"}, context.temp_allocator)
	staging_log := strings.concatenate({staging, "/log"}, context.temp_allocator)
	fs := log_vfs_or_os(store.vfs)
	if store.vfs == nil {
		if remove_err := remove_tree(staging); remove_err != nil && os.exists(staging) {
			return errf(.Io, "cannot clear %s: %v", staging, remove_err)
		}
		// A database is a directory holding the log, so the copy needs one too.
		if mkdir_err := os.make_directory_all(staging); mkdir_err != nil {
			return errf(.Io, "cannot create %s: %v", staging, mkdir_err)
		}
	} else if log_file_exists(store.vfs, staging_log) {
		if remove_err := fs.ops.remove(fs, staging_log); remove_err.kind != .None do return remove_err
	}
	abandon :: proc(store: ^Store, fs: ^Vfs, staging, staging_log: string) {
		if store.vfs == nil {
			_ = remove_tree(staging)
		} else if log_file_exists(store.vfs, staging_log) {
			error_drop(fs.ops.remove(fs, staging_log))
		}
	}
	{
		sync.lock(&store.mutex)
		defer sync.unlock(&store.mutex)
		payload := store_state_payload(store)
		defer delete(payload)
		base := store.commit_seq == 0 ? u64(0) : store.commit_seq - 1
		if write_err := log_write_snapshot(staging_log, base, store.commit_seq, payload, store.vfs); write_err.kind != .None {
			abandon(store, fs, staging, staging_log)
			return write_err
		}
	}
	// The copy goes into place whole: on the OS its staging directory is
	// renamed; a VFS has no directories, so its log is.
	rename_err: Error
	if store.vfs == nil {
		if sync_err := fs.ops.sync_dir(fs, staging); sync_err.kind != .None {
			abandon(store, fs, staging, staging_log)
			return sync_err
		}
		rename_err = fs.ops.rename(fs, staging, path)
	} else {
		rename_err = fs.ops.rename(fs, staging_log, log_path)
	}
	if rename_err.kind != .None {
		abandon(store, fs, staging, staging_log)
		return rename_err
	}
	parent := path
	for i := len(parent) - 1; i >= 0; i -= 1 {
		if parent[i] == '/' || parent[i] == '\\' {
			parent = parent[:i]
			break
		}
		if i == 0 do parent = ""
	}
	return fs.ops.sync_dir(fs, parent)
}

// store_compact writes a snapshot and rewrites the log as one record holding the
// whole state. Startup becomes O(state) instead of O(history) and the file
// shrinks. The snapshot makes the checkpoint reusable for the next rounds.
// waiter, when given, is the session whose writer_wait bounds the wait for an
// open write transaction (VACUUM); without one the compaction waits as long as
// it takes.
store_compact :: proc(store: ^Store, waiter: ^Session = nil) -> Error {
	if store.read_only {
		return errf(.Transaction_Read_Only, "a read-only database cannot be compacted")
	}
	if store.log.memory_mode {
		return errf(.Invalid_Argument, "an in-memory log has nothing to compact")
	}
	if !store.persistent {
		return errf(.Invalid_Argument, "an in-memory database has nothing to compact")
	}
	// The log is the writer's: a compaction waits for an open write
	// transaction, which no longer holds the store's lock (AUDIT-14 C-3).
	if !tx_writer_take(store, waiter) do return errf(.Locked, "database is locked")
	defer sync.mutex_unlock(&store.writer)
	sync.lock(&store.mutex)
	defer sync.unlock(&store.mutex)
	// A log whose sync failed stays refused until the database is reopened: a
	// compaction would open a fresh one and forget it (AUDIT-14 D-10).
	if store.log.sync_failed {
		return errf(.Io, "the database must be reopened: a sync of its log failed")
	}
	payload := store_state_payload(store)
	defer delete(payload)
	// Compaction replaces the log file, so it needs the reader byte exclusively:
	// a reader replaying that file must not have it open while it is rewritten.
	// A virtual file system has no directory lock and no other process reading.
	locks := store.vfs == nil
	if locks && !db_lock_rewriting(&store.lock, true) {
		return errf(.Locked, "database %s has a reader open; compacting waits", store.path)
	}
	defer if locks do db_lock_rewriting(&store.lock, false)
	// Publish the snapshot before touching the log: if the log swap fails, the
	// old log still holds every record and replay ignores the extra snapshot.
	if snapshot_err := store_write_snapshot_payload(store, payload); snapshot_err.kind != .None {
		return snapshot_err
	}
	log_path := store_log_path(store.path)
	defer delete(log_path)
	temp_path := strings.concatenate({store.path, "/log.tmp"})
	defer delete(temp_path)
	base := store.commit_seq == 0 ? u64(0) : store.commit_seq - 1
	durability := store.log.durability
	fs := log_vfs_or_os(store.vfs)
	// The new log is whole and durable before any old segment goes: a failure
	// up to here leaves the live log as it was (D8).
	if write_err := log_write_snapshot(temp_path, base, store.commit_seq, payload, store.vfs); write_err.kind != .None {
		error_drop(fs.ops.remove(fs, temp_path))
		return write_err
	}
	// The live handle must be closed before replacing the file: Windows cannot
	// rename over an open file.
	error_drop(log_close(&store.log))
	// The later segments and every sidecar go, the last one first; segment 0 is
	// replaced below. Removed from the first up, a crash left a hole after
	// segment 0, the open stopped there, and the commits after it went behind a
	// gap the next replay cut (AUDIT-16 DUR-1). From the last down, a crash
	// leaves a run of segments the snapshot already holds, and replay accepts
	// the jump to the first commit after it.
	last_segment := log_last_segment_index(store.path, store.vfs)
	for index := last_segment; index >= 1; index -= 1 {
		segment := log_segment_path(store.path, index)
		error_drop(fs.ops.remove(fs, segment))
		index_path := log_index_path(segment)
		if log_file_exists(store.vfs, index_path) do error_drop(fs.ops.remove(fs, index_path))
		delete(segment)
		delete(index_path)
	}
	if rename_err := fs.ops.rename(fs, temp_path, log_path); rename_err.kind != .None {
		reopen_after_failure(store, durability)
		return error_wrap(rename_err, .Io, "cannot replace the log with the snapshot: %s", rename_err.message)
	}
	// The commits after this go to the new log: its name must be on disk
	// before the first of them is confirmed (AUDIT-14 D-4).
	if durability != .None {
		if dir_err := fs.ops.sync_dir(fs, store.path); dir_err.kind != .None {
			reopen_after_failure(store, durability)
			return error_wrap(dir_err, .Io, "cannot sync the directory of the compacted log: %s", dir_err.message)
		}
	}
	// The rewrite invalidated every offset in the sidecar; log_open rebuilds it.
	index_path := strings.concatenate({log_path, ".index"})
	if log_file_exists(store.vfs, index_path) do error_drop(fs.ops.remove(fs, index_path))
	delete(index_path)
	reopened, open_err := log_open(store.path, false, durability, store.log.checksum, store.vfs)
	if open_err.kind != .None {
		error_drop(log_close(&reopened))
		// The log stays closed, and its commits are refused until it reopens.
		store.log.directory = store.path
		return open_err
	}
	store.log = reopened
	store.log.segment_max = store.log_segment_bytes
	// The rewritten log starts with the same payload the snapshot file holds, so
	// the standalone copy is now redundant. Keeping it doubles the size of a
	// compacted database; a failed remove only leaves the old file behind and
	// startup still uses it.
	snapshot_path := store_snapshot_path(store.path)
	defer delete(snapshot_path)
	if log_file_exists(store.vfs, snapshot_path) do error_drop(fs.ops.remove(fs, snapshot_path))
	return ERROR_NONE
}

// store_memory sums the accounting of every table, including the internal
// `_` tables, for database-level reporting.
store_memory :: proc(store: ^Store) -> Table_Memory {
	sync.shared_lock(&store.mutex)
	defer sync.shared_unlock(&store.mutex)
	total: Table_Memory
	for _, table in store.tables {
		one := table_memory(table)
		total.rows += one.rows
		total.row_bytes += one.row_bytes
		total.index_entries += one.index_entries
		total.index_bytes += one.index_bytes
	}
	return total
}

// store_table_memory reports the storage one table uses, for diagnostics.
store_table_memory :: proc(store: ^Store, name: string) -> (Table_Memory, Error) {
	sync.shared_lock(&store.mutex)
	defer sync.shared_unlock(&store.mutex)
	table, table_err := store_table(store, name)
	if table_err.kind != .None do return {}, table_err
	return table_memory(table), ERROR_NONE
}

@(private)
reopen_after_failure :: proc(store: ^Store, durability: Durability) {
	reopened, open_err := log_open(store.path, false, durability, store.log.checksum, store.vfs)
	if open_err.kind == .None {
		store.log = reopened
		store.log.segment_max = store.log_segment_bytes
	} else {
		error_drop(log_close(&reopened))
		error_free(&open_err)
		// The log stays closed, and its commits are refused until it reopens.
		store.log.directory = store.path
	}
}

@(private)
slice_sort_strings :: proc(names: []string) {
	// Insertion sort keeps the dependency list short and is fine for the
	// handful of tables a database has.
	for i in 1 ..< len(names) {
		j := i
		for j > 0 && text_compare(names[j - 1], names[j]) > 0 {
			names[j - 1], names[j] = names[j], names[j - 1]
			j -= 1
		}
	}
}

// store_set_row_quota caps the rows one SELECT may produce (zero disables it).
// It is the store's own session's, which a connection opened later starts
// from (session_init); a connection changes its own with session_set_row_quota.
store_set_row_quota :: proc(store: ^Store, max_rows: u64) {
	session_set_row_quota(&store.default_session, max_rows)
}

// store_set_host_access decides whether ATTACH, LOAD EXTENSION and VACUUM INTO
// are allowed. A transport in front of the database turns it off unless the
// deployment trusts every client it serves.
store_set_host_access :: proc(store: ^Store, allowed: bool) {
	sync.lock(&store.mutex)
	defer sync.unlock(&store.mutex)
	store.host_access = allowed
}

store_host_access :: proc(store: ^Store) -> bool {
	return store.host_access
}

// host_access_refusal is the one message the three statements give when the
// store was opened without host access, so a caller learns what to ask for.
@(private)
	// Listener_Key is one listener: a connection and the channel it hears.
Listener_Key :: struct {
	channel: string,
	owner:   u64,
}

// Notification_Deliver sends one NOTIFY to one listener. The owner identifies the
// connection that listened; the server maps it to a socket.
Notification_Deliver :: proc(ctx: rawptr, owner: u64, channel, payload: string)

// store_listen adds an owner to a channel. A channel is one name however it is
// spelled, as a table name is, so the key reuses the spelling already there. The
// first time, the name is cloned: the statement's arena goes away with the
// statement, and the key outlives it.
store_listen :: proc(store: ^Store, owner: u64, channel: string) {
	// LISTEN runs in a statement, and other connections listen and notify at
	// the same time (AUDIT-14 C-3).
	sync.recursive_mutex_lock(&store.side)
	defer sync.recursive_mutex_unlock(&store.side)
	if store.listeners == nil do store.listeners = make(map[Listener_Key]bool)
	// The stored spelling is kept for every listener of a channel, but each key
	// owns its own copy: shared, store_close freed one string once per owner
	// and store_unlisten could free none.
	spelling, _ := store_listener_channel(store, channel)
	existing := Listener_Key{channel = spelling, owner = owner}
	if existing in store.listeners do return
	store.listeners[Listener_Key{channel = strings.clone(spelling), owner = owner}] = true
}

// store_listener_channel is the spelling a channel is stored under, and whether
// there is one.
@(private)
store_listener_channel :: proc(store: ^Store, channel: string) -> (string, bool) {
	sync.recursive_mutex_lock(&store.side)
	defer sync.recursive_mutex_unlock(&store.side)
	for key in store.listeners {
		if strings.equal_fold(key.channel, channel) do return key.channel, true
	}
	return channel, false
}

// store_unlisten takes an owner off one channel, or off every channel it listens
// to. It reports whether there was anything to take it off.
store_unlisten :: proc(store: ^Store, owner: u64, channel: string, all: bool) -> bool {
	sync.recursive_mutex_lock(&store.side)
	defer sync.recursive_mutex_unlock(&store.side)
	removed := false
	dropped := make([dynamic]Listener_Key, 0, len(store.listeners), context.temp_allocator)
	for key in store.listeners {
		if key.owner != owner do continue
		if all || strings.equal_fold(key.channel, channel) {
			append(&dropped, key)
			removed = true
		}
	}
	for key in dropped {
		stored, _ := delete_key(&store.listeners, key)
		delete(stored.channel)
	}
	return removed
}

// store_notify delivers one NOTIFY to every listener of the channel but the
// sender, which is what PostgreSQL does, and answers how many heard it.
store_notify :: proc(store: ^Store, from: u64, channel, payload: string) -> int {
	sync.recursive_mutex_lock(&store.side)
	defer sync.recursive_mutex_unlock(&store.side)
	delivered := 0
	for key in store.listeners {
		if key.owner == from do continue
		if !strings.equal_fold(key.channel, channel) do continue
		if store.on_notify != nil {
			store.on_notify(store.on_notify_ctx, key.owner, channel, payload)
		}
		delivered += 1
	}
	return delivered
}

host_access_refusal :: proc(statement: string) -> Error {
	return errf(
		.Permission_Denied,
		"%s is disabled for this database: it reaches outside it (backlog D22)",
		statement,
	)
}

store_row_quota :: proc(store: ^Store) -> u64 {
	return store.default_session.max_rows_per_query
}

// store_set_work_budget caps the work one statement may spend (zero is
// unlimited). Energy counts rows plus returned bytes, so a caller pays roughly
// for the work a statement does rather than for wall-clock time.
// Like the row quota, it is the store's own session's, and a connection opened
// later starts from it.
store_set_work_budget :: proc(store: ^Store, units: u64) {
	session_set_work_budget(&store.default_session, units)
}

store_work_budget :: proc(store: ^Store) -> u64 {
	return store.default_session.max_work_per_call
}

// store_work_used is the total work the store spent since it was opened or
// last reset, across every statement.
store_work_used :: proc(store: ^Store) -> u64 {
	return sync.atomic_load(&store.work_used)
}

// store_prune_versions drops row history no reader needs anymore: callers pass
// the oldest read sequence still in use.
store_prune_versions :: proc(store: ^Store, before_seq: u64) {
	// Pruning rewrites the live tables a write transaction reads: it waits for
	// the writer (AUDIT-14 C-3).
	sync.mutex_lock(&store.writer)
	defer sync.mutex_unlock(&store.writer)
	sync.lock(&store.mutex)
	defer sync.unlock(&store.mutex)
	for _, table in store.tables do store_prune_table(table, before_seq)
}

// store_prune_table prunes a table only the store holds. A read transaction
// shares the tables it reads and scans them without the store's lock, so a
// prune that compacted one of those under it would move rows mid-scan; the
// history it keeps goes with the next prune after the reader is done, or with
// the copy a commit to that table makes (table_cow_clone).
@(private)
store_prune_table :: proc(table: ^Table, before_seq: u64) {
	if sync.atomic_load(&table.refs) > 1 do return
	table_prune_versions(table, before_seq)
}

// store_pin_read records a read pinned to `seq`; store_unpin_read drops it. The
// history a pinned read needs is kept until the pin is gone.
store_pin_read :: proc(store: ^Store, seq: u64) {
	if store == nil do return
	sync.lock(&store.mutex)
	append(&store.pinned_reads, seq)
	sync.unlock(&store.mutex)
}

store_unpin_read :: proc(store: ^Store, seq: u64) {
	if store == nil do return
	sync.lock(&store.mutex)
	for pinned, i in store.pinned_reads {
		if pinned == seq {
			unordered_remove(&store.pinned_reads, i)
			break
		}
	}
	sync.unlock(&store.mutex)
}

// store_prune_history drops the row versions and tombstones nothing can ask for any
// more. A pinned read holds the store's shared lock for its whole life and may need
// any version it can still see, so a prune while one is alive does nothing: it only
// tries the exclusive lock, which a live pin holds shared, and waiting for it would
// wait for the pin to end, where the caller asked to keep that read's history. A
// prune that finds the lock taken by anyone else does nothing either; the next one
// drops what this one left.
//
// The pins are read under the lock: a pin is announced under it, before its read
// takes the shared lock, so a pin announced but not yet reading is seen here. Read
// before the lock, a pin could land between the check and the prune and lose the
// history it pinned. A pin to a sequence older than the last prune finds that
// history gone whatever the order; that is the contract of a caller that prunes.
store_prune_history :: proc(store: ^Store) {
	if store == nil do return
	if !sync.mutex_try_lock(&store.writer) do return
	defer sync.mutex_unlock(&store.writer)
	if !sync.rw_mutex_try_lock(&store.mutex) do return
	defer sync.unlock(&store.mutex)
	if len(store.pinned_reads) > 0 do return
	for _, table in store.tables do store_prune_table(table, store.commit_seq)
}

// store_rows_scanned is how many rows scans visited since the last reset.
store_rows_scanned :: proc(store: ^Store) -> u64 {
	return sync.atomic_load(&store.rows_scanned)
}

// store_reset_rows_scanned starts a measurement from zero.
store_reset_rows_scanned :: proc(store: ^Store) {
	sync.atomic_store(&store.rows_scanned, 0)
}

store_reset_work :: proc(store: ^Store) {
	sync.atomic_store(&store.work_used, 0)
}

// statement_work prices one result: a unit per row plus a unit per 64 bytes
// of payload, and one unit per affected row for mutations.
statement_work :: proc(result: ^Sql_Result) -> u64 {
	work := u64(len(result.rows)) + result.row_bytes / 64
	if result.affected > 0 do work += u64(result.affected)
	return work
}

// LATENCY_BUCKETS covers one microsecond to about a quarter of a second.
LATENCY_BUCKETS :: 20

// latency_bucket maps a duration to its histogram bucket: 0 is under one
// microsecond, i covers [2^(i-1), 2^i).
latency_bucket :: proc(microseconds: i64) -> int {
	if microseconds <= 1 do return 0
	bucket := 0
	bound: i64 = 1
	for bound < microseconds && bucket < LATENCY_BUCKETS - 1 {
		bound *= 2
		bucket += 1
	}
	return bucket
}

// store_record_commit_latency and store_record_query_latency feed the
// histograms. They are best effort: a writer already holds the store lock.
store_record_commit_latency :: proc(store: ^Store, microseconds: i64) {
	sync.atomic_add(&store.commit_count, 1)
	sync.atomic_add(&store.commit_latency[latency_bucket(microseconds)], 1)
}

store_record_query_latency :: proc(store: ^Store, microseconds: i64) {
	// A query releases the store lock before it reports, so the counters are
	// atomic: two readers may record at the same time.
	sync.atomic_add(&store.query_count, 1)
	sync.atomic_add(&store.query_latency[latency_bucket(microseconds)], 1)
}

// Latency_Stats is a copy of the latency histograms.
Latency_Stats :: struct {
	commits:       u64,
	queries:       u64,
	commit_bucket: [LATENCY_BUCKETS]u64,
	query_bucket:  [LATENCY_BUCKETS]u64,
}

// store_latency_stats copies the histogram counters. Each is read whole; two
// of them may be a commit apart.
store_latency_stats :: proc(store: ^Store) -> Latency_Stats {
	// The counters are atomics (store_record_commit_latency), so they are read
	// as atomics, without the store's lock: a write transaction holds it, and
	// a PRAGMA stats inside one waited for itself forever.
	stats := Latency_Stats {
		commits = sync.atomic_load(&store.commit_count),
		queries = sync.atomic_load(&store.query_count),
	}
	for i in 0 ..< LATENCY_BUCKETS {
		stats.commit_bucket[i] = sync.atomic_load(&store.commit_latency[i])
		stats.query_bucket[i] = sync.atomic_load(&store.query_latency[i])
	}
	return stats
}

store_last_commit_us :: proc(store: ^Store) -> i64 {
	return store.last_commit_us
}

// store_commit_queue drains the queue in service order and commits that group.
// The queue owns what it was given, so every drained transaction is destroyed
// here, committed or not.
store_commit_queue :: proc(store: ^Store, queue: ^Commit_Queue, max_entries: int) -> (written: int, err: Error) {
	drained := commit_queue_drain(queue, max_entries)
	if len(drained) == 0 do return 0, ERROR_NONE
	written, err = store_commit_prepared(store, drained)
	for prepared in drained do prepared_destroy(prepared)
	delete(drained)
	return written, err
}

// store_commit_prepared appends and applies a group of prepared transactions,
// syncing the log once at the end. Records keep their own sequence numbers; the
// store is locked only for the duration of the group.
store_commit_prepared :: proc(store: ^Store, prepared: []^Prepared_Tx) -> (int, Error) {
	if len(prepared) == 0 do return 0, ERROR_NONE
	// A group commits as a transaction does: under the writer, which a write
	// transaction holds while it reads the live tables (AUDIT-14 C-3).
	sync.mutex_lock(&store.writer)
	sync.lock(&store.mutex)
	// A damaged store refuses the group as it refuses a transaction's commit
	// (DUR-10).
	if refusal := store_refusal(store); refusal.kind != .None {
		sync.unlock(&store.mutex)
		sync.mutex_unlock(&store.writer)
		return 0, refusal
	}
	seq := store.commit_seq
	log_before := store.log.size
	segment_before := store.log.segment
	// The group syncs once at its end. It used to set the durability to None
	// for that, and a rotation inside the group then left the segment it
	// closed and the one it opened unsynced (AUDIT-14 D-7).
	store.log.deferred = true
	defer store.log.deferred = false
	// rewind takes back what the group appended. Records in a segment the group
	// already closed cannot be taken back: the store then refuses writes until
	// it is reopened and the log says what was committed.
	rewind :: proc(store: ^Store, size: i64, segment: int, cause: Error) {
		if store.log.segment == segment {
			error_drop(log_rewind(&store.log, size))
		} else {
			store_damage(store, cause)
		}
	}
	written := 0
	for group in prepared {
		if group == nil do continue
		if len(group.payload) > 0 {
			seq += 1
			if log_err := log_append(&store.log, seq, group.payload); log_err.kind != .None {
				// The commit already failed; a rewind that fails too is not the error to report.
				rewind(store, log_before, segment_before, log_err)
				sync.unlock(&store.mutex)
				sync.mutex_unlock(&store.writer)
				return written, log_err
			}
			written += 1
		}
		store.apply_seq = seq
		group.changes.seq = seq
		old_alloc := commit_changes_allocator(&group.changes)
		for op, i in group.changes.ops {
			old: ^[]Value = group.changes.old != nil ? &group.changes.old[i] : nil
			apply_err := store_apply(store, op, nil, old, old_alloc)
			// Rows that traded unique keys in the commit (table_update).
			if apply_err.kind == .None && i == len(group.changes.ops) - 1 do apply_err = store_trades_settled(store)
			if apply_err.kind != .None {
				clear(&store.traded)
				store_damage(store, apply_err)
				// The commit already failed; a rewind that fails too is not the error to report.
				rewind(store, log_before, segment_before, apply_err)
				sync.unlock(&store.mutex)
				sync.mutex_unlock(&store.writer)
				return written, apply_err
			}
		}
	}
	store.log.deferred = false
	// The group is applied under the store's lock and no reader has seen it:
	// the lock is let go only after the sync. A sync that fails leaves rows in
	// memory the log may not hold, so the group's records are taken back and
	// the store refuses writes until it is reopened, as when a transaction's
	// apply fails; it used to answer the error and keep serving those rows
	// (DUR-9).
	flush_err := log_flush(&store.log)
	if flush_err.kind != .None {
		store_damage(store, flush_err)
		rewind(store, log_before, segment_before, flush_err)
		sync.unlock(&store.mutex)
		sync.mutex_unlock(&store.writer)
		return 0, flush_err
	}
	store.commit_seq = seq
	store.last_commit_us = now_microseconds()
	store_note_commit_time(store, seq, store.last_commit_us)
	{
		// A page-flush failure is not a commit failure: the log holds the change
		// and the pages are a cache, so it is recorded and the commit stands.
		if page_err := store_flush_pages(store, seq); page_err.kind != .None {
			store_note_error(store, page_err)
		}
	}
	sync.unlock(&store.mutex)
	items := make([dynamic]^Publish_Item, 0, len(prepared), context.temp_allocator)
	if store.on_commit != nil {
		for group in prepared do if group != nil do append(&items, store_publish_enqueue(store, &group.changes))
	}
	sync.mutex_unlock(&store.writer)
	for item in items do store_publish_finish(store, item)
	store_retain(store)
	return written, ERROR_NONE
}

// Publish_Item is one commit's changes waiting in the queue. `owned` says
// the queue frees them: a commit made in a callback, on the thread that hands
// the deltas out, cannot wait for its own turn there.
Publish_Item :: struct {
	changes: ^Commit_Changes,
	owned:   bool,
	done:    bool,
}

// store_publish_enqueue puts a commit's changes in the queue. The caller holds
// the writer, so the queue is in commit order, and calls
// store_publish_finish once the writer is let go.
store_publish_enqueue :: proc(store: ^Store, changes: ^Commit_Changes) -> ^Publish_Item {
	item := new(Publish_Item)
	sync.lock(&store.publish_mutex)
	defer sync.unlock(&store.publish_mutex)
	if store.publish_drainer == sync.current_thread_id() {
		owned := new(Commit_Changes)
		owned^ = changes^
		changes^ = {}
		item.changes = owned
		item.owned = true
	} else {
		item.changes = changes
	}
	if store.publish_queue == nil do store.publish_queue = make([dynamic]^Publish_Item, runtime.heap_allocator())
	append(&store.publish_queue, item)
	return item
}

// store_publish_finish sees a queued commit's deltas out: it hands out the
// queue itself when nobody does, and otherwise waits until the thread that
// does has handed this one out. A commit made in a callback returns at once;
// the loop it runs under hands it out after the callback.
store_publish_finish :: proc(store: ^Store, item: ^Publish_Item) {
	sync.lock(&store.publish_mutex)
	if item.owned {
		sync.unlock(&store.publish_mutex)
		return
	}
	if !item.done && store.publish_drainer != 0 {
		for !item.done do sync.cond_wait(&store.publish_cond, &store.publish_mutex)
	}
	if !item.done {
		store.publish_drainer = sync.current_thread_id()
		for len(store.publish_queue) > 0 {
			next := store.publish_queue[0]
			remove_range(&store.publish_queue, 0, 1)
			sync.unlock(&store.publish_mutex)
			store_publish(store, next.changes)
			sync.lock(&store.publish_mutex)
			next.done = true
			if next.owned {
				commit_changes_free(next.changes)
				free(next.changes)
				free(next)
			}
			sync.cond_broadcast(&store.publish_cond)
		}
		store.publish_drainer = 0
	}
	sync.unlock(&store.publish_mutex)
	free(item)
}

// store_op_changes_catalog says whether an op changes what a name in a
// statement resolves to: the DDL, and a row of a catalog the engine keeps as a
// table (views, policies, triggers, types, virtual tables).
@(private)
store_op_changes_catalog :: proc(op: Store_Op) -> bool {
	switch op.kind {
	case .Create_Table, .Drop_Table, .Create_Index, .Drop_Index, .Alter_Table:
		return true
	case .Insert, .Update, .Delete, .Truncate:
		if len(op.name) == 0 || op.name[0] != '_' do return false
		switch op.name {
		case VIEW_TABLE, POLICY_TABLE, TRIGGER_TABLE, TYPE_TABLE, VIRTUAL_TABLE:
			return true
		}
	}
	return false
}

// store_catalog_generation is the generation a statement resolved now would be
// resolved at. It counts the changes to the databases attached to the store as
// well (store_catalog_changed), whose names a statement may use too.
store_catalog_generation :: proc(store: ^Store) -> u64 {
	if store == nil do return 0
	return sync.atomic_load(&store.catalog_generation)
}

// store_catalog_changed moves the generation of the store and of the store it
// is attached to.
store_catalog_changed :: proc(store: ^Store) {
	sync.atomic_add(&store.catalog_generation, 1)
	if parent := store.catalog_parent; parent != nil do sync.atomic_add(&parent.catalog_generation, 1)
}

// store_publish hands what a commit changed to whoever watches the store
// (Store.on_commit), once the commit is durable and visible and the store lock
// is released. Both commit paths publish through it: tx_commit, and
// store_commit_prepared for each transaction of a group (A3).
store_publish :: proc(store: ^Store, changes: ^Commit_Changes) {
	if store.on_commit != nil do store.on_commit(store.on_commit_ctx, store, changes)
}
