#+build darwin
package mediatool

import "core:c"
import "core:crypto/sha2"
import "core:strings"
import "core:mem"
import px "core:sys/posix"
import "core:time"

foreign import apple_process_libc "system:c"

@(default_calling_convention = "c")
foreign apple_process_libc {
	@(private, link_name = "posix_spawn")
	apple_spawn :: proc(pid: ^px.pid_t, path: cstring, actions, attrs: ^rawptr, args, env: [^]cstring) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_init")
	apple_actions_init :: proc(actions: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_destroy")
	apple_actions_destroy :: proc(actions: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_adddup2")
	apple_actions_dup :: proc(actions: ^rawptr, source, target: c.int) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_addopen")
	apple_actions_open :: proc(actions: ^rawptr, fd: c.int, path: cstring, flags: c.int, mode: u16) -> c.int ---
	@(private, link_name = "posix_spawnattr_init")
	apple_attr_init :: proc(attrs: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_destroy")
	apple_attr_destroy :: proc(attrs: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_setflags")
	apple_attr_flags :: proc(attrs: ^rawptr, flags: c.short) -> c.int ---
	@(private, link_name = "posix_spawnattr_setsigmask")
	apple_attr_mask :: proc(attrs: ^rawptr, mask: ^u32) -> c.int ---
	@(private, link_name = "posix_spawnattr_setsigdefault")
	apple_attr_default :: proc(attrs: ^rawptr, mask: ^u32) -> c.int ---
}

@(private)
Apple_Child :: struct {
	pid: px.pid_t,
	input: px.FD,
	output: [3]px.FD, // stdout, stderr, control evidence
	status: c.int,
}

@(private)
apple_close :: proc(fd: ^px.FD) -> bool {
	value := fd^
	fd^ = -1
	return value < 0 || px.close(value) == .OK
}

@(private)
apple_close_child :: proc(child: ^Apple_Child) -> bool {
	closed := apple_close(&child.input)
	for &fd in child.output {
		success := apple_close(&fd)
		closed &= success
	}
	return closed
}

@(private)
apple_pipe :: proc(fds: ^[2]px.FD) -> bool {
	pair: [2]px.FD
	if px.pipe(&pair) != .OK {return false}
	usable := true
	for fd, i in pair {
		fds[i] = px.FD(px.fcntl(fd, .DUPFD_CLOEXEC, c.int(6)))
		closed := px.close(fd) == .OK
		usable &= fds[i] >= 6 && closed
	}
	return usable
}

@(private)
apple_start :: proc(path: cstring, argv, env: []cstring, budget: Apple_Budget,
                     child: ^Apple_Child, attempt: px.FD = -1, lock: px.FD = -1) -> bool {
	child^ = {input = -1, output = {-1, -1, -1}}
	version_only := attempt < 0
	pipes := [4][2]px.FD{{-1, -1}, {-1, -1}, {-1, -1}, {-1, -1}}
	defer for &pair in pipes {for &fd in pair {_ = apple_close(&fd)}}
	count := 2 if version_only else 4
	for &pair in pipes[:count] {
		if !apple_pipe(&pair) {return false}
	}
	for i in 0 ..< min(count, 3) {
		if px.fcntl(pipes[i][0], .SETFL, transmute(c.int)px.O_Flags{.NONBLOCK}) < 0 {return false}
	}
	attrs, actions: rawptr
	if apple_attr_init(&attrs) != 0 {return false}
	defer _ = apple_attr_destroy(&attrs)
	if apple_actions_init(&actions) != 0 {return false}
	defer _ = apple_actions_destroy(&actions)
	mask: u32
	reset := u32(1) << (u32(px.Signal.SIGPIPE) - 1)
	if apple_attr_mask(&attrs, &mask) != 0 || apple_attr_default(&attrs, &reset) != 0 ||
	   apple_attr_flags(&attrs, 0x4000 | 0x0004 | 0x0008) != 0 {return false}
	if apple_actions_dup(&actions, c.int(pipes[0][1]), 1) != 0 ||
	   apple_actions_dup(&actions, c.int(pipes[1][1]), 2) != 0 {return false}
	if version_only {
		if apple_actions_open(&actions, 0, "/dev/null", 0, 0) != 0 {return false}
	} else {
		if attempt < 6 || lock < 6 ||
		   apple_actions_dup(&actions, c.int(pipes[3][0]), 0) != 0 ||
		   apple_actions_dup(&actions, c.int(attempt), 3) != 0 ||
		   apple_actions_dup(&actions, c.int(lock), 4) != 0 ||
		   apple_actions_dup(&actions, c.int(pipes[2][1]), 5) != 0 {return false}
	}
	if !apple_live(budget) || apple_spawn(&child.pid, path, &actions, &attrs, raw_data(argv), raw_data(env)) != 0 ||
	   child.pid <= 0 {return false}
	ok := true
	for i in 0 ..< min(count, 3) {
		child.output[i], pipes[i][0] = pipes[i][0], -1
		closed := apple_close(&pipes[i][1])
		ok &= closed
	}
	if !version_only {
		child.input, pipes[3][1] = pipes[3][1], -1
		closed := apple_close(&pipes[3][0])
		ok &= closed
	}
	// A false result after spawn still transfers the PID. The caller must reap.
	return ok
}

@(private)
Apple_Pipe_Buffer :: struct {
	bytes: []u8,
	used: int,
	invalid: bool,
}

@(private)
apple_drain :: proc(fd: ^px.FD, buf: ^Apple_Pipe_Buffer) -> bool {
	rest := buf.bytes[buf.used:]
	extra: [1]u8
	full := len(rest) == 0
	if full {rest = extra[:]}
	n := px.read(fd^, raw_data(rest), len(rest))
	if n == 0 {
		closed := apple_close(fd)
		buf.invalid |= !closed
		return closed
	}
	if n < 0 {
		retry := px.errno() == .EINTR || px.errno() == .EAGAIN
		buf.invalid |= !retry
		return retry
	}
	if n > len(rest) || full {
		buf.invalid = true
		return false
	}
	buf.used += int(n)
	return true
}

@(private)
apple_wait :: proc(child: ^Apple_Child, blocking := false) -> bool {
	if child.pid == 0 {return true}
	options: px.Wait_Flags = {} if blocking else {.NOHANG}
	for {
		waited := px.waitpid(child.pid, &child.status, options)
		if waited == child.pid {
			child.pid = 0
			return true
		}
		if waited == 0 || px.errno() != .EINTR {return false}
	}
}

@(private)
apple_kill_and_reap :: proc(child: ^Apple_Child) -> bool {
	if child.pid <= 0 {return true}
	kill := px.kill(child.pid, .SIGKILL) == .OK || px.errno() == .ESRCH
	reaped := apple_wait(child, true)
	return kill && reaped
}

// Poll all pipes together, including when one buffer is full. Even a zero
// cap requires an EOF check to distinguish an empty stream from overflow.
@(private)
apple_pump :: proc(child: ^Apple_Child, buffers: ^[3]Apple_Pipe_Buffer, budget: Apple_Budget,
                    authorize: proc(rawptr, ^Apple_Child, []u8, Apple_Budget) -> bool = nil,
                    opaque: rawptr = nil) -> Outcome {
	for apple_live(budget) {
		fds: [3]px.pollfd
		active := false
		for fd, i in child.output {
			fds[i] = {fd = fd, events = {.IN}}
			active |= fd >= 0
		}
		done := apple_wait(child)
		if done && !active {
			return .Ok if px.WIFEXITED(child.status) && px.WEXITSTATUS(child.status) == 0 else .Failed
		}
		n := px.poll(raw_data(fds[:]), 3, 20)
		if n < 0 {
			if px.errno() == .EINTR {continue}
			return .Failed
		}
		for fd, i in fds {
			if fd.revents == {} {continue}
			if fd.revents & {.ERR, .NVAL} != {} {
				buffers[i].invalid = true
				return .Failed
			}
			if !apple_drain(&child.output[i], &buffers[i]) {return .Failed}
		}
		if authorize != nil && !authorize(opaque, child, buffers[2].bytes[:buffers[2].used], budget) {return .Failed}
	}
	return .Stopped
}

@(private)
Apple_Control :: struct {
	request: ^Apple_Request,
	authorized: bool,
}

@(private)
apple_authorize :: proc(ctx: rawptr, child: ^Apple_Child, bytes: []u8, budget: Apple_Budget) -> bool {
	control := (^Apple_Control)(ctx)
	if control.authorized || len(bytes) < APPLE_PREPARED_SIZE {return true}
	if len(bytes) != APPLE_PREPARED_SIZE || !apple_prepared(control.request, bytes) {return false}
	allow: [17]u8
	allow[0] = 1
	copy(allow[1:], control.request.nonce[:])
	control.authorized = apple_write_bytes(child.input, allow[:], budget)
	return control.authorized
}

@(private)
apple_snapshot_hash :: proc(input: []u8, budget: Apple_Budget) -> [32]u8 {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for offset := 0; offset < len(input); {
		if !apple_live(budget) {return {}}
		next := min(offset + 65536, len(input))
		sha2.update(&hash, input[offset:next])
		offset = next
	}
	result: [32]u8
	sha2.final(&hash, result[:])
	return result
}

@(private)
apple_guest :: proc(b: ^Apple_Local_Binding, op: Apple_Operation, call: Call, input: []u8,
                    budget: Apple_Budget, arena: mem.Allocator) -> Capture {
	if len(input) == 0 || len(input) > 64 * 1024 * 1024 {return {}}
	digest := apple_snapshot_hash(input, budget)
	if digest == {} {return {outcome = .Stopped}}
	req := Apple_Request{operation = op, call = call, input_size = len(input), resources = b.profile.resources}
	for kind in Apple_File {req.hashes[int(kind)] = b.pins[kind]}
	req.hashes[5] = digest
	path, path_err := strings.clone_to_cstring(b.paths[.Helper], arena)
	if path_err != nil {return {outcome = .Failed}}
	attempt: Apple_Attempt
	reserved := apple_reserve(b.root, &attempt, budget)
	if !reserved {
		_ = apple_close_attempt(&attempt)
		return {outcome = .Refused}
	}
	result := apple_guest_attempt(b, &attempt, &req, path, input, budget, arena)
	if attempt.record.phase != .Possibly_Live && !apple_clean_attempt(&attempt) {
		result = {outcome = .Uncertain}
	}
	if !apple_close_attempt(&attempt) {return {outcome = .Uncertain}}
	return result
}

@(private)
apple_guest_attempt :: proc(b: ^Apple_Local_Binding, attempt: ^Apple_Attempt, req: ^Apple_Request, path: cstring,
                            input: []u8, budget: Apple_Budget, arena: mem.Allocator) -> Capture {
	if !apple_stage_file(attempt, b, .Kernel, "kernel", 2, budget) ||
	   !apple_stage_file(attempt, b, .Init, "init.ext4", 3, budget) ||
	   !apple_stage_file(attempt, b, .Root, "root.ext4", 4, budget) ||
	   !apple_stage_input(attempt, input, req.hashes[5], budget) ||
	   !apple_manifest_save(attempt, budget) || !apple_sync(attempt.dir) ||
	   !apple_measure_bound(b, .CLI, budget) || !apple_measure_bound(b, .Helper, budget) ||
	   !apple_helper_signed(b.paths[.Helper]) {return {outcome = .Refused if apple_live(budget) else .Stopped}}
	for kind in Apple_File {
		if !apple_stat_bound(b, kind, budget) {return {outcome = .Refused}}
	}
	remaining := time.tick_diff(time.tick_now(), budget.deadline) / time.Millisecond
	if remaining < 1 {return {outcome = .Stopped}}
	req.milliseconds = u32(min(remaining, time.Duration(req.resources.timeout_seconds) * 1000))
	req.nonce = attempt.record.nonce
	encoded: [APPLE_WIRE_BODY + 4]u8
	if !apple_request(req, &encoded) {return {outcome = .Refused}}
	out, out_err := make([]u8, int(apple_wire_read(encoded[245:249])), arena)
	if out_err != nil {return {outcome = .Failed}}
	err, err_err := make([]u8, int(apple_wire_read(encoded[249:253])), arena)
	if err_err != nil {return {outcome = .Failed}}
	evidence: [APPLE_EVIDENCE_SIZE]u8
	buffers := [3]Apple_Pipe_Buffer{{bytes = out}, {bytes = err}, {bytes = evidence[:]}}
	argv := [2]cstring{path, nil}
	envp := [1]cstring{nil}
	child: Apple_Child
	started := apple_start(path, argv[:], envp[:], budget, &child, attempt.dir, attempt.lock)
	control := Apple_Control{req, false}
	result := Outcome.Failed
	if started && apple_write_bytes(child.input, encoded[:], budget) {
		// Persist the possibly-live phase before the helper can create a VM.
		attempt.record.phase = .Possibly_Live
		if apple_manifest_save(attempt, budget) {
			result = apple_pump(&child, &buffers, budget, apple_authorize, &control)
		}
	}
	closed_input := apple_close(&child.input)
	teardown := Apple_Budget{deadline = time.tick_add(time.tick_now(), 5 * time.Second)}
	if child.pid > 0 || child.output != ([3]px.FD{-1, -1, -1}) {
		// Preserve cancelled/failed disposition while collecting stop evidence.
		// On an overflow, keep draining control and let EOF request shutdown.
		for i in 0 ..< 2 {
			if buffers[i].used == len(buffers[i].bytes) {_ = apple_close(&child.output[i])}
		}
		_ = apple_pump(&child, &buffers, teardown)
	}
	complete := child.pid == 0 && child.output == ([3]px.FD{-1, -1, -1})
	closed := apple_close_child(&child)
	reaped := apple_kill_and_reap(&child)
	stopped, zero := apple_terminal(req, evidence[:buffers[2].used])
	if !closed_input || !closed || !reaped {return {outcome = .Uncertain}}
	if attempt.record.phase == .Possibly_Live {
		if control.authorized && (!complete || !stopped || buffers[2].invalid) {return {outcome = .Uncertain}}
		attempt.record.phase = .Stopped
		if !apple_manifest_save(attempt, teardown) {
			attempt.record.phase = .Possibly_Live
			return {outcome = .Uncertain}
		}
	}
	if result == .Stopped || !apple_live(budget) {return {outcome = .Stopped}}
	if result != .Ok || !stopped || !zero {return {outcome = .Failed}}
	return {outcome = .Ok, stdout = out[:buffers[0].used], stderr = err[:buffers[1].used]}
}

apple_local_run :: proc(ctx: rawptr, admitted: ^Admission, call: ^Call, snapshot: []u8,
                        deadline: time.Tick, alive: proc(rawptr) -> bool, live_ctx: rawptr, a: mem.Allocator) -> Capture {
	if ctx == nil || admitted == nil || !closed_call(call) {return {}}
	b := (^Apple_Local_Binding)(ctx)
	if b.identity == {} || b.profile != admitted.profile || b.pins[.CLI] != admitted.identity.digest ||
	   admitted.version != APPLE_LOCAL_VERSION {return {}}
	deadline := deadline
	if time.tick_diff(b.deadline, deadline) > 0 {deadline = b.deadline}
	return apple_guest(b, Apple_Operation(u8(call.op)), call^, snapshot, {deadline, alive, live_ctx}, a)
}
