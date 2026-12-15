package engine

import "base:runtime"
import "core:sync"

// --- Live handles -----------------------------------------------------------
//
// A C ABI hands out opaque pointers. Asking whether one is still valid by
// dereferencing it is the bug this file exists to prevent: after finalize the
// memory is free, so the only safe question is "is this pointer in the live
// set", which is answered by value and never touches what it points at (D29).
//
// Both embedding layers (the miraidb_* ABI and the sqlite3_* facade) register
// their handles here, and every entry point asks before it dereferences. A
// handle that was forgotten answers "not live", which the layer reports as a
// misuse error instead of reading freed memory.

@(private)
handles_mutex: sync.Mutex

// Handle_Kind says what a handle names. A pointer that is live as one kind is
// not live as another: a statement handed to sqlite3_exec passed for a
// connection, and the call read the statement as one (AUDIT-16 FAC-12).
Handle_Kind :: enum u8 {
	// Any matches a handle of every kind, for a caller that only asks whether
	// the pointer is live.
	Any,
	Miraidb_Connection,
	Miraidb_Statement,
	Sqlite_Connection,
	Sqlite_Statement,
	Sqlite_Backup,
	Sqlite_Blob,
}

@(private)
live_handles: map[rawptr]Handle_Kind

// handle_pins counts the calls that are using a handle right now. A call pins
// the handle while it checks that it is live, so the check and the use are one
// step: a close on another thread retires the handle (no new call gets in) and
// waits for the pins to go before it frees what the handle points at. Without
// them a call that found the handle live could reach its memory after another
// thread freed it (AUDIT-16 FAC-15). handles_released wakes the waiter.
@(private)
handle_pins: map[rawptr]int
@(private)
handles_released: sync.Cond

// handle_pin is handle_is_live that also holds the handle for the caller, who
// lets go with handle_unpin.
handle_pin :: proc(handle: rawptr, kind := Handle_Kind.Any) -> bool {
	if handle == nil do return false
	sync.lock(&handles_mutex)
	defer sync.unlock(&handles_mutex)
	if live_handles == nil do return false
	stored, found := live_handles[handle]
	if !found || (kind != .Any && stored != kind) do return false
	if handle_pins == nil do handle_pins = make(map[rawptr]int, runtime.heap_allocator())
	handle_pins[handle] += 1
	return true
}

handle_unpin :: proc(handle: rawptr) {
	if handle == nil do return
	sync.lock(&handles_mutex)
	defer sync.unlock(&handles_mutex)
	if handle_pins == nil do return
	count := handle_pins[handle] - 1
	if count <= 0 {
		delete_key(&handle_pins, handle)
	} else {
		handle_pins[handle] = count
	}
	sync.cond_broadcast(&handles_released)
}

// handle_retire forgets a live handle, so no new call gets in, and waits until
// no call but the caller's own `own` pins uses it. It answers false for a
// handle that is not live, or not of that kind.
handle_retire :: proc(handle: rawptr, kind := Handle_Kind.Any, own := 1) -> bool {
	if handle == nil do return false
	sync.lock(&handles_mutex)
	defer sync.unlock(&handles_mutex)
	if live_handles == nil do return false
	stored, was := live_handles[handle]
	if !was || (kind != .Any && stored != kind) do return false
	delete_key(&live_handles, handle)
	for handle_pins != nil && handle_pins[handle] > own do sync.cond_wait(&handles_released, &handles_mutex)
	return true
}

handle_register :: proc(handle: rawptr, kind := Handle_Kind.Any) {
	if handle == nil do return
	sync.lock(&handles_mutex)
	defer sync.unlock(&handles_mutex)
	// The set outlives every allocator a caller may install (a test runner tracks
	// one per test and tears it down), so it grows on the process heap.
	if live_handles == nil do live_handles = make(map[rawptr]Handle_Kind, runtime.heap_allocator())
	live_handles[handle] = kind
}

// handle_is_live answers whether `handle` is live, and of the kind asked for.
handle_is_live :: proc(handle: rawptr, kind := Handle_Kind.Any) -> bool {
	if handle == nil do return false
	sync.lock(&handles_mutex)
	defer sync.unlock(&handles_mutex)
	if live_handles == nil do return false
	stored, found := live_handles[handle]
	return found && (kind == .Any || stored == kind)
}

// handle_forget removes a handle and reports whether it was live, which is how a
// double finalize is told apart from a finalize of something this layer never
// handed out.
// A handle of another kind than the one asked for is left alone, and answers
// false.
handle_forget :: proc(handle: rawptr, kind := Handle_Kind.Any) -> bool {
	if handle == nil do return false
	sync.lock(&handles_mutex)
	defer sync.unlock(&handles_mutex)
	if live_handles == nil do return false
	stored, was := live_handles[handle]
	if !was || (kind != .Any && stored != kind) do return false
	delete_key(&live_handles, handle)
	return was
}
