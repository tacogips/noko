#+build darwin
package storagecli

// The fixed sibling worker and its lifetime. The worker is the file named noko-storage
// in the directory of the running host, after symlinks are resolved. It is never searched
// on PATH and never started through a shell. It gets an empty argument list, an empty
// environment and exactly the descriptors 0 to 4: the spawn closes every other one
// by default, whatever its number.

import "core:c"
import "core:sys/posix"
import "core:time"

WORKER_NAME :: "noko-storage"
STOP_GRACE :: 1 * time.Second
REAP_STEP :: 2 * time.Millisecond
// Darwin: only what a file action names is inherited.
@(private = "file")
SPAWN_CLOEXEC_DEFAULT :: c.short(0x4000)

foreign import spawn_system "system:System"

// The signatures match the declarations of odin/tui.
@(default_calling_convention = "c")
foreign spawn_system {
	@(private = "file", link_name = "posix_spawn")
	c_spawn :: proc(pid: ^c.int, path: cstring, actions: ^rawptr, attr: ^rawptr, argv: [^]cstring, envp: [^]cstring) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_init")
	c_actions_init :: proc(actions: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_destroy")
	c_actions_destroy :: proc(actions: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_adddup2")
	c_actions_dup2 :: proc(actions: ^rawptr, from, to: c.int) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_init")
	c_attr_init :: proc(attr: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_destroy")
	c_attr_destroy :: proc(attr: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_setflags")
	c_attr_flags :: proc(attr: ^rawptr, flags: c.short) -> c.int ---
}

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

child_close :: proc(ch: ^Child) -> bool {
	ok := true
	for fd in ([?]^posix.FD{&ch.in_fd, &ch.out_fd, &ch.err_fd, &ch.chan_fd}) {
		ok = close_fd(fd) && ok
	}
	return ok
}

// The system calls that start a worker, so that each can be made to fail in a test.
Spawn_System :: struct {
	ctx:      rawptr,
	pipe:     proc(ctx: rawptr, ends: ^[2]posix.FD) -> bool, // both close on exec
	lift:     proc(ctx: rawptr, fd: posix.FD) -> posix.FD, // above the slots, -1 on failure
	spawn:    proc(ctx: rawptr, path: cstring, slots: [5]posix.FD) -> (pid: posix.pid_t, ok: bool),
	nonblock: proc(ctx: rawptr, fd: posix.FD) -> bool,
	close:    proc(ctx: rawptr, fd: posix.FD),
	reap:     proc(ctx: rawptr, ch: ^Child), // kills and joins
}

@(private = "file")
system_pipe :: proc(_: rawptr, ends: ^[2]posix.FD) -> bool {
	made: [2]posix.FD
	if posix.pipe(&made) != .OK {
		return false
	}
	for fd in made {
		if posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC)) < 0 {
			posix.close(made[0])
			posix.close(made[1])
			return false
		}
	}
	ends^ = made
	return true
}

// The sources are above the slots, so no dup2 overwrites a later source.
@(private = "file")
system_spawn :: proc(_: rawptr, path: cstring, slots: [5]posix.FD) -> (pid: posix.pid_t, ok: bool) {
	actions, attr: rawptr
	if c_actions_init(&actions) != 0 {
		return 0, false
	}
	defer c_actions_destroy(&actions)
	if c_attr_init(&attr) != 0 {
		return 0, false
	}
	defer c_attr_destroy(&attr)
	if c_attr_flags(&attr, SPAWN_CLOEXEC_DEFAULT) != 0 {
		return 0, false
	}
	for source, slot in slots {
		if c_actions_dup2(&actions, c.int(source), c.int(slot)) != 0 {
			return 0, false
		}
	}
	argv := [2]cstring{path, nil}
	envp := [1]cstring{nil}
	made: c.int
	if c_spawn(&made, path, &actions, &attr, raw_data(argv[:]), raw_data(envp[:])) != 0 || made <= 0 {
		return 0, false
	}
	return posix.pid_t(made), true
}

system_spawner :: proc() -> Spawn_System {
	return {
		pipe = system_pipe,
		lift = proc(_: rawptr, fd: posix.FD) -> posix.FD {return lift_fd(fd)},
		spawn = system_spawn,
		nonblock = proc(_: rawptr, fd: posix.FD) -> bool {return set_nonblock(fd)},
		close = proc(_: rawptr, fd: posix.FD) {posix.close(fd)},
		reap = proc(_: rawptr, ch: ^Child) {_ = child_kill_reap(ch)},
	}
}

// Starts the worker with the checked directory and the four pipes. The caller owns the
// returned child until child_stop or a successful child_wait. The directory descriptor
// stays open in the host. On failure nothing is left open or running.
spawn_worker :: proc(path: cstring, dir_fd: posix.FD) -> (ch: Child, ok: bool) {
	return spawn_worker_with(system_spawner(), path, dir_fd)
}

spawn_worker_with :: proc(system: Spawn_System, path: cstring, dir_fd: posix.FD) -> (ch: Child, ok: bool) {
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
		for f in held {
			if f >= 0 {
				system.close(system.ctx, f)
			}
		}
	}
	for i in 0 ..< 4 {
		p: [2]posix.FD
		if !system.pipe(system.ctx, &p) {
			return ch, false
		}
		held[2 * i] = p[0]
		held[2 * i + 1] = p[1]
	}
	// Request in, reply out, slug out and the channel in are the child ends.
	sources: [5]posix.FD
	sources[SLOT_IN] = held[0]
	sources[SLOT_OUT] = held[3]
	sources[SLOT_ERR] = held[5]
	sources[SLOT_DIR] = dir_fd
	sources[SLOT_CHAN] = held[6]
	slots: [5]posix.FD
	for source, slot in sources {
		held[8 + slot] = system.lift(system.ctx, source)
		if held[8 + slot] < 0 {
			return ch, false
		}
		slots[slot] = held[8 + slot]
	}
	pid, spawned := system.spawn(system.ctx, path, slots)
	if !spawned {
		return ch, false
	}
	ch.pid = pid
	ch.live = true
	ch.in_fd, held[1] = held[1], -1
	ch.out_fd, held[2] = held[2], -1
	ch.err_fd, held[4] = held[4], -1
	ch.chan_fd, held[7] = held[7], -1
	for fd in ([?]posix.FD{ch.in_fd, ch.out_fd, ch.err_fd, ch.chan_fd}) {
		if !system.nonblock(system.ctx, fd) {
			system.reap(system.ctx, &ch)
			for end in ([?]^posix.FD{&ch.in_fd, &ch.out_fd, &ch.err_fd, &ch.chan_fd}) {
				system.close(system.ctx, end^)
				end^ = -1
			}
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
child_stop :: proc(ch: ^Child, check_close := false) -> bool {
	input_closed := close_fd(&ch.in_fd)
	grant_closed := close_fd(&ch.chan_fd)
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
	reply_closed := close_fd(&ch.out_fd)
	err_closed := close_fd(&ch.err_fd)
	return ok && (!check_close || (input_closed && grant_closed && reply_closed && err_closed))
}

// A normal exit with the given code.
exited_with :: proc(status: c.int, code: c.int) -> bool {
	return status & 0x7f == 0 && (status >> 8) & 0xff == code
}
