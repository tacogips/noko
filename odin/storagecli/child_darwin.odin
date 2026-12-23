#+build darwin
package storagecli

// The fixed sibling worker and its lifetime. The worker is the file named noko-storage
// in the directory of the running host, after symlinks are resolved. It is never searched
// on PATH and never started through a shell. It gets an empty argument list, an empty
// environment and exactly the descriptors 0 to 4. Every other descriptor is closed.

import "core:c"
import "core:sys/posix"
import "core:time"

WORKER_NAME :: "noko-storage"
STOP_GRACE :: 1 * time.Second
REAP_STEP :: 2 * time.Millisecond
// Descriptors above the fixed slots are closed in the child up to this bound.
FD_CLOSE_LIMIT :: 1024

// Child slots, matching the worker contract.
SLOT_IN :: 0
SLOT_OUT :: 1
SLOT_ERR :: 2
SLOT_DIR :: 3
SLOT_CHAN :: 4

// A NUL terminated absolute path.
Path :: struct {
	text: [posix.PATH_MAX]u8,
}

// The host ends of the four pipes. A negative value is closed.
Child :: struct {
	pid:     posix.pid_t,
	live:    bool,
	in_fd:   posix.FD, // request writer, closed once the request is delivered
	out_fd:  posix.FD, // reply reader
	err_fd:  posix.FD, // slug reader
	chan_fd: posix.FD, // grant channel writer, open while authority lasts
}

Reap :: enum u8 {
	Exited,
	Running,
	Lost,
}

path_cstring :: proc(p: ^Path) -> cstring {
	return cstring(raw_data(p.text[:]))
}

// The sibling lives next to the running executable. The text is data, so a failure to
// resolve it is a plain failure to launch.
sibling_path :: proc(p: ^Path) -> bool {
	raw: [posix.PATH_MAX]u8
	size := c.uint(len(raw))
	if c_exe_path(raw_data(raw[:]), &size) != 0 {
		return false
	}
	canon: [posix.PATH_MAX]u8
	resolved := posix.realpath(cstring(raw_data(raw[:])), raw_data(canon[:]))
	if resolved == nil {
		return false
	}
	text := string(resolved)
	slash := -1
	for i := len(text) - 1; i >= 0; i -= 1 {
		if text[i] == '/' {
			slash = i
			break
		}
	}
	if slash < 0 || slash + 1 + len(WORKER_NAME) + 1 > len(p.text) {
		return false
	}
	copy(p.text[:], text[:slash + 1])
	copy(p.text[slash + 1:], WORKER_NAME)
	p.text[slash + 1 + len(WORKER_NAME)] = 0
	return true
}

