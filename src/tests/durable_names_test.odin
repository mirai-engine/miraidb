package tests

import "core:os"
import "core:testing"

import db "../engine"

// A durable store that creates its directory syncs the parent, so the new name
// survives a crash (AUDIT-14 D-4). Nothing a test can read on disk shows a
// directory sync, so the OS backend counts, per thread, the syncs of the
// directory a test names (DE-48).
@(test)
test_creating_a_durable_database_syncs_its_parent_directory :: proc(t: ^testing.T) {
	PARENT :: "_test_de48_dir"
	PATH :: PARENT + "/db"
	db.remove_tree(PARENT)
	defer db.remove_tree(PARENT)
	db.vfs_os_dir_watch = PARENT
	defer db.vfs_os_dir_watch = ""
	db.vfs_os_dir_watch_syncs = 0
	store, err := db.store_open(PATH, {persistent = true, create = true, durable = true})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	db.store_close(store)
	testing.expectf(t, db.vfs_os_dir_watch_syncs > 0, "%s was not synced while creating %s", PARENT, PATH)
	// A store that is not durable promises nothing of the kind.
	db.remove_tree(PARENT)
	db.vfs_os_dir_watch_syncs = 0
	loose, loose_err := db.store_open(PATH, {persistent = true, create = true, durable = false})
	if !testing.expectf(t, db.error_ok(loose_err), "open: %s", loose_err.message) do return
	db.store_close(loose)
	testing.expect_value(t, db.vfs_os_dir_watch_syncs, 0)
}

// A rename replaces its target in one step: a rename that fails leaves the
// target as it was. The OS backend removed the target first and renamed after,
// so a compaction that crashed or failed between the two left no log at all
// (AUDIT-14 D-9). On Windows a source another handle holds open cannot be
// renamed, which makes the second step fail where the window used to be.
@(test)
test_a_rename_that_fails_leaves_its_target :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return
	FROM :: "_test_de48_rename_from"
	TO :: "_test_de48_rename_to"
	os.remove(FROM)
	os.remove(TO)
	defer os.remove(FROM)
	defer os.remove(TO)
	testing.expect(t, os.write_entire_file(TO, transmute([]u8)string("the log")) == nil)
	testing.expect(t, os.write_entire_file(FROM, transmute([]u8)string("the compacted log")) == nil)
	held, open_err := os.open(FROM, {.Read})
	if !testing.expectf(t, open_err == nil, "open %s: %v", FROM, open_err) do return
	vfs := db.vfs_os()
	failed := vfs.ops.rename(vfs, FROM, TO)
	testing.expect(t, failed.kind != .None, "the rename of a file held open went through")
	db.error_free(&failed)
	os.close(held)
	kept, read_err := os.read_entire_file(TO, context.temp_allocator)
	testing.expectf(t, read_err == nil && string(kept) == "the log", "the target after a failed rename: %q (%v)", string(kept), read_err)
	// Once the handle is gone the rename goes through and replaces it.
	done := vfs.ops.rename(vfs, FROM, TO)
	testing.expectf(t, db.error_ok(done), "rename: %s", done.message)
	db.error_free(&done)
	moved, _ := os.read_entire_file(TO, context.temp_allocator)
	testing.expect_value(t, string(moved), "the compacted log")
}
