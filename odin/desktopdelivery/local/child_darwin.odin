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
Child_Spawn_Facts :: struct {
	pid: posix.pid_t,
	attempted, no_spawn, launched: bool,
	setup, cleanup: dd.Error,
}

@(private)
Child_Spawn_Check :: proc(data: rawptr, executable: cstring, argv: [^]cstring) -> dd.Error

@(private)
spawn_child :: proc(exe: cstring, argv, env: [^]cstring, cwd: posix.FD, out, err: posix.FD,
                    maps: []FD_Map, check: Child_Spawn_Check = nil, data: rawptr = nil) -> Child_Spawn_Facts {
	facts := Child_Spawn_Facts{no_spawn = true}
	actions, attrs: rawptr
	if del_actions_init(&actions) != 0 {
		facts.setup = .IO
		return facts
	}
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
	when ODIN_TEST {
		if check != nil && child_test_hooks.image_setup != nil {
			configured = child_test_hooks.image_setup(cwd, out, err) && configured
		}
	}
	if !configured {
		facts.setup = .IO
	} else {
		if check != nil do facts.setup = check(data, exe, argv)
		if facts.setup == .None {
			facts.attempted = true
			result: i32
			when ODIN_TEST {
				if check != nil && child_test_hooks.image_spawn != nil {
					result = child_test_hooks.image_spawn(&facts.pid, exe, argv, env)
				} else {
					result = del_spawn(&facts.pid, exe, &actions, &attrs, argv, env)
				}
			} else {
				result = del_spawn(&facts.pid, exe, &actions, &attrs, argv, env)
			}
			facts.no_spawn = result != 0 && facts.pid == 0
			facts.launched = result == 0 && facts.pid > 0
			if !facts.launched do facts.setup = .IO
		}
	}
	free_actions := del_actions_destroy(&actions)
	free_attrs := del_attrs_destroy(&attrs) if attrs_ready else 0
	if free_actions != 0 || free_attrs != 0 do facts.cleanup = .IO
	when ODIN_TEST {
		if check != nil && child_test_hooks.image_destroy != nil {
			facts.cleanup = first_error(facts.cleanup, child_test_hooks.image_destroy())
		}
	}
	return facts
}

@(private)
Child_Stream_Facts :: struct {
	count, discarded: int,
	eof, overflow: bool,
}

@(private)
Child_Wait_Facts :: struct {
	exited, lost_custody, reaped, group_absent: bool,
	group_signalled, leader_signalled: bool,
	group_signal_error, leader_signal_error, group_probe_error, wait_error: posix.Errno,
	status, code: i32,
}

