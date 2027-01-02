#+build darwin
package connector_apple

import "core:c"
import "core:crypto"
import "core:mem"
import px "core:sys/posix"
import "core:time"
foreign import apple_libc "system:c"

@(private)
Effect_Child :: struct {
	pid: px.pid_t,
	resumed: bool,
	reap_unconfirmed: bool,
	close_failed: bool,
	signal_failed: bool,
	group_pending: bool,
	send, receive: px.FD,
	peer_in, peer_out: px.FD,
	started: time.Tick,
	trace: px.FD, // used only by the signed fixture host
	fixture_fault: Fixture_Launch_Fault,
}

@(default_calling_convention = "c")
foreign apple_libc {
	@(private, link_name = "posix_spawn")
	effect_spawn :: proc(pid: ^px.pid_t, path: cstring, actions, attr: ^rawptr, argv, env: [^]cstring) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_init")
	effect_actions_init :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_destroy")
	effect_actions_destroy :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_adddup2")
	effect_actions_dup :: proc(a: ^rawptr, src, dst: px.FD) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_addopen")
	effect_actions_open :: proc(a: ^rawptr, dst: px.FD, path: cstring, flags: px.O_Flags, mode: px.mode_t) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_addfchdir_np")
	effect_actions_cwd :: proc(a: ^rawptr, fd: px.FD) -> c.int ---
	@(private, link_name = "posix_spawnattr_init")
	effect_attr_init :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_destroy")
	effect_attr_destroy :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_setflags")
	effect_attr_flags :: proc(a: ^rawptr, flags: c.short) -> c.int ---
	@(private, link_name = "posix_spawnattr_setpgroup")
	effect_attr_group :: proc(a: ^rawptr, pgid: px.pid_t) -> c.int ---
	@(private, link_name = "posix_spawnattr_setsigmask")
	effect_attr_mask :: proc(a: ^rawptr, mask: ^px.sigset_t) -> c.int ---
	@(private, link_name = "posix_spawnattr_setsigdefault")
	effect_attr_default :: proc(a: ^rawptr, mask: ^px.sigset_t) -> c.int ---
	@(private, link_name = "waitid")
	effect_waitid :: proc(kind: c.int, id: u32, info: ^px.siginfo_t, options: c.int) -> c.int ---
}

@(private)
effect_alive :: proc(started: time.Tick) -> bool {
	return !stop_pending() && time.tick_since(started) < LIST_TIMEOUT
}

@(private)
effect_close :: proc(fd: ^px.FD) -> bool {
	if fd^ < 0 {return true}
	result := px.close(fd^) == .OK
	fd^ = -1
	return result
}

// posix_spawn's close-on-exec-default flag drops all unrelated descriptors.
@(private = "file")
pipe_for_helper :: proc() -> (pipe: [2]px.FD, ok: bool) {
	if px.pipe(&pipe) != .OK {return {-1, -1}, false}
	for &fd in pipe {
		copy_fd := px.FD(px.fcntl(fd, .DUPFD_CLOEXEC, c.int(3)))
		closed := effect_close(&fd)
		fd = copy_fd
		if !closed || copy_fd < 0 {
			_ = effect_close(&pipe[0])
			_ = effect_close(&pipe[1])
			return {-1, -1}, false
		}
	}
	return pipe, true
}

@(private)
helper_close :: proc(child: ^Effect_Child, fd: ^px.FD) -> bool {
	target := fd^
	closed := effect_close(fd)
	when TEST_TRUST {
		if target >= 0 {
			injected := child.fixture_fault == .Peer_Close && fd == &child.peer_in
			// Consume the real descriptor even when reporting the injected error.
			closed = closed && !injected
			helper_trace(child, "close", i64(target), 0 if closed else 1, 1 if injected else 0)
		}
	} else {
		_ = target
	}
	child.close_failed = child.close_failed || !closed
	return closed
}

