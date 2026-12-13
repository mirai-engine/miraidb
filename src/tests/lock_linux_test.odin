#+build linux
package tests

import "core:os"
import "core:sys/posix"
import "core:testing"

import db "../engine"

// A connection in a write transaction holds RESERVED on the SQLite file. A
// traditional fcntl lock belongs to the process, and closing any descriptor of
// the file, which a read of the whole file or another connection's mirror
// does, dropped it: a real SQLite could then take the lock and commit beside
// this writer. The range locks are open file description locks on Linux, so
// they stay (AUDIT-14 D-8). The probe is a lock of its own description, which
// conflicts with either kind, even inside this process.
@(test)
test_closing_another_descriptor_keeps_the_sqlite_locks :: proc(t: ^testing.T) {
	path := "_test_ofd_locks.db"
	os.remove(path)
	defer remove_db_files(path)
	if !testing.expect(t, db.sqlite_create_empty_file(path)) do return
	conn, open_err := db.embed_open(path)
	if !testing.expectf(t, db.error_ok(open_err), "open: %s", open_err.message) do return
	defer db.embed_close(conn)
	for sql in ([?]string{"CREATE TABLE t (id INTEGER PRIMARY KEY)", "BEGIN", "INSERT INTO t VALUES (1)"}) {
		err := db.embed_exec(conn, sql)
		testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message)
		db.error_free(&err)
	}
	defer {
		err := db.embed_exec(conn, "ROLLBACK")
		db.error_free(&err)
	}
	other := posix.open("_test_ofd_locks.db", {.RDWR})
	if !testing.expect(t, other >= 0) do return
	posix.close(other)

	probe := posix.open("_test_ofd_locks.db", {.RDWR})
	if !testing.expect(t, probe >= 0) do return
	defer posix.close(probe)
	request := posix.flock {
		l_type  = .WRLCK,
		l_start = 0x4000_0001, // SQLite's RESERVED byte (os.h)
		l_len   = 1,
	}
	// F_OFD_SETLK: a lock of the probe's own description.
	taken := posix.fcntl(probe, posix.FCNTL_Cmd(37), &request) == 0
	testing.expect(t, !taken, "RESERVED was free after another descriptor of the file closed")
}
