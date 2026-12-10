package engine

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:mem/virtual"

// Allocation failure (D23). Every allocator the engine hands out is guarded: an
// allocation the system refuses releases a ballast held for this moment and is
// tried again, so the work in flight finishes the step it is in instead of
// reading a nil. The thread is then short: the statement stops at its next
// checkpoint with Out_Of_Memory and is taken back, and the next statement runs
// only once the ballast is held again. A failure with no ballast left is what it
// was before, the caller's nil.

OOM_BALLAST_SIZE :: 4 * mem.Megabyte

@(private = "file")
oom_ballast: rawptr

// The thread spent the ballast and its statement has not answered for it yet.
@(private = "file", thread_local)
oom_short_flag: bool

// A test's injected failure: from the nth guarded allocation of this thread on,
// the system refuses every one, as a machine out of memory does, and the
// ballast is a budget of bytes rather than memory given back.
@(private = "file", thread_local)
oom_fail_from: int
@(private = "file", thread_local)
oom_calls: int
@(private = "file", thread_local)
oom_budget: int
// The statement was given its budget: the bytes the ballast gives back, whichever
// thread released it.
@(private = "file", thread_local)
oom_granted: bool

// oom_hold takes the ballast when it is not held. It is false when the system
// refuses it, which is the engine being out of memory.
oom_hold :: proc() -> bool {
	// An injected failure is this thread's machine out of memory, whatever
	// another thread holds.
	if oom_injected() do return false
	if intrinsics.atomic_load(&oom_ballast) != nil do return true
	block, err := runtime.heap_allocator_proc(nil, .Alloc_Non_Zeroed, OOM_BALLAST_SIZE, 16, nil, 0)
	if err != .None || block == nil do return false
	// Touched, so the pages are the process's and not a promise of them.
	for i := 0; i < len(block); i += 4096 do block[i] = 0
	if _, swapped := intrinsics.atomic_compare_exchange_strong(&oom_ballast, nil, raw_data(block)); !swapped {
		runtime.heap_allocator_proc(nil, .Free, 0, 0, raw_data(block), OOM_BALLAST_SIZE)
	}
	return true
}

// oom_settle is a statement's start: true when the ballast is held, which
// clears what the statement before spent of it.
oom_settle :: proc() -> bool {
	if !oom_hold() do return false
	oom_short_flag = false
	oom_granted = false
	return true
}

// oom_short is true once this thread's statement needed the ballast.
oom_short :: proc() -> bool {
	return oom_short_flag
}

// oom_error is the error a statement that ran out of memory answers.
oom_error :: proc() -> Error {
	return errf(.Out_Of_Memory, "out of memory")
}

// oom_check is a statement's checkpoint: the error when it ran out of memory.
oom_check :: proc() -> Error {
	if oom_short_flag do return oom_error()
	return ERROR_NONE
}

// oom_inject makes this thread's nth guarded allocation and every later one fail;
// zero stops it. Tests only.
oom_inject :: proc(nth: int) {
	oom_fail_from = nth
	oom_calls = 0
	oom_budget = 0
	oom_granted = false
}

// oom_injected_calls is how many guarded allocations ran since oom_inject.
oom_injected_calls :: proc() -> int {
	return oom_calls
}

@(private = "file")
oom_injected :: proc() -> bool {
	return oom_fail_from > 0 && oom_calls >= oom_fail_from
}

// oom_rescue answers a refused allocation of size bytes: true when it may be
// tried again. Releasing the ballast gives memory back to the whole process, so
// a thread that finds it released already tries again as well.
@(private = "file")
oom_rescue :: proc(size: int) -> bool {
	if block := intrinsics.atomic_exchange(&oom_ballast, nil); block != nil {
		runtime.heap_allocator_proc(nil, .Free, 0, 0, block, OOM_BALLAST_SIZE)
	}
	oom_short_flag = true
	if oom_fail_from == 0 do return true
	if !oom_granted {
		oom_granted = true
		oom_budget = OOM_BALLAST_SIZE
	}
	if oom_budget < size do return false
	oom_budget -= size
	return true
}