@(private = "file")
helper_signal :: proc(child: ^Effect_Child, target: px.pid_t, signal: px.Signal) -> bool {
	when TEST_TRUST {
		if signal == .SIGCONT && child.fixture_fault == .Resume {
			helper_trace(child, "signal", i64(target), i64(signal), i64(px.Errno.EPERM), 1)
			return false
		}
	}
	result := px.kill(target, signal)
	why := px.errno() if result != .OK else px.Errno.NONE
	when TEST_TRUST {helper_trace(child, "signal", i64(target), i64(signal), i64(why))}
	if signal == .SIGCONT {return why == .NONE}
	// A group consisting solely of a zombie can return EPERM on Darwin.
	// Do not infer success. Keep the negative observation until a matching
	// terminal wait and a distinct no-signal group absence check.
	if target == -child.pid && child.pid > 1 && signal == .SIGKILL && why == .EPERM {
		child.group_pending = true
		return false
	}
	ok := why == .NONE || why == .ESRCH
	child.signal_failed = child.signal_failed || !ok
	return ok
}

@(private = "file")
helper_configure :: proc(child: ^Effect_Child) -> bool {
	send := child.send
	when TEST_TRUST {
		if child.fixture_fault == .Setup {send = -1}
	}
	ok := px.fcntl(send, F_SETNOSIGPIPE, c.int(1)) >= 0 &&
	      px.fcntl(send, .SETFL, c.int(px.O_NONBLOCK)) >= 0 &&
	      px.fcntl(child.receive, .SETFL, c.int(px.O_NONBLOCK)) >= 0
	when TEST_TRUST {helper_trace(child, "setup", i64(child.pid), i64(px.errno()) if !ok else 0)}
	return ok
}

// On failure child still owns every process or stream it acquired.
@(private)
helper_start :: proc(run: ^Effect_Run, path: cstring, cwd: px.FD) -> Status {
	child := &run.child
	hash := run.policy.helper_cdhash
	request_pipe, ok := pipe_for_helper()
	if !ok {return .Native}
	defer effect_close(&request_pipe[0])
	defer effect_close(&request_pipe[1])
	out, have_out := pipe_for_helper()
	if !have_out {return .Native}
	defer effect_close(&out[0])
	defer effect_close(&out[1])
	actions, attributes: rawptr
	if effect_actions_init(&actions) != 0 {return .Native}
	defer effect_actions_destroy(&actions)
	if effect_attr_init(&attributes) != 0 {return .Native}
	defer effect_attr_destroy(&attributes)

	empty, defaults: px.sigset_t
	if px.sigemptyset(&empty) != 0 || px.sigemptyset(&defaults) != 0 ||
	   px.sigaddset(&defaults, .SIGINT) != .OK || px.sigaddset(&defaults, .SIGTERM) != .OK {return .Native}
	// CLOEXEC_DEFAULT | START_SUSPENDED | SETPGROUP | SETSIGMASK | SETSIGDEF
	flags :: 0x4000 | 0x80 | 0x02 | 0x08 | 0x04
	if effect_actions_cwd(&actions, cwd) != 0 ||
	   effect_actions_dup(&actions, request_pipe[0], 0) != 0 ||
	   effect_actions_dup(&actions, out[1], 1) != 0 ||
	   effect_actions_open(&actions, 2, "/dev/null", {.WRONLY}, {}) != 0 ||
	   effect_attr_flags(&attributes, flags) != 0 || effect_attr_group(&attributes, 0) != 0 ||
	   effect_attr_mask(&attributes, &empty) != 0 || effect_attr_default(&attributes, &defaults) != 0 {
		return .Native
	}
	if authorized := effect_authorization(run); authorized != .Ok {return authorized}
	argv, env := [2]cstring{path, nil}, [1]cstring{nil}
	pid: px.pid_t
	spawned := effect_spawn(&pid, path, &actions, &attributes, raw_data(argv[:]), raw_data(env[:]))
	if spawned == 0 && pid > 1 {
		child.pid = pid
		child.resumed = false
		child.send, request_pipe[1] = request_pipe[1], -1
		child.receive, out[0] = out[0], -1
		child.peer_in, request_pipe[0] = request_pipe[0], -1
		child.peer_out, out[1] = out[1], -1
	}
	when TEST_TRUST {
		group := px.getpgid(pid) if child.pid > 1 else 0
		helper_trace(child, "spawn", i64(child.pid), flags, i64(spawned), i64(group))
	}
	if child.pid <= 1 {return .App}
	when TEST_TRUST {
		helper_trace(child, "streams", i64(child.send), i64(child.receive), i64(child.peer_in), i64(child.peer_out))
	}
	if !helper_close(child, &child.peer_in) || !helper_close(child, &child.peer_out) {return .Native}
	if !helper_configure(child) {return .Native}
	live := live_helper(child.pid, path, hash)
	when TEST_TRUST {
		helper_trace(child, "live", i64(child.pid), 1 if live else 0)
	}
	if !live {return .App}
	when TEST_TRUST {
		if !fixture_launch_barrier(run.home_fd, child.started, "hold-suspended", "suspended-ready", "release-suspended") {
			return .Timeout
		}
	}
	if !effect_alive(child.started) {return .Timeout}
	current, valid := verified_helper(hash, run.allocator)
	bound := valid && string(current) == string(path)
	when TEST_TRUST {helper_trace(child, "binding", i64(child.pid), 1 if bound else 0)}
	if !bound {return .App}
	authorized := effect_authorization(run)
	when TEST_TRUST {helper_trace(child, "authority", i64(child.pid), 1 if authorized == .Ok else 0)}
	if authorized != .Ok {return authorized}
	if !effect_alive(child.started) {return .Timeout}
	if !helper_signal(child, child.pid, .SIGCONT) {return .App}
	child.resumed = true
	return .Ok
}

