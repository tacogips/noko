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
	send, receive: px.FD,
	started: time.Tick,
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

// On failure child still owns every process or stream it acquired.
@(private)
helper_start :: proc(child: ^Effect_Child, path: cstring, cwd: px.FD, hash: string) -> Status {
	request_pipe, ok := pipe_for_helper()
	if !ok {return .Native}
	defer effect_close(&request_pipe[0])
	defer effect_close(&request_pipe[1])
	out, have_out := pipe_for_helper()
	if !have_out {return .Native}
	defer effect_close(&out[0])
	defer effect_close(&out[1])
	if px.fcntl(request_pipe[1], F_SETNOSIGPIPE, c.int(1)) < 0 ||
	   px.fcntl(request_pipe[1], .SETFL, c.int(px.O_NONBLOCK)) < 0 ||
	   px.fcntl(out[0], .SETFL, c.int(px.O_NONBLOCK)) < 0 {return .Native}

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
	if !effect_alive(child.started) {return .Timeout}
	argv, env := [2]cstring{path, nil}, [1]cstring{nil}
	if effect_spawn(&child.pid, path, &actions, &attributes, raw_data(argv[:]), raw_data(env[:])) != 0 {
		child.pid = 0
		return .App
	}
	child.send, request_pipe[1] = request_pipe[1], -1
	child.receive, out[0] = out[0], -1
	close_in := effect_close(&request_pipe[0])
	close_out := effect_close(&out[1])
	if !close_in || !close_out {return .Native}
	if !live_helper(child.pid, path, hash) {return .App}
	if !effect_alive(child.started) {return .Timeout}
	if px.kill(child.pid, .SIGCONT) != .OK {return .App}
	return .Ok
}

// Release the original process group before reaping its leader, while its
// group identifier still belongs to this invocation.
@(private)
helper_stop :: proc(child: ^Effect_Child) -> (confirmed, closed: bool) {
	closed_in := effect_close(&child.send)
	closed_out := effect_close(&child.receive)
	closed = closed_in && closed_out
	if child.pid <= 0 {return true, closed}
	_ = px.kill(-child.pid, .SIGTERM)
	_ = px.kill(child.pid, .SIGCONT)
	time.sleep(300 * time.Millisecond)
	_ = px.kill(-child.pid, .SIGKILL)
	started := time.tick_now()
	for time.tick_since(started) < REAP_TIME {
		result := px.waitpid(child.pid, nil, {.NOHANG})
		if result == child.pid {
			child.pid = 0
			return true, closed
		}
		if result < 0 && px.errno() != .EINTR {break}
		time.sleep(time.Millisecond)
	}
	return false, closed
}

// One complete response includes EOF and a successful exit under the deadline.
// WNOWAIT keeps the group identity reserved until any descendants are stopped.
@(default_calling_convention = "c")
foreign apple_libc {
	@(private, link_name = "waitid")
	effect_waitid :: proc(kind: c.int, id: u32, info: ^px.siginfo_t, options: c.int) -> c.int ---
}

@(private)
helper_finish :: proc(child: ^Effect_Child) -> Status {
	if !effect_close(&child.send) {return .Native}
	extra: [1]u8
	count, status := effect_transfer(child.receive, extra[:], false, child.started)
	if status != .Ok {return status}
	if count != 0 || !effect_close(&child.receive) {return .Native}
	for effect_alive(child.started) {
		info: px.siginfo_t
		// P_PID, WEXITED | WNOHANG | WNOWAIT.
		result := effect_waitid(1, u32(child.pid), &info, 0x04 | 0x01 | 0x20)
		if result != 0 {
			if px.errno() == .EINTR {continue}
			return .Native
		}
		if info.si_pid == child.pid {
			_ = px.kill(-child.pid, .SIGKILL)
			end: c.int
			for {
				reaped := px.waitpid(child.pid, &end, {.NOHANG})
				if reaped < 0 && px.errno() == .EINTR {continue}
				if reaped != child.pid {return .Native}
				child.pid = 0
				return .Ok if end == 0 && effect_alive(child.started) else .Native
			}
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
	_, status := effect_transfer(child.send, start[:], true, child.started)
	if status != .Ok {return status}
	_, end := effect_transfer(child.send, rest, true, child.started)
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
