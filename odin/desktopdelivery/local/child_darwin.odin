#+build darwin
package deliverylocal

import "core:strings"
import "core:sys/posix"
import "core:time"
import dd ".."

foreign import delivery_spawn_lib "system:c"
@(default_calling_convention = "c")
foreign delivery_spawn_lib {
	@(private = "file", link_name = "posix_spawn")
	del_spawn :: proc(pid: ^posix.pid_t, path: cstring, actions, attrs: ^rawptr, argv, env: [^]cstring) -> i32 ---
	@(private = "file", link_name = "posix_spawn_file_actions_init")
	del_actions_init :: proc(actions: ^rawptr) -> i32 ---
	@(private = "file", link_name = "posix_spawn_file_actions_destroy")
	del_actions_destroy :: proc(actions: ^rawptr) -> i32 ---
	@(private = "file", link_name = "posix_spawn_file_actions_adddup2")
	del_actions_dup :: proc(actions: ^rawptr, src, dst: i32) -> i32 ---
	@(private = "file", link_name = "posix_spawn_file_actions_addopen")
	del_actions_open :: proc(actions: ^rawptr, fd: i32, path: cstring, flags: i32, mode: u16) -> i32 ---
	@(private = "file", link_name = "posix_spawn_file_actions_addfchdir_np")
	del_actions_cwd :: proc(actions: ^rawptr, fd: i32) -> i32 ---
	@(private = "file", link_name = "posix_spawnattr_init")
	del_attrs_init :: proc(attrs: ^rawptr) -> i32 ---
	@(private = "file", link_name = "posix_spawnattr_destroy")
	del_attrs_destroy :: proc(attrs: ^rawptr) -> i32 ---
	@(private = "file", link_name = "posix_spawnattr_setflags")
	del_attrs_flags :: proc(attrs: ^rawptr, flags: i16) -> i32 ---
	@(private = "file", link_name = "posix_spawnattr_setpgroup")
	del_attrs_pgroup :: proc(attrs: ^rawptr, group: posix.pid_t) -> i32 ---
	@(private = "file", link_name = "posix_spawnattr_setsigmask")
	del_attrs_mask :: proc(attrs: ^rawptr, mask: ^u32) -> i32 ---
	@(private = "file", link_name = "posix_spawnattr_setsigdefault")
	del_attrs_default :: proc(attrs: ^rawptr, mask: ^u32) -> i32 ---
}

@(private)
CHILD_OUTPUT_MAX :: 128 * 1024

@(private)
Child_Streams :: struct {
	out, err: [CHILD_OUTPUT_MAX]u8,
	nout, nerr: int,
	code: i32,
}

@(private)
FD_Map :: struct {
	from: posix.FD,
	into: i32,
}

@(private)
Pipe :: [2]posix.FD

@(private)
close_end :: proc(fd: ^posix.FD) -> dd.Error {
	closed := close_fd(fd^)
	fd^ = -1
	return closed
}

@(private)
close_pipe :: proc(pipe: ^Pipe) -> dd.Error {
	a := close_end(&pipe[0])
	b := close_end(&pipe[1])
	return first_error(a, b)
}

@(private)
make_pipe :: proc(pipe: ^Pipe, nonblock: bool) -> dd.Error {
	if posix.pipe((^[2]posix.FD)(pipe)) != .OK do return .IO
	for &fd in pipe^ {
		lifted := posix.FD(posix.fcntl(fd, .DUPFD_CLOEXEC, i32(10)))
		if lifted < 0 do return .IO
		closed := close_fd(fd)
		fd = lifted
		if closed != .None do return closed
	}
	if nonblock && posix.fcntl(pipe[0], .SETFL, transmute(i32)posix.O_Flags{.NONBLOCK}) < 0 do return .IO
	return .None
}

@(private)
join_path :: proc(fd: posix.FD, leaf: string, output: ^[PATH_CAP]u8) -> string {
	n := fd_path(fd, output)
	if n == 0 || !valid_leaf(leaf) || len(leaf) > len(output) - n - 2 do return ""
	output[n] = '/'
	copy(output[n+1:], leaf)
	n += len(leaf) + 1
	output[n] = 0
	return string(output[:n])
}