@(private = "file")
helper_reap :: proc(child: ^Effect_Child) -> (end: c.int, confirmed: bool) {
	pid := child.pid
	started := time.tick_now()
	for time.tick_since(started) < REAP_TIME {
		status: c.int
		result: px.pid_t
		why: px.Errno
		injected := false
		when TEST_TRUST {
			if child.fixture_fault == .Interrupted_Wait {
				child.fixture_fault = .None
				result, why, injected = -1, .EINTR, true
			}
		}
		if !injected {
			result = px.waitpid(pid, &status, {.NOHANG})
			if result < 0 {why = px.errno()}
		}
		terminal := result == pid && (px.WIFEXITED(status) || px.WIFSIGNALED(status))
		when TEST_TRUST {
			if terminal && child.fixture_fault == .Lost_Wait {
				// Discard the consumed wait result at the test boundary. No
				// further signal can be issued before the next wait gets ECHILD.
				helper_trace(child, "fixture-consumed-wait", i64(pid), i64(result), i64(status))
				child.fixture_fault = .None
				continue
			}
			// Empty polls add no observation; failed and completed waits do.
			if result != 0 {helper_trace(child, "wait", i64(pid), i64(result), i64(status), i64(why))}
		}
		if terminal {
			child.pid = 0
			return status, true
		}
		if (result < 0 && why != .EINTR) || (result > 0 && result != pid) {break}
		time.sleep(time.Millisecond)
	}
	// The cleanup budget ended or wait failed. Preserve the unconfirmed
	// outcome without offering another signal target to a later cleanup.
	child.pid = 0
	child.reap_unconfirmed = true
	return 0, false
}

// Once the exact leader is collected the identifier may be reused.
// Signal zero only observes existence. Never retry an actual signal here.
@(private = "file")
helper_group_confirm :: proc(child: ^Effect_Child, pid: px.pid_t, reaped: bool) -> bool {
	if !child.group_pending {return !child.signal_failed}
	child.group_pending = false
	absent := false
	if reaped && pid > 1 && child.pid == 0 {
		result := px.kill(-pid, .NONE)
		why := px.errno() if result != .OK else px.Errno.NONE
		when TEST_TRUST {helper_trace(child, "group-probe", i64(-pid), 0, i64(why))}
		absent = why == .ESRCH
	}
	child.signal_failed = child.signal_failed || !absent
	return !child.signal_failed
}

