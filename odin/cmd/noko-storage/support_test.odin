#+test
#+build darwin
package main

// Shared helpers for the worker unit tests. The worker reads its grant channel from the fixed
// descriptor 4, so every test that touches a descriptor takes one lock. Tests use private
// pipes and, for the effect tests, one private temporary directory. They start no process
// and touch no other file, no environment and no endpoint.

import "core:c"
import "core:sync"
import "core:sys/posix"
import "core:time"
import objectfs "../../../vendor/soko/odin/objectfs"

test_fd_lock: sync.Mutex

short_deadline :: proc() -> Deadline {
	return deadline_after(30 * time.Millisecond)
}

live_deadline :: proc() -> Deadline {
	return deadline_after(time.Hour)
}

// A deadline that has already passed.
spent_deadline :: proc() -> Deadline {
	return deadline_after(0)
}

shut :: proc(fd: ^c.int) {
	if fd^ >= 0 {
		objectfs.sys_close(fd^)
		fd^ = -1
	}
}

// A private pipe whose read end is nonblocking, as the worker sets up its own streams.
test_pipe :: proc() -> (rd, wr: c.int, ok: bool) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK {
		return -1, -1, false
	}
	rd = c.int(fds[0])
	wr = c.int(fds[1])
	if !set_nonblocking(rd) {
		shut(&rd)
		shut(&wr)
		return -1, -1, false
	}
	return rd, wr, true
}

// Puts the read end of a fresh pipe on the grant descriptor. The caller holds the lock.
// It fails when descriptor 4 is already taken, so a test never disturbs a foreign stream.
open_grant_pipe :: proc() -> (wr: c.int, ok: bool) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK {
		return -1, false
	}
	rd := c.int(fds[0])
	wr = c.int(fds[1])
	if wr == GRANT_FD {
		// The fresh pipe's own write end sits on the grant slot. Move it to a spare
		// descriptor, then release the original owned slot for the read end.
		spare := c.int(posix.dup(posix.FD(wr)))
		if spare < 0 {
			shut(&rd)
			shut(&wr)
			return -1, false
		}
		objectfs.sys_close(wr)
		wr = spare
	}
	if rd != GRANT_FD {
		if objectfs.sys_fcntl(GRANT_FD, F_GETFL) >= 0 {
			shut(&rd)
			shut(&wr)
			return -1, false
		}
		if posix.dup2(posix.FD(rd), posix.FD(GRANT_FD)) < 0 {
			shut(&rd)
			shut(&wr)
			return -1, false
		}
		shut(&rd)
	}
	if !set_nonblocking(GRANT_FD) {
		objectfs.sys_close(GRANT_FD)
		shut(&wr)
		return -1, false
	}
	return wr, true
}

close_grant_pipe :: proc(wr: ^c.int) {
	objectfs.sys_close(GRANT_FD)
	shut(wr)
}