@(private = "file")
read_capture :: proc(fd: ^posix.FD, output: []u8, count: ^int, stream: ^Child_Stream_Facts, image: bool, discard := false) -> (dd.Error, dd.Error) {
	if fd^ < 0 do return .None, .None
	buf: [4096]u8
	limit := len(buf)
	if image && discard {
		limit = min(limit, len(output) - stream.discarded)
		if limit == 0 do return .None, .None
	}
	n: int
	why: posix.Errno
	when ODIN_TEST {
		if image && child_test_hooks.image_read != nil {
			n, why = child_test_hooks.image_read(fd^, buf[:limit])
		} else {
			n = posix.read(fd^, raw_data(buf[:]), uint(limit))
			if n < 0 do why = posix.errno()
		}
	} else {
		n = posix.read(fd^, raw_data(buf[:]), uint(limit))
		if n < 0 do why = posix.errno()
	}
	if n == 0 {
		stream.eof = true
		closed := close_reader(fd)
		if image && closed != .None do return .IO, closed
		return closed, .None
	}
	if n < 0 do return (.None if why == .EAGAIN || why == .EINTR else .IO), .None
	if n > limit do return .IO, .None
	if discard {
		if image {
			stream.discarded += n
		}
		return .None, .None
	}
	room := len(output) - count^
	if n > room {
		stream.overflow = true
		if image {
			copy(output[count^:], buf[:room])
			count^ += room
			stream.discarded = n - room
		}
		return .Bounds, .None
	}
	copy(output[count^:], buf[:n])
	count^ += n
	return .None, .None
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
		image_setup: proc(posix.FD, posix.FD, posix.FD) -> bool,
		image_spawn: proc(^posix.pid_t, cstring, [^]cstring, [^]cstring) -> i32,
		image_destroy: proc() -> dd.Error,
		image_close_writer: proc(^posix.FD) -> dd.Error,
		image_read: proc(posix.FD, []u8) -> (int, posix.Errno),
		image_poll: proc(i32) -> dd.Error,
		image_clock: proc() -> u64,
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
verify_group_absent :: proc(pid: posix.pid_t, last_error: ^posix.Errno) -> dd.Error {
	start := group_tick()
	for {
		// The leader was reaped. The number may now refer to another group.
		why := signal_child(-pid, .NONE)
		last_error^ = why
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
finish_child :: proc(pid: posix.pid_t, aborting: bool, facts: ^Child_Wait_Facts, code: ^i32) -> dd.Error {
	if pid <= 0 do return .Recovery_Required
	cleanup: dd.Error
	owned := !facts.lost_custody && pid > 1
	if !owned {
		cleanup = .Recovery_Required
	} else {
		// Until reap the leader still pins the private group ID.
		facts.group_signalled = true
		why := signal_child(-pid, .SIGKILL)
		facts.group_signal_error = why
		if why != .NONE && why != .ESRCH && !(why == .EPERM && facts.exited) do cleanup = .Recovery_Required
		if aborting && !facts.exited {
			facts.leader_signalled = true
			direct := signal_child(pid, .SIGKILL)
			facts.leader_signal_error = direct
			if direct != .NONE && direct != .ESRCH do cleanup = .Recovery_Required
		}
	}
	for {
		reaped, status, why := reap_child(pid)
		if reaped < 0 && why == .EINTR do continue
		facts.wait_error = why
		facts.status = status
		if why != .NONE || reaped != pid || !(posix.WIFEXITED(status) || posix.WIFSIGNALED(status)) {
			return .Recovery_Required
		}
		facts.reaped = true
		if posix.WIFEXITED(status) do code^ = posix.WEXITSTATUS(status)
		break
	}
	if !owned do return cleanup
	finality := verify_group_absent(pid, &facts.group_probe_error)
	facts.group_absent = finality == .None
	return first_error(cleanup, finality)
}

@(private = "file")
close_reader :: proc(fd: ^posix.FD) -> dd.Error {
	when ODIN_TEST {
		if child_test_hooks.close_reader != nil do return child_test_hooks.close_reader(fd)
	}
	return close_end(fd)
}

@(private = "file")
observe_custody :: proc(pid: posix.pid_t, facts: ^Child_Wait_Facts) -> dd.Error {
	observed, why := observe_child(pid)
	if why == .NONE && observed == pid {
		facts.exited = true
	} else if (why != .NONE && why != .EINTR) || (why == .NONE && observed != 0) {
		facts.lost_custody = true
	}
	return .Recovery_Required if facts.lost_custody else .None
}

@(private)
Child_Stop :: proc(rawptr) -> (dd.Error, i32)

@(private = "file")
poll_child :: proc(descriptors: ^[2]posix.FD, delay: i32, image: bool) -> dd.Error {
	when ODIN_TEST {
		if image && child_test_hooks.image_poll != nil do return child_test_hooks.image_poll(delay)
	}
	polls := [2]posix.pollfd{{fd = descriptors[0], events = {.IN}}, {fd = descriptors[1], events = {.IN}}}
	if posix.poll(raw_data(polls[:]), 2, delay) < 0 && posix.errno() != .EINTR do return .IO
	return .None
}

@(private)
drain_child_core :: proc(workspace: ^Workspace, pid: posix.pid_t, timeout: time.Duration,
                         descriptors: ^[2]posix.FD, buffers: [2][]u8, streams: ^[2]Child_Stream_Facts,
                         facts: ^Child_Wait_Facts, first: dd.Error, stop: Child_Stop = nil,
                         data: rawptr = nil, capture: ^Child_Streams = nil) -> (dd.Error, dd.Error) {
	err := first
	image := stop != nil
	if pid <= 0 {
		_ = close_reader(&descriptors[0])
		_ = close_reader(&descriptors[1])
		return first_error(err, .Recovery_Required), .Recovery_Required
	}
	start := time.tick_now()
	counts := [2]^int{&streams[0].count, &streams[1].count}
	code := &facts.code
	if capture != nil {
		// Legacy callbacks borrow the capture throughout reads and cleanup.
		counts = {&capture.nout, &capture.nerr}
		code = &capture.code
	}
	cleanup: dd.Error
	if image && err != .None {
		// Setup and writer-close failures still need an exact ownership
		// observation before destructive cleanup of a reported child.
		_ = observe_custody(pid, facts)
	}
	if image && pid <= 1 do err = first_error(err, .Recovery_Required)
	for err == .None {
		for &fd, i in descriptors^ {
			read_error, closed := read_capture(&fd, buffers[i], counts[i], &streams[i], image)
			err = first_error(err, read_error)
			cleanup = first_error(cleanup, closed)
		}
		err = first_error(err, observe_custody(pid, facts))
		done := facts.exited && descriptors[0] < 0 && descriptors[1] < 0
		if err != .None do break
		delay: i32 = 20
		if image {
			err, delay = stop(data)
		} else if !done {
			if cancelled(workspace) {
				err = .Cancelled
			} else if time.tick_since(start) >= timeout {
				err = .Timeout
			}
		}
		if err != .None || done do break
		err = poll_child(descriptors, delay, image)
	}
	cleanup = first_error(cleanup, finish_child(pid, err != .None, facts, code))
	if err != .None {
		rounds := len(buffers[0]) / 4096
		for _ in 0..<rounds {
			if descriptors[0] < 0 && descriptors[1] < 0 do break
			for &fd, i in descriptors^ {
				read_error, closed := read_capture(&fd, buffers[i], counts[i], &streams[i], image, true)
				cleanup = first_error(cleanup, first_error(read_error, closed))
			}
		}
		if descriptors[0] >= 0 || descriptors[1] >= 0 do cleanup = first_error(cleanup, .Recovery_Required)
	}
	cleanup = first_error(cleanup, close_reader(&descriptors[0]))
	cleanup = first_error(cleanup, close_reader(&descriptors[1]))
	return err, cleanup
}

@(private)
drain_child :: proc(workspace: ^Workspace, pid: posix.pid_t, timeout: time.Duration, descriptors: ^[2]posix.FD, capture: ^Child_Streams, first: dd.Error) -> (dd.Error, dd.Error) {
	streams: [2]Child_Stream_Facts
	facts: Child_Wait_Facts
	return drain_child_core(workspace, pid, timeout, descriptors, {capture.out[:], capture.err[:]}, &streams, &facts, first, nil, nil, capture)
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
		spawn := spawn_child(program, arguments, raw_data(vars[:]), cwd, out[1], errors[1], maps)
		if spawn.launched {
			pid, err = spawn.pid, spawn.cleanup
		} else {
			err = spawn.setup
		}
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
