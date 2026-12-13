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