@(private = "file")
oom_guarded :: proc(
	backing: mem.Allocator_Proc,
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location: runtime.Source_Code_Location,
) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if oom_fail_from > 0 {
			oom_calls += 1
			if oom_injected() {
				if !oom_rescue(size) do return nil, .Out_Of_Memory
				return backing(data, mode, size, alignment, old_memory, old_size, location)
			}
		}
		block, err := backing(data, mode, size, alignment, old_memory, old_size, location)
		if err != .Out_Of_Memory || size == 0 do return block, err
		if !oom_rescue(size) do return block, err
		return backing(data, mode, size, alignment, old_memory, old_size, location)
	}
	return backing(data, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
oom_arena_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return oom_guarded(virtual.arena_allocator_proc, data, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
oom_heap_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return oom_guarded(counted_heap_proc, data, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
oom_wrapped_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	backing := (^mem.Allocator)(data)
	return oom_guarded(backing.procedure, backing.data, mode, size, alignment, old_memory, old_size, location)
}

// arena_allocator_guarded is virtual.arena_allocator with the engine's answer to
// a refused allocation.
arena_allocator_guarded :: proc(arena: ^virtual.Arena) -> mem.Allocator {
	return mem.Allocator{oom_arena_proc, arena}
}

// arena_allocator_owned is arena_allocator_guarded for an arena one thread
// allocates from at a time: a transaction's, a statement's, a parse's, an
// index's keys under the write lock. Odin's arena takes its mutex on every
// allocation, which cost a two-element list 128 cycles of an insert's staging;
// an allocation that fits the block's committed memory is made here without
// it. Anything else (a new block, a commit, a resize, an injected failure)
// goes the guarded way.
arena_allocator_owned :: proc(arena: ^virtual.Arena) -> mem.Allocator {
	return mem.Allocator{oom_owned_arena_proc, arena}
}

@(private = "file")
oom_owned_arena_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size > 0 && oom_fail_from == 0 {
		arena := (^virtual.Arena)(data)
		if block := arena.curr_block; block != nil && arena.kind == .Growing {
			// The arena's memory is zero until it is used (a block comes
			// committed and zeroed, and arena_free_all zeroes what was used), as
			// Odin's own allocation assumes.
			align := uintptr(max(alignment, 1))
			at := uintptr(block.base) + uintptr(block.used)
			pad := uint((align - at & (align - 1)) & (align - 1))
			need := pad + uint(size)
			if block.used + need <= block.committed {
				out := block.base[block.used + pad:][:size]
				block.used += need
				arena.total_used += need
				return out, .None
			}
		}
	}
	return oom_guarded(virtual.arena_allocator_proc, data, mode, size, alignment, old_memory, old_size, location)
}

// oom_heap_allocator is the heap with the engine's answer to a refused allocation.
oom_heap_allocator :: proc "contextless" () -> mem.Allocator {
	return mem.Allocator{oom_heap_proc, nil}
}

// oom_allocator guards another allocator; backing must outlive what it returns.
oom_allocator :: proc(backing: ^mem.Allocator) -> mem.Allocator {
	return mem.Allocator{oom_wrapped_proc, backing}
}

// oom_context is runtime.default_context with the guarded heap: what an entry
// point from C, or a program's main, runs the engine under.
oom_context :: proc "contextless" () -> runtime.Context {
	ctx := runtime.default_context()
	ctx.allocator = oom_heap_allocator()
	return ctx
}

// --- The memory the engine holds (A6) -----------------------------------------
//
// Every block the guarded heap hands out is counted: a header in front of it
// keeps its size, so a free, which is told nothing, knows what it gives back.
// The count is the process's, as SQLite's sqlite3_memory_used is: what the
// engine holds on the heap now, and the most it held. The arenas a statement
// parses and runs in are virtual memory reserved in large blocks and are not
// in it (memory_arenas counts the pooled ones).
//
// Two limits act on it. Past the soft one (sqlite3_soft_heap_limit64) a
// release is asked for, and the next statement lets go of what the stores keep
// that nothing holds (memory_release). Past the hard one
// (sqlite3_hard_heap_limit64) an allocation is refused as the system refuses
// one (D23): the ballast is released, the work in flight finishes its step,
// and the statement answers Out_Of_Memory.

@(private = "file")
memory_current: i64
@(private = "file")
memory_peak: i64
@(private = "file")
memory_soft: i64
@(private = "file")
memory_hard: i64
// memory_wanted is a release asked for by the soft limit, which the next
// statement answers (memory_settle).
@(private = "file")
memory_wanted: bool

// A test runs beside others in one process, and the count and the limits are
// the process's: memory_thread_net is what this thread allocated less what it
// freed, which a test compares with its tracking allocator, and with
// memory_limits_scoped the limits act on the threads that asked for them alone
// (memory_scope_limits). Tests only, like oom_inject.
@(private = "file", thread_local)
memory_thread_net: i64
@(private = "file")
memory_limits_scoped: bool
@(private = "file", thread_local)
memory_thread_scoped: bool

// COUNTED_HEADER is the room in front of a counted block: its size, and how
// far in front of the block the heap's allocation starts.
@(private = "file")
COUNTED_HEADER :: 16

@(private = "file")
Counted_Header :: struct {
	size:   int,
	offset: int,
}

@(private = "file")
counted_header_of :: #force_inline proc "contextless" (block: rawptr) -> ^Counted_Header {
	return (^Counted_Header)(uintptr(block) - size_of(Counted_Header))
}