// Signal the original group while its unreaped leader still owns the ID.
@(private)
helper_stop :: proc(child: ^Effect_Child) -> (confirmed, closed, signaled: bool) {
	if child.pid > 1 {
		if child.resumed {
			helper_close(child, &child.send)
			helper_close(child, &child.receive)
			_ = helper_signal(child, -child.pid, .SIGTERM)
			when TEST_TRUST {helper_trace(child, "grace", 300)}
			time.sleep(300 * time.Millisecond)
		}
		when TEST_TRUST && MUTANT == "apple_cleanup_resume" {
			// Negative control for the previous unconditional cleanup resume.
			_ = helper_signal(child, child.pid, .SIGCONT)
		}
		_ = helper_signal(child, -child.pid, .SIGKILL)
		if !child.resumed {
			_ = helper_signal(child, child.pid, .SIGKILL)
		}
	}
	helper_close(child, &child.peer_in)
	helper_close(child, &child.peer_out)
	helper_close(child, &child.send)
	helper_close(child, &child.receive)
	closed = !child.close_failed
	pid := child.pid
	if pid > 1 {_, confirmed = helper_reap(child)} else {confirmed = !child.reap_unconfirmed}
	signaled = helper_group_confirm(child, pid, confirmed)
	return
}

// One complete response includes EOF and a successful exit under the deadline.
// NOWAIT keeps the group identity reserved until any descendants are stopped.
@(private)
helper_finish :: proc(child: ^Effect_Child) -> Status {
	if child.pid <= 1 || !child.resumed {return .Native}
	if !helper_close(child, &child.send) {return .Native}
	extra: [1]u8
	count, status := effect_transfer(child.receive, extra[:], false, child.started)
	if status != .Ok {return status}
	if count != 0 || !helper_close(child, &child.receive) {return .Native}
	for effect_alive(child.started) {
		info: px.siginfo_t
		// P_PID, WEXITED | WNOHANG | WNOWAIT.
		result := effect_waitid(1, u32(child.pid), &info, 0x04 | 0x01 | 0x20)
		if result != 0 {
			why := px.errno()
			when TEST_TRUST {helper_trace(child, "observe", i64(child.pid), i64(result), i64(why))}
			if why == .EINTR {continue}
			if why == .ECHILD {
				child.pid = 0
				child.reap_unconfirmed = true
			}
			return .Native
		}
		if info.si_pid == child.pid {
			when TEST_TRUST {helper_trace(child, "observe", i64(child.pid), i64(info.si_pid))}
			pid := child.pid
			_ = helper_signal(child, -pid, .SIGKILL)
			end, reaped := helper_reap(child)
			group := helper_group_confirm(child, pid, reaped)
			return .Ok if reaped && end == 0 && group && effect_alive(child.started) else .Native
		}
		time.sleep(time.Millisecond)
	}
	return .Timeout
}

@(private)
effect_transfer :: proc(fd: px.FD, bytes: []u8, writing: bool, started: time.Tick) -> (int, Status) {
	at := 0
	for at < len(bytes) {
		if !effect_alive(started) {return at, .Timeout}
		waiter := px.pollfd{fd = fd, events = {.OUT} if writing else {.IN}}
		ready := px.poll(&waiter, 1, 25)
		if ready < 0 {
			if px.errno() == .EINTR {continue}
			return at, .Native
		}
		if ready == 0 {continue}
		if !effect_alive(started) {return at, .Timeout}
		view := bytes[at:]
		n := px.write(fd, raw_data(view), uint(len(view))) if writing else px.read(fd, raw_data(view), uint(len(view)))
		if n > 0 {at += int(n); continue}
		if n == 0 {return at, .Ok if !writing else .Native}
		if px.errno() != .EINTR && px.errno() != .EAGAIN {return at, .Native}
	}
	return at, .Ok
}

