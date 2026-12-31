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
	if n == 0 do return close_reader(fd)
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

// Test overrides are scoped to the synchronous caller's thread. Production
// uses the Darwin calls below, including immediate errno capture.
when ODIN_TEST {
	@(private)
	Child_Test_Hooks :: struct {
		observe: proc(posix.pid_t) -> (posix.pid_t, posix.Errno),
		signal: proc(posix.pid_t, posix.Signal) -> posix.Errno,
		reap: proc(posix.pid_t) -> (posix.pid_t, i32, posix.Errno),
		tick: proc() -> time.Tick,
		sleep: proc(time.Duration),
		close_reader: proc(^posix.FD) -> dd.Error,
		invocation: proc(^cstring, ^[^]cstring),
	}

	@(private, thread_local)
	child_test_hooks: Child_Test_Hooks
}

@(private)
observe_child :: proc(pid: posix.pid_t) -> (posix.pid_t, posix.Errno) {
	when ODIN_TEST {
		if child_test_hooks.observe != nil do return child_test_hooks.observe(pid)
	}
	info: posix.siginfo_t
	if posix.waitid(.P_PID, posix.id_t(pid), &info, {.EXITED, .NOWAIT, .NOHANG}) == 0 {
		return info.si_pid, .NONE
	}
	return 0, posix.errno()
}

@(private)
signal_child :: proc(pid: posix.pid_t, signal: posix.Signal) -> posix.Errno {
	when ODIN_TEST {
		if child_test_hooks.signal != nil do return child_test_hooks.signal(pid, signal)
	}
	if posix.kill(pid, signal) == .OK do return .NONE
	return posix.errno()
}

@(private)
reap_child :: proc(pid: posix.pid_t) -> (posix.pid_t, i32, posix.Errno) {
	when ODIN_TEST {
		if child_test_hooks.reap != nil do return child_test_hooks.reap(pid)
	}
	status: i32
	reaped := posix.waitpid(pid, &status, {})
	if reaped < 0 do return reaped, status, posix.errno()
	return reaped, status, .NONE
}

@(private)
group_tick :: proc() -> time.Tick {
	when ODIN_TEST {
		if child_test_hooks.tick != nil do return child_test_hooks.tick()
	}
	return time.tick_now()
}

@(private)
group_sleep :: proc(delay: time.Duration) {
	when ODIN_TEST {
		if child_test_hooks.sleep != nil {
			child_test_hooks.sleep(delay)
			return
		}
	}
	time.sleep(delay)
}

@(private)
GROUP_PROBE_BUDGET :: 5 * time.Second
@(private)
GROUP_PROBE_INTERVAL :: 20 * time.Millisecond

@(private = "file")
verify_group_absent :: proc(pid: posix.pid_t) -> dd.Error {
	start := group_tick()
	for {
		// The leader was reaped. The number may now refer to another group.
		why := signal_child(-pid, .NONE)
		#partial switch why {
		case .ESRCH:
			return .None if time.tick_diff(start, group_tick()) < GROUP_PROBE_BUDGET else .Recovery_Required
		case .NONE, .EPERM, .EINTR:
		case: return .Recovery_Required
		}
		remaining := GROUP_PROBE_BUDGET - time.tick_diff(start, group_tick())
		if remaining <= 0 do return .Recovery_Required
		group_sleep(min(remaining, GROUP_PROBE_INTERVAL))
		if time.tick_diff(start, group_tick()) >= GROUP_PROBE_BUDGET do return .Recovery_Required
	}
}