// A thread adds what it allocates and frees to its own pending count and
// hands it to the process's in steps of COUNTED_STEP: a locked add on every
// allocation cost a point lookup through the SQLite face 0.8 µs. The count
// the process reads is short by less than a step per thread.
@(private = "file")
COUNTED_STEP :: 64 * 1024

@(private = "file", thread_local)
memory_pending: i64

@(private = "file")
counted_add :: proc "contextless" (delta: int) {
	pending := memory_pending + i64(delta)
	memory_pending = pending
	if pending < COUNTED_STEP && pending > -COUNTED_STEP do return
	counted_flush()
}

// counted_flush hands this thread's pending count to the process's.
@(private = "file")
counted_flush :: proc "contextless" () {
	delta := memory_pending
	memory_pending = 0
	if delta == 0 do return
	memory_thread_net += delta
	now := intrinsics.atomic_add(&memory_current, delta) + delta
	for {
		peak := intrinsics.atomic_load(&memory_peak)
		if now <= peak do break
		if _, swapped := intrinsics.atomic_compare_exchange_weak(&memory_peak, peak, now); swapped do break
	}
	if soft := intrinsics.atomic_load(&memory_soft); soft > 0 && now > soft && memory_limits_apply() {
		intrinsics.atomic_store(&memory_wanted, true)
	}
}

// counted_refuses is the hard limit: an allocation that would pass it is
// refused, unless the thread already spent the ballast on it, which lets the
// work in flight finish the step it is in (D23).
@(private = "file")
counted_refuses :: proc "contextless" (grow: int) -> bool {
	hard := intrinsics.atomic_load(&memory_hard)
	if hard <= 0 || grow <= 0 || !memory_limits_apply() do return false
	if intrinsics.atomic_load(&memory_current) + memory_pending + i64(grow) <= hard do return false
	return !oom_short_flag
}

@(private = "file")
counted_heap_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	// The header sits right in front of the block. The system's heap aligns to
	// 16, which a block COUNTED_HEADER bytes in keeps; a larger alignment is
	// made here, `offset` bytes into the heap's allocation. The heap is called
	// directly: through runtime.heap_allocator_proc each block carried that
	// allocator's own header besides this one.
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if counted_refuses(size) do return nil, .Out_Of_Memory
		extra := alignment > COUNTED_HEADER ? alignment : 0
		raw := runtime.heap_alloc(size + COUNTED_HEADER + extra, mode == .Alloc)
		if raw == nil do return nil, .Out_Of_Memory
		block := uintptr(raw) + COUNTED_HEADER
		if extra > 0 do block = (block + uintptr(alignment) - 1) &~ (uintptr(alignment) - 1)
		counted_header_of(rawptr(block))^ = Counted_Header{size = size, offset = int(block - uintptr(raw))}
		counted_add(size)
		return ([^]byte)(rawptr(block))[:size], .None
	case .Free:
		if old_memory == nil do return nil, .None
		header := counted_header_of(old_memory)^
		counted_add(-header.size)
		runtime.heap_free(rawptr(uintptr(old_memory) - uintptr(header.offset)))
		return nil, .None
	case .Resize, .Resize_Non_Zeroed:
		if old_memory == nil do return counted_heap_proc(data, mode == .Resize ? .Alloc : .Alloc_Non_Zeroed, size, alignment, nil, 0, location)
		if size == 0 {
			counted_heap_proc(data, .Free, 0, 0, old_memory, old_size, location)
			return nil, .None
		}
		header := counted_header_of(old_memory)^
		if counted_refuses(size - header.size) do return nil, .Out_Of_Memory
		if header.offset != COUNTED_HEADER || alignment > COUNTED_HEADER {
			// An aligned block moves to a new one: realloc keeps the bytes, not
			// the alignment.
			moved, err := counted_heap_proc(data, mode == .Resize ? .Alloc : .Alloc_Non_Zeroed, size, alignment, nil, 0, location)
			if err != .None do return nil, err
			runtime.mem_copy_non_overlapping(raw_data(moved), old_memory, min(header.size, size))
			counted_heap_proc(data, .Free, 0, 0, old_memory, old_size, location)
			return moved, .None
		}
		raw := runtime.heap_resize(rawptr(uintptr(old_memory) - COUNTED_HEADER), size + COUNTED_HEADER)
		if raw == nil do return nil, .Out_Of_Memory
		block := rawptr(uintptr(raw) + COUNTED_HEADER)
		when ODIN_OS != .Windows {
			// realloc leaves the new bytes as they were; Windows' heap zeroes them.
			if mode == .Resize && size > header.size do runtime.mem_zero(rawptr(uintptr(block) + uintptr(header.size)), size - header.size)
		}
		counted_header_of(block).size = size
		counted_add(size - header.size)
		return ([^]byte)(block)[:size], .None
	case .Free_All:
		return nil, .Mode_Not_Implemented
	case .Query_Features:
		set := (^mem.Allocator_Mode_Set)(old_memory)
		if set != nil do set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Resize, .Resize_Non_Zeroed, .Query_Features}
		return nil, .None
	case .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, .Mode_Not_Implemented
}