@(private)
Wire :: struct {
	remaining: []u8,
}

@(private)
wire_u32 :: proc(w: ^Wire) -> (u32, bool) {
	if len(w.remaining) < 4 {return 0, false}
	prefix: [4]u8
	copy(prefix[:], w.remaining[:4])
	v := u32(transmute(u32be)prefix)
	w.remaining = w.remaining[4:]
	return v, true
}

@(private)
wire_text :: proc(w: ^Wire, empty := false) -> (result: string, ok: bool) {
	n := wire_u32(w) or_return
	if n > MAX_TEXT || int(n) > len(w.remaining) {return "", false}
	s := string(w.remaining[:n])
	w.remaining = w.remaining[n:]
	return s, effect_text(s, empty)
}

@(private)
wire_put :: proc(out: ^[dynamic]u8, data: []u8) -> bool {
	n, err := append(out, ..data)
	return err == nil && n == len(data)
}

@(private)
wire_put_u32 :: proc(out: ^[dynamic]u8, n: u32) -> bool {
	bytes := transmute([4]u8)(u32be(n))
	return wire_put(out, bytes[:])
}

@(private)
wire_put_bytes :: proc(out: ^[dynamic]u8, bytes: []u8) -> bool {
	return wire_put_u32(out, u32(len(bytes))) && wire_put(out, bytes)
}

@(private)
FRAME_HEAD :: 28

@(private)
wire_header :: proc(op: Operation, generation: i64) -> [FRAME_HEAD]u8 {
	head: [FRAME_HEAD]u8
	head[0], head[1] = 1, u8(op) - u8(Operation.Notes_Attachments) + 1
	crypto.rand_bytes(head[4:20])
	bytes := transmute([8]u8)(u64be(generation))
	copy(head[20:], bytes[:])
	return head
}

@(private)
wire_send :: proc(child: ^Effect_Child, head: [FRAME_HEAD]u8, rest: []u8) -> Status {
	n := transmute([4]u8)(u32be(FRAME_HEAD + len(rest)))
	start := [4 + FRAME_HEAD]u8{}
	copy(start[:4], n[:])
	header := head
	copy(start[4:], header[:])
	count, status := effect_transfer(child.send, start[:], true, child.started)
	when TEST_TRUST {helper_trace(child, "write", i64(child.send), i64(count))} else {_ = count}
	if status != .Ok {return status}
	written, end := effect_transfer(child.send, rest, true, child.started)
	when TEST_TRUST {helper_trace(child, "write", i64(child.send), i64(written))} else {_ = written}
	return end
}

@(private)
wire_receive :: proc(child: ^Effect_Child, head: [FRAME_HEAD]u8, allocator: mem.Allocator) -> (kind: u8, body: Wire, status: Status) {
	prefix: [4]u8
	n, first := effect_transfer(child.receive, prefix[:], false, child.started)
	if first != .Ok {return 0, {}, first}
	if n != len(prefix) {return 0, {}, .Native}
	size := u32(transmute(u32be)prefix)
	if size < FRAME_HEAD {return 0, {}, .Native}
	if size > MAX_OUTPUT {return 0, {}, .Too_Large}
	data, err := make([]u8, int(size), allocator)
	if err != nil {return 0, {}, .Memory}
	got, final := effect_transfer(child.receive, data, false, child.started)
	if final != .Ok {return 0, {}, final}
	if got != len(data) || data[0] != head[0] || data[1] != head[1] ||
	   data[3] != 0 || !same_header(data[:FRAME_HEAD], head) {return 0, {}, .Native}
	return data[2], {data[FRAME_HEAD:]}, .Ok
}

@(private)
same_header :: proc(bytes: []u8, header: [FRAME_HEAD]u8) -> bool {
	for value, i in header {
		if i != 2 && bytes[i] != value {return false}
	}
	return true
}