// The sibling must be a regular file owned by this user or root, executable by its owner
// and writable by nobody else. Opening without following links or blocking keeps a
// planted link or fifo from being accepted. The path is trusted to its directory after
// this check, as the host trusts its own installation.
sibling_checked :: proc(path: cstring) -> bool {
	fd := posix.open(path, {.CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) {
		return false
	}
	if st.st_uid != posix.geteuid() && st.st_uid != 0 {
		return false
	}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	return mode & 0o022 == 0 && mode & 0o100 != 0
}

child_close :: proc(ch: ^Child) {
	close_fd(&ch.in_fd)
	close_fd(&ch.out_fd)
	close_fd(&ch.err_fd)
	close_fd(&ch.chan_fd)
}

// Starts the worker with the checked directory and the four pipes. The caller owns the
// returned child until child_stop or a successful child_wait. The directory descriptor
// stays open in the host.
spawn_worker :: proc(path: cstring, dir_fd: posix.FD) -> (ch: Child, ok: bool) {
	ch = Child {
		in_fd   = -1,
		out_fd  = -1,
		err_fd  = -1,
		chan_fd = -1,
	}
	// Slots 0 to 7 are the four pipes as read and write ends. Slots 8 to 12 are the lifted
	// child descriptors in child slot order. Whatever stays here closes on exit.
	held: [13]posix.FD
	for &f in held {
		f = -1
	}
	defer {
		for &f in held {
			close_fd(&f)
		}
	}
	for i in 0 ..< 4 {
		p: [2]posix.FD
		if posix.pipe(&p) != .OK {
			return ch, false
		}
		held[2 * i] = p[0]
		held[2 * i + 1] = p[1]
	}
	// Request in, reply out, slug out and the channel in are the child ends.
	held[8 + SLOT_IN] = lift_fd(held[0])
	held[8 + SLOT_OUT] = lift_fd(held[3])
	held[8 + SLOT_ERR] = lift_fd(held[5])
	held[8 + SLOT_DIR] = lift_fd(dir_fd)
	held[8 + SLOT_CHAN] = lift_fd(held[6])
	for i in 8 ..< 13 {
		if held[i] < 0 {
			return ch, false
		}
	}
	argv := [2]cstring{path, nil}
	envp := [1]cstring{nil}
	pid := posix.fork()
	if pid < 0 {
		return ch, false
	}
	if pid == 0 {
		for slot in 0 ..< 5 {
			if posix.dup2(held[8 + slot], posix.FD(slot)) < 0 {
				posix._exit(127)
			}
		}
		for fd in 5 ..< FD_CLOSE_LIMIT {
			posix.close(posix.FD(fd))
		}
		_ = posix.execve(path, raw_data(argv[:]), raw_data(envp[:]))
		posix._exit(127)
	}
	ch.pid = pid
	ch.live = true
	ch.in_fd, held[1] = held[1], -1
	ch.out_fd, held[2] = held[2], -1
	ch.err_fd, held[4] = held[4], -1
	ch.chan_fd, held[7] = held[7], -1
	for fd in ([?]posix.FD{ch.in_fd, ch.out_fd, ch.err_fd, ch.chan_fd}) {
		if !set_nonblock(fd) {
			_ = child_kill_reap(&ch)
			child_close(&ch)
			return ch, false
		}
	}
	return ch, true
}

// Kills and joins. A lost child is reported so the caller can say cleanup failed.
child_kill_reap :: proc(ch: ^Child) -> bool {
	if !ch.live {
		return true
	}
	_ = posix.kill(ch.pid, .SIGKILL)
	status: c.int
	for {
		r := c_waitpid(c.int(ch.pid), &status, 0)
		if r == c.int(ch.pid) {
			ch.live = false
			return true
		}
		if r < 0 && posix.errno() == .EINTR {
			continue
		}
		ch.live = false
		return false
	}
}

// Waits for the child to exit by itself within the budget.
child_wait :: proc(ch: ^Child, budget: time.Duration) -> (state: Reap, status: c.int) {
	if !ch.live {
		return .Lost, 0
	}
	d := deadline_after(budget)
	for {
		r := c_waitpid(c.int(ch.pid), &status, WNOHANG)
		if r == c.int(ch.pid) {
			ch.live = false
			return .Exited, status
		}
		if r < 0 && posix.errno() != .EINTR {
			ch.live = false
			return .Lost, 0
		}
		if left_ms(d) <= 0 {
			return .Running, 0
		}
		time.sleep(REAP_STEP)
	}
}

// Stops the worker. Closing its input and its channel is the cooperative request. It
// refuses further work when authority closes. A bounded grace follows and then the kill.
// Output is dropped. True means the child is joined.
child_stop :: proc(ch: ^Child) -> bool {
	close_fd(&ch.in_fd)
	close_fd(&ch.chan_fd)
	ok := true
	if ch.live {
		state, _ := child_wait(ch, STOP_GRACE)
		switch state {
		case .Exited:
		case .Running:
			ok = child_kill_reap(ch)
		case .Lost:
			ok = false
		}
	}
	close_fd(&ch.out_fd)
	close_fd(&ch.err_fd)
	return ok
}

// A normal exit with the given code.
exited_with :: proc(status: c.int, code: c.int) -> bool {
	return status & 0x7f == 0 && (status >> 8) & 0xff == code
}