// memory_used is what the engine holds on its counted heap now; memory_highwater
// the most it held since it was last reset, which `reset` does.
memory_used :: proc "contextless" () -> i64 {
	counted_flush()
	return intrinsics.atomic_load(&memory_current)
}

memory_highwater :: proc "contextless" (reset := false) -> i64 {
	counted_flush()
	peak := intrinsics.atomic_load(&memory_peak)
	if reset do intrinsics.atomic_store(&memory_peak, intrinsics.atomic_load(&memory_current))
	return peak
}

// memory_set_soft_limit sets the soft limit and answers the one before, as
// sqlite3_soft_heap_limit64 does: zero removes it, a negative one only asks.
// With a hard limit the soft one is neither removed nor raised past it. What
// is held past the new limit is released at once.
memory_set_soft_limit :: proc(wanted: i64) -> i64 {
	previous := intrinsics.atomic_load(&memory_soft)
	if wanted < 0 do return previous
	limit := wanted
	if hard := intrinsics.atomic_load(&memory_hard); hard > 0 && (limit > hard || limit == 0) do limit = hard
	intrinsics.atomic_store(&memory_soft, limit)
	if over := memory_used() - limit; limit > 0 && over > 0 && memory_limits_apply() {
		if !intrinsics.atomic_load(&memory_limits_scoped) do memory_release(int(over & 0x7fffffff))
	}
	return previous
}

memory_soft_limit :: proc "contextless" () -> i64 {
	return intrinsics.atomic_load(&memory_soft)
}

// memory_set_hard_limit sets the hard limit and answers the one before, as
// sqlite3_hard_heap_limit64 does: zero removes it, a negative one only asks.
// The soft limit is brought down to it (and removed with it).
memory_set_hard_limit :: proc "contextless" (wanted: i64) -> i64 {
	previous := intrinsics.atomic_load(&memory_hard)
	if wanted < 0 do return previous
	intrinsics.atomic_store(&memory_hard, wanted)
	if soft := intrinsics.atomic_load(&memory_soft); wanted < soft || soft == 0 {
		intrinsics.atomic_store(&memory_soft, wanted)
	}
	return previous
}

memory_hard_limit :: proc "contextless" () -> i64 {
	return intrinsics.atomic_load(&memory_hard)
}

// memory_limits_apply says whether the limits act on this thread: always,
// unless a test scoped them to the threads that asked for them.
@(private = "file")
memory_limits_apply :: #force_inline proc "contextless" () -> bool {
	return !intrinsics.atomic_load(&memory_limits_scoped) || memory_thread_scoped
}

// memory_scope_limits makes the limits act on this thread alone while `on`
// (the other threads of the process allocate as if there were none). Tests
// only: a test's limit would otherwise refuse the tests running beside it.
memory_scope_limits :: proc "contextless" (on: bool) {
	memory_thread_scoped = on
	intrinsics.atomic_store(&memory_limits_scoped, on)
}

// memory_thread_used is what this thread allocated on the counted heap less
// what it freed. Tests only.
memory_thread_used :: proc "contextless" () -> i64 {
	return memory_thread_net + memory_pending
}

// memory_settle is a statement's start: a release the soft limit asked for is
// done now, before the statement adds to what is held. With the limits scoped
// to a test's thread, it is the statement's store alone that lets go.
memory_settle :: proc(store: ^Store) {
	if !memory_limits_apply() do return
	if !intrinsics.atomic_load(&memory_wanted) do return
	intrinsics.atomic_store(&memory_wanted, false)
	soft := intrinsics.atomic_load(&memory_soft)
	over := intrinsics.atomic_load(&memory_current) - soft
	if soft <= 0 || over <= 0 do return
	if intrinsics.atomic_load(&memory_limits_scoped) {
		store_release_memory(store)
		return
	}
	memory_release(int(over))
}