@(private)
spawn_child :: proc(exe: cstring, argv, env: [^]cstring, cwd: posix.FD, out, err: posix.FD, maps: []FD_Map) -> (posix.pid_t, dd.Error) {
	actions, attrs: rawptr
	if del_actions_init(&actions) != 0 do return 0, .IO
	attrs_ready := del_attrs_init(&attrs) == 0
	empty: u32
	reset := ~(u32(1) << 8 | u32(1) << 16)
	configured := attrs_ready && del_attrs_pgroup(&attrs, 0) == 0 &&
		del_attrs_mask(&attrs, &empty) == 0 && del_attrs_default(&attrs, &reset) == 0 &&
		del_attrs_flags(&attrs, 0x0002 | 0x0004 | 0x0008 | 0x4000) == 0 &&
		del_actions_cwd(&actions, i32(cwd)) == 0 &&
		del_actions_open(&actions, 0, "/dev/null", 0, 0) == 0 &&
		del_actions_dup(&actions, i32(out), 1) == 0 &&
		del_actions_dup(&actions, i32(err), 2) == 0
	for m in maps {
		configured = configured && m.from >= 10 && m.into >= 3 && m.into <= 4 &&
			del_actions_dup(&actions, i32(m.from), m.into) == 0
	}
	pid: posix.pid_t
	started := configured && del_spawn(&pid, exe, &actions, &attrs, argv, env) == 0 && pid > 0
	free_actions := del_actions_destroy(&actions)
	free_attrs := del_attrs_destroy(&attrs) if attrs_ready else 0
	if !started do return 0, .IO
	return pid, .None if free_actions == 0 && free_attrs == 0 else .IO
}

@(private)
read_capture :: proc(fd: ^posix.FD, output: []u8, size: ^int, discard := false) -> dd.Error {
	if fd^ < 0 do return .None
	buf: [4096]u8
	n := posix.read(fd^, raw_data(buf[:]), len(buf))
	if n == 0 do return close_end(fd)
	if n < 0 {
		why := posix.errno()
		return .None if why == .EAGAIN || why == .EINTR else .IO
	}
	if discard do return .None
	if n > len(output) - size^ do return .Bounds
	copy(output[size^:], buf[:n])
	size^ += n
	return .None
}

@(private)
waitable :: proc(pid: posix.pid_t) -> (bool, dd.Error) {
	observed: posix.siginfo_t
	if posix.waitid(.P_PID, posix.id_t(pid), &observed, {.EXITED, .NOWAIT, .NOHANG}) == 0 {
		return observed.si_pid == pid, .None
	}
	return false, .None if posix.errno() == .EINTR else .Recovery_Required
}

@(private)
kill_group :: proc(pid: posix.pid_t) -> dd.Error {
	// Use only a group created for this invocation. Its leader is still held
	// waitable so the numeric process ID cannot have been recycled.
	if posix.kill(-pid, .SIGKILL) == .OK || posix.errno() == .ESRCH do return .None
	return .Recovery_Required
}

