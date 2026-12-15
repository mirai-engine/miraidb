package tests

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import face "../sqlite_compat"

// A call that found its handle live used to be able to reach the handle's
// memory after another thread had closed (or finalized) and freed it: the
// check and the mutex were two steps (AUDIT-16 FAC-15, DE-61). Now the call
// pins the handle, and the close waits for it. Each test holds a call between
// its pin and its mutex (face.handle_gap) while another thread closes: the
// close must not return before the held call has let go.

@(private = "file")
Gap_State :: struct {
	handle:  rawptr,
	entered: bool,
	inside:  bool,
	leaving: bool,
}

@(private = "file")
gap_state: ^Gap_State

@(private = "file")
hold_in_gap :: proc(handle: rawptr) {
	state := sync.atomic_load(&gap_state)
	if state == nil || handle != state.handle do return
	if sync.atomic_exchange(&state.entered, true) do return
	sync.atomic_store(&state.inside, true)
	time.sleep(300 * time.Millisecond)
	sync.atomic_store(&state.leaving, true)
}

@(private = "file")
wait_inside :: proc(state: ^Gap_State) -> bool {
	for _ in 0 ..< 5000 {
		if sync.atomic_load(&state.inside) do return true
		time.sleep(time.Millisecond)
	}
	return false
}

@(test)
test_a_close_waits_for_a_call_in_flight :: proc(t: ^testing.T) {
	handle: rawptr
	if !testing.expect_value(t, face.sqlite3_open(":memory:", &handle), face.SQLITE_OK) do return
	state := Gap_State{handle = handle}
	sync.atomic_store(&gap_state, &state)
	face.handle_gap = hold_in_gap
	defer {
		face.handle_gap = nil
		sync.atomic_store(&gap_state, nil)
	}
	worker := thread.create_and_start_with_data(rawptr(handle), proc(data: rawptr) {
		_ = face.sqlite3_changes(data)
	})
	if !testing.expect(t, wait_inside(&state), "the call never reached the gap") {
		thread.join(worker)
		thread.destroy(worker)
		face.sqlite3_close(handle)
		return
	}
	code := face.sqlite3_close(handle)
	testing.expect_value(t, code, face.SQLITE_OK)
	testing.expect(t, sync.atomic_load(&state.leaving), "the close returned while a call was still using the connection")
	thread.join(worker)
	thread.destroy(worker)
	// The handle is gone: a call with it is a misuse, not a read of freed memory.
	testing.expect_value(t, face.sqlite3_changes(handle), 0)
}

@(test)
test_a_finalize_waits_for_a_call_in_flight :: proc(t: ^testing.T) {
	handle: rawptr
	if !testing.expect_value(t, face.sqlite3_open(":memory:", &handle), face.SQLITE_OK) do return
	defer face.sqlite3_close(handle)
	stmt: rawptr
	if !testing.expect_value(t, face.sqlite3_prepare_v2(handle, "SELECT 1, 2", -1, &stmt, nil), face.SQLITE_OK) do return
	state := Gap_State{handle = stmt}
	sync.atomic_store(&gap_state, &state)
	face.handle_gap = hold_in_gap
	defer {
		face.handle_gap = nil
		sync.atomic_store(&gap_state, nil)
	}
	worker := thread.create_and_start_with_data(stmt, proc(data: rawptr) {
		_ = face.sqlite3_column_count(data)
	})
	if !testing.expect(t, wait_inside(&state), "the call never reached the gap") {
		thread.join(worker)
		thread.destroy(worker)
		face.sqlite3_finalize(stmt)
		return
	}
	testing.expect_value(t, face.sqlite3_finalize(stmt), face.SQLITE_OK)
	testing.expect(t, sync.atomic_load(&state.leaving), "the finalize returned while a call was still using the statement")
	thread.join(worker)
	thread.destroy(worker)
	testing.expect_value(t, face.sqlite3_finalize(stmt), face.SQLITE_MISUSE)
}