@(private = "file")
finish_child :: proc(pid: posix.pid_t, aborting, exited, lost_custody: bool, capture: ^Child_Streams) -> dd.Error {
	cleanup: dd.Error
	owned := !lost_custody && pid > 1
	if !owned {
		cleanup = .Recovery_Required
	} else {
		// The unreaped leader still pins the private group ID. Darwin can
		// deny a group kill when only a zombie remains. Require finality below.
		why := signal_child(-pid, .SIGKILL)
		if why != .NONE && why != .ESRCH && !(why == .EPERM && exited) do cleanup = .Recovery_Required
		if aborting && !exited {
			direct := signal_child(pid, .SIGKILL)
			if direct != .NONE && direct != .ESRCH do cleanup = .Recovery_Required
		}
	}
	for {
		reaped, status, why := reap_child(pid)
		if reaped < 0 && why == .EINTR do continue
		if why != .NONE || reaped != pid || !(posix.WIFEXITED(status) || posix.WIFSIGNALED(status)) {
			return .Recovery_Required
		}
		if posix.WIFEXITED(status) do capture.code = posix.WEXITSTATUS(status)
		break
	}
	if !owned do return cleanup
	finality := verify_group_absent(pid)
	return first_error(cleanup, finality)
}

@(private = "file")
close_reader :: proc(fd: ^posix.FD) -> dd.Error {
	when ODIN_TEST {
		if child_test_hooks.close_reader != nil do return child_test_hooks.close_reader(fd)
	}
	return close_end(fd)
}

@(private)
drain_child :: proc(workspace: ^Workspace, pid: posix.pid_t, timeout: time.Duration, descriptors: ^[2]posix.FD, capture: ^Child_Streams, first: dd.Error) -> (dd.Error, dd.Error) {
	err := first
	// Never pass a non-child selector to waitpid, or a reserved selector to kill.
	if pid <= 0 {
		_ = close_reader(&descriptors[0])
		_ = close_reader(&descriptors[1])
		return first_error(err, .Recovery_Required), .Recovery_Required
	}
	start := time.tick_now()
	exited, lost_custody := false, false
	for err == .None {
		err = read_capture(&descriptors[0], capture.out[:], &capture.nout)
		err = first_error(err, read_capture(&descriptors[1], capture.err[:], &capture.nerr))
		observed, why := observe_child(pid)
		if why == .NONE && observed == pid {
			exited = true
		} else if (why != .NONE && why != .EINTR) || (why == .NONE && observed != 0) {
			err = first_error(err, .Recovery_Required)
			lost_custody = true
		}
		if err != .None || (exited && descriptors[0] < 0 && descriptors[1] < 0) do break
		if cancelled(workspace) {
			err = .Cancelled
		} else if time.tick_since(start) >= timeout {
			err = .Timeout
		} else {
			polls := [2]posix.pollfd{{fd = descriptors[0], events = {.IN}}, {fd = descriptors[1], events = {.IN}}}
			if posix.poll(raw_data(polls[:]), 2, 20) < 0 && posix.errno() != .EINTR do err = .IO
		}
	}
	cleanup := finish_child(pid, err != .None, exited, lost_custody, capture)
	if err != .None {
		// Drain what the killed child left. The nonblocking readers have a
		// fixed byte budget even if an escaped writer is holding one open.
		for _ in 0..<CHILD_OUTPUT_MAX/4096 {
			if descriptors[0] < 0 && descriptors[1] < 0 do break
			cleanup = first_error(cleanup, read_capture(&descriptors[0], nil, nil, true))
			cleanup = first_error(cleanup, read_capture(&descriptors[1], nil, nil, true))
		}
		if descriptors[0] >= 0 || descriptors[1] >= 0 do cleanup = first_error(cleanup, .Recovery_Required)
	}
	cleanup = first_error(cleanup, close_reader(&descriptors[0]))
	cleanup = first_error(cleanup, close_reader(&descriptors[1]))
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
		program, arguments := cstring(raw_data(exe[:])), raw_data(args[:])
		when ODIN_TEST {
			if child_test_hooks.invocation != nil do child_test_hooks.invocation(&program, &arguments)
		}
		pid, err = spawn_child(program, arguments, raw_data(vars[:]), cwd, out[1], errors[1], maps)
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