@(private)
drain_child :: proc(workspace: ^Workspace, pid: posix.pid_t, timeout: time.Duration, descriptors: ^[2]posix.FD, capture: ^Child_Streams, first: dd.Error) -> (dd.Error, dd.Error) {
	err := first
	cleanup: dd.Error
	start := time.tick_now()
	lost_custody := false
	for err == .None {
		err = read_capture(&descriptors[0], capture.out[:], &capture.nout)
		err = first_error(err, read_capture(&descriptors[1], capture.err[:], &capture.nerr))
		done, observed := waitable(pid)
		if observed != .None {
			err = observed
			lost_custody = true
		}
		if err != .None || (done && descriptors[0] < 0 && descriptors[1] < 0) do break
		if cancelled(workspace) {
			err = .Cancelled
		} else if time.tick_since(start) >= timeout {
			err = .Timeout
		} else {
			polls := [2]posix.pollfd{{fd = descriptors[0], events = {.IN}}, {fd = descriptors[1], events = {.IN}}}
			if posix.poll(raw_data(polls[:]), 2, 20) < 0 && posix.errno() != .EINTR do err = .IO
		}
	}
	// A successful leader also must not leave a subprocess in its group.
	// If waitid lost custody, do not signal a numeric ID.
	if !lost_custody {
		cleanup = kill_group(pid)
		if err != .None && posix.kill(pid, .SIGKILL) != .OK && posix.errno() != .ESRCH do cleanup = .Recovery_Required
	}
	wait_status: i32
	for {
		reaped := posix.waitpid(pid, &wait_status, {})
		if reaped == pid {
			if posix.WIFEXITED(wait_status) do capture.code = posix.WEXITSTATUS(wait_status)
			break
		}
		if reaped < 0 && posix.errno() == .EINTR do continue
		cleanup = .Recovery_Required
		break
	}
	if err != .None {
		// Drain what the killed child left. The nonblocking readers have a
		// fixed byte budget even if an escaped writer is holding one open.
		for _ in 0..<CHILD_OUTPUT_MAX/4096 {
			if descriptors[0] < 0 && descriptors[1] < 0 do break
			cleanup = first_error(cleanup, read_capture(&descriptors[0], nil, nil, true))
			cleanup = first_error(cleanup, read_capture(&descriptors[1], nil, nil, true))
		}
		if descriptors[0] >= 0 || descriptors[1] >= 0 do cleanup = .Recovery_Required
	}
	cleanup = first_error(cleanup, close_end(&descriptors[0]))
	cleanup = first_error(cleanup, close_end(&descriptors[1]))
	return err, cleanup
}

@(private)
run_child :: proc(workspace: ^Workspace, executable: string, argv, env: []string, cwd: posix.FD, maps: []FD_Map, timeout: time.Duration, capture: ^Child_Streams) -> (dd.Error, dd.Error) {
	capture.nout, capture.nerr, capture.code = 0, 0, -1
	if cancelled(workspace) do return .Cancelled, .None
	if len(executable) == 0 || len(executable) >= PATH_CAP || executable[0] != '/' ||
		strings.index_byte(executable, 0) >= 0 || len(argv) == 0 || len(argv) > MAX_ARGS ||
		len(env) > 16 || cwd < 0 {return .Invalid, .None}
	args := [MAX_ARGS+1]cstring{}
	vars := [17]cstring{}
	arg_slots: [MAX_ARGS][PATH_CAP+64]u8
	env_slots: [16][PATH_CAP+64]u8
	exe: [PATH_CAP]u8
	copy(exe[:], executable)
	for text, i in argv {
		if len(text) >= len(arg_slots[i]) || strings.index_byte(text, 0) >= 0 do return .Bounds, .None
		copy(arg_slots[i][:], text)
		args[i] = cstring(raw_data(arg_slots[i][:]))
	}
	for text, i in env {
		if len(text) >= len(env_slots[i]) || strings.index_byte(text, 0) >= 0 do return .Bounds, .None
		copy(env_slots[i][:], text)
		vars[i] = cstring(raw_data(env_slots[i][:]))
	}
	out, errors := Pipe{-1, -1}, Pipe{-1, -1}
	err := make_pipe(&out, true)
	if err == .None do err = make_pipe(&errors, true)
	pid: posix.pid_t
	if err == .None {
		pid, err = spawn_child(cstring(raw_data(exe[:])), raw_data(args[:]), raw_data(vars[:]), cwd, out[1], errors[1], maps)
	}
	closed := close_end(&out[1])
	closed = first_error(closed, close_end(&errors[1]))
	if pid <= 0 {
		closed = first_error(closed, close_pipe(&out))
		closed = first_error(closed, close_pipe(&errors))
		return err, closed
	}
	readers := [2]posix.FD{out[0], errors[0]}
	primary, cleanup := drain_child(workspace, pid, timeout, &readers, capture, first_error(err, closed))
	return primary, first_error(closed, cleanup)
}
