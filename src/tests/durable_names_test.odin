package tests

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
