package engine

import "core:sync"
import "core:time"

// Statement_Watch is a server's view of the statement it is running, for the
// watchdog that cancels one past its time (server/main.odin). What the
// watchdog reads and what it cancels have to be one statement's: it read the
// start of one and, after that statement ended and the next began, cancelled
// the next, which had just started (AUDIT-14 C-7). Starting a statement,
// ending it and the watchdog's look each run whole under `mutex`.
Statement_Watch :: struct {
	mutex:      sync.Mutex,
	// timeout_us is how long a statement may run; zero leaves it unbounded.
	timeout_us: i64,
	running:    bool,
	// started_ns is a monotonic tick in nanoseconds, not a wall clock: a clock
	// jump must not look like a statement running for an hour.
	started_ns: i64,
	// decided runs between the watchdog's decision and its cancel: the moment
	// a test lets another statement try to start (DE-48).
	decided:     proc(ctx: rawptr),
	decided_ctx: rawptr,
}

// statement_watch_begin tells the watchdog a statement started. A
// cancellation belongs to the statement that was running when it was asked
// for, so the next one starts clean.
statement_watch_begin :: proc(watch: ^Statement_Watch, store: ^Store) {
	sync.mutex_lock(&watch.mutex)
	defer sync.mutex_unlock(&watch.mutex)
	store_clear_cancel(store)
	watch.started_ns = time.tick_now()._nsec
	watch.running = true
}

statement_watch_end :: proc(watch: ^Statement_Watch) {
	sync.mutex_lock(&watch.mutex)
	defer sync.mutex_unlock(&watch.mutex)
	watch.running = false
}

// statement_watch_look cancels the statement running when it has spent its
// time, and says whether it did. Cancellation is cooperative: the executor
// checks the flag between rows and answers `cancelled`.
statement_watch_look :: proc(watch: ^Statement_Watch, store: ^Store) -> bool {
	sync.mutex_lock(&watch.mutex)
	defer sync.mutex_unlock(&watch.mutex)
	if !watch.running || watch.timeout_us <= 0 do return false
	elapsed_us := (time.tick_now()._nsec - watch.started_ns) / 1000
	if elapsed_us < watch.timeout_us do return false
	if watch.decided != nil do watch.decided(watch.decided_ctx)
	store_cancel(store)
	return true
}

// store_cancel_requested says whether a cancellation is pending on the store.
store_cancel_requested :: proc(store: ^Store) -> bool {
	return sync.atomic_load(&store.cancelled)
}
