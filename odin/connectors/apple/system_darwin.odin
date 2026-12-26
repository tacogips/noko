#+build darwin
package connector_apple

import "core:c"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

// <sys/fcntl.h>: a write to a closed pipe returns EPIPE and raises no signal.
@(private)
F_SETNOSIGPIPE :: posix.FCNTL_Cmd(73)

@(private = "file")
nonblocking :: proc(fd: posix.FD) -> bool {
	flags := posix.fcntl(fd, .GETFL)
	return flags != -1 && posix.fcntl(fd, .SETFL, flags | c.int(posix.O_NONBLOCK)) != -1
}

@(private = "file")
again :: proc() -> bool {
	e := posix.errno()
	return e == .EAGAIN || e == .EINTR
}

// The calls that prepare a child, so that a test can refuse each one. The zero
// value of a member is the real call.
// lifetime: ctx is the caller's and outlives the one run.
@(private)
Child_Ops :: struct {
	ctx:   rawptr,
	pipe:  proc(ctx: rawptr) -> (reader, writer: ^os.File, err: os.Error),
	flags: proc(ctx: rawptr, step: Flag_Step, fd: posix.FD) -> bool,
	close: proc(ctx: rawptr, f: ^os.File),
	start: proc(ctx: rawptr, desc: os.Process_Desc) -> (os.Process, os.Error),
	// timeout is finite: 0 asks without waiting.
	wait:      proc(ctx: rawptr, process: os.Process, timeout: time.Duration) -> (os.Process_State, os.Error),
	kill:      proc(ctx: rawptr, process: os.Process) -> os.Error,
	reap_time: time.Duration,
	// The clock and the wait for readiness of the run's own deadline. The reap time
	// is measured on the real clock.
	now:  proc(ctx: rawptr) -> time.Tick,
	poll: proc(ctx: rawptr, fds: []posix.pollfd, ms: c.int) -> c.int,
}

// How long a killed child may take to be reaped.
@(private)
REAP_TIME :: 5 * time.Second

@(private)
Flag_Step :: enum u8 {
	No_Sigpipe,
	Nonblocking_Write,
	Nonblocking_Read,
}

@(private = "file")
child_pipe :: proc(ops: Child_Ops) -> (reader, writer: ^os.File, err: os.Error) {
	if ops.pipe != nil {return ops.pipe(ops.ctx)}
	return os.pipe()
}

@(private = "file")
child_flags :: proc(ops: Child_Ops, step: Flag_Step, fd: posix.FD) -> bool {
	if ops.flags != nil {return ops.flags(ops.ctx, step, fd)}
	if step == .No_Sigpipe {return posix.fcntl(fd, F_SETNOSIGPIPE, c.int(1)) != -1}
	return nonblocking(fd)
}

@(private = "file")
child_close :: proc(ops: Child_Ops, f: ^os.File) {
	if ops.close != nil {
		ops.close(ops.ctx, f)
		return
	}
	os.close(f)
}

@(private = "file")
child_elapsed :: proc(ops: Child_Ops, started: time.Tick) -> time.Duration {
	return time.tick_diff(started, ops.now != nil ? ops.now(ops.ctx) : time.tick_now())
}

@(private = "file")
child_poll :: proc(ops: Child_Ops, fds: []posix.pollfd, ms: c.int) -> c.int {
	if ops.poll != nil {return ops.poll(ops.ctx, fds, ms)}
	return posix.poll(raw_data(fds), posix.nfds_t(len(fds)), ms)
}

// Asks for the end of the child without waiting.
@(private = "file")
child_wait :: proc(ops: Child_Ops, process: os.Process) -> (os.Process_State, os.Error) {
	if ops.wait != nil {return ops.wait(ops.ctx, process, 0)}
	return os.process_wait(process, 0)
}

// No such child: it was reaped before and its id may name another process.
@(private = "file")
reaped_already :: proc(err: os.Error) -> bool {
	return err == os.Platform_Error(posix.Errno.ECHILD)
}

// Ends a child that the run gives up on. It is ours until a wait succeeds, so
// its id cannot name another process and it is signalled only then. False when
// its end is not confirmed within the reap time.
@(private = "file")
reap_child :: proc(ops: Child_Ops, process: os.Process) -> bool {
	_, err := child_wait(ops, process)
	if err == nil || reaped_already(err) {return true}
	// A refused kill is not the end: the child may still exit by itself.
	if ops.kill != nil {
		_ = ops.kill(ops.ctx, process)
	} else {
		_ = os.process_kill(process)
	}
	limit := ops.reap_time if ops.reap_time > 0 else REAP_TIME
	started := time.tick_now()
	for {
		_, err = child_wait(ops, process)
		if err == nil || reaped_already(err) {return true}
		if time.tick_since(started) >= limit {return false}
		time.sleep(time.Millisecond)
	}
}

// Runs one script with an empty environment. The script goes through standard
// input: an argument list is readable by other users of the Mac. Standard error
// is discarded because it can quote user text. The child stays in the caller's
// process group so that Ctrl-C reaches it. It is reaped before this returns, or
// reported as unreaped.
@(private)
native_run :: proc(ctx: rawptr, script: string, limits: Run_Limits, out: ^[dynamic]u8) -> Run_Status {
	status, _ := native_run_detailed(ctx, script, limits, out)
	return status
}

@(private)
native_run_detailed :: proc(ctx: rawptr, script: string, limits: Run_Limits, out: ^[dynamic]u8) -> (status: Run_Status, unreaped: bool) {
	return native_run_with((^Native)(ctx), Child_Ops{}, script, limits, out)
}

@(private)
native_run_with :: proc(n: ^Native, ops: Child_Ops, script: string, limits: Run_Limits, out: ^[dynamic]u8) -> (Run_Status, bool) {
	deadline := limits.timeout
	when MUTANT == "deadline_ignored" {deadline = time.Hour}
	child_in, to_child, in_err := child_pipe(ops)
	if in_err != nil {return .Setup, false}
	from_child, child_out, out_err := child_pipe(ops)
	if out_err != nil {
		child_close(ops, child_in)
		child_close(ops, to_child)
		return .Setup, false
	}
	defer child_close(ops, from_child)
	write_fd, read_fd := posix.FD(os.fd(to_child)), posix.FD(os.fd(from_child))
	input_open := true
	defer if input_open {child_close(ops, to_child)}

	ready := child_flags(ops, .No_Sigpipe, write_fd) && child_flags(ops, .Nonblocking_Write, write_fd) && child_flags(ops, .Nonblocking_Read, read_fd)
	started := ops.now != nil ? ops.now(ops.ctx) : time.tick_now()
	process: os.Process
	start_err: os.Error
	if ready {
		empty: [1]string
		desc := os.Process_Desc {
			command = {n.program, "-l", "JavaScript", "-"},
			env     = empty[:0],
			stdin   = child_in,
			stdout  = child_out,
		}
		if ops.start != nil {
			process, start_err = ops.start(ops.ctx, desc)
		} else {
			process, start_err = os.process_start(desc)
		}
	}
	child_close(ops, child_in)
	child_close(ops, child_out)
	if !ready {return .Setup, false}
	if start_err != nil {return .Launch, false}

	status := Run_Status.Ok
	sent := 0
	buf: [32768]u8
	reading: for {
		left := deadline - child_elapsed(ops, started)
		if left <= 0 {
			status = .Timeout
			break
		}
		fds := [2]posix.pollfd{{fd = read_fd, events = {.IN}}, {fd = write_fd if input_open else -1, events = {.OUT}}}
		wait := c.int(min(time.duration_milliseconds(left), 1000)) + 1
		ready_count := child_poll(ops, fds[:], wait)
		if ready_count < 0 && posix.errno() != .EINTR {
			status = .Failed
			break
		}
		if ready_count <= 0 {continue}
		// Readiness that comes late is not transferred.
		if child_elapsed(ops, started) >= deadline {
			status = .Timeout
			break
		}
		if input_open && fds[1].revents != {} {
			remaining: int = len(script) - sent
			wrote := posix.write(write_fd, raw_data(script[sent:]), uint(remaining))
			if wrote > 0 {sent += int(wrote)}
			if sent == len(script) || (wrote < 0 && !again()) {
				child_close(ops, to_child)
				input_open = false
			}
		}
		if fds[0].revents != {} {
			got := posix.read(read_fd, raw_data(buf[:]), len(buf))
			switch {
			case got > 0:
				if len(out) + int(got) > limits.output {
					status = .Too_Large
					break reading
				}
				if count, err := append(out, ..buf[:got]); err != nil || count != int(got) {
					status = .Memory
					break reading
				}
			case got == 0:
				break reading
			case !again():
				status = .Failed
				break reading
			}
		}
	}

	for status == .Ok {
		state, err := child_wait(ops, process)
		if err == nil {
			// Exited and reaped, so nothing is signalled. A late end is no success.
			if child_elapsed(ops, started) >= deadline {return .Timeout, false}
			return .Ok if state.success && sent == len(script) else .Failed, false
		}
		if reaped_already(err) {return .Failed, false}
		if err != os.General_Error.Timeout && err != os.Platform_Error(posix.Errno.EINTR) {
			status = .Failed
		} else if child_elapsed(ops, started) >= deadline {
			status = .Timeout
		} else {
			time.sleep(time.Millisecond)
		}
	}
	return status, !reap_child(ops, process)
}

// How long standard input has to end.
@(private)
LOAD_TIME :: 30 * time.Second

// The longest single wait for input, so that a held back stop is seen soon after it.
@(private = "file")
LOAD_STEP_MS :: 100

// The calls of one load that can be replaced, the zero value of each is the real
// one. stream supplies the flag and mask calls and their ctx.
// lifetime: stream.ctx is the test's, for the one call.
@(private)
Load_Ops :: struct {
	stream: Stream_Ops,
	// The borrowed descriptor that "-" reads. nil is standard input.
	input:  Maybe(posix.FD),
	read:   proc(ctx: rawptr, fd: posix.FD, into: []u8) -> (n: int, err: posix.Errno),
	now:    proc(ctx: rawptr) -> time.Tick,
	budget: time.Duration, // 0 is LOAD_TIME
	// Closes the owned descriptor of a named file. False is a refused close.
	close:  proc(ctx: rawptr, fd: posix.FD) -> bool,
}

@(private = "file")
load_elapsed :: proc(ops: Load_Ops, started: time.Tick) -> time.Duration {
	return time.tick_diff(started, ops.now != nil ? ops.now(ops.stream.ctx) : time.tick_now())
}

@(private = "file")
load_read :: proc(ops: Load_Ops, fd: posix.FD, into: []u8) -> (int, posix.Errno) {
	if ops.read != nil {return ops.read(ops.stream.ctx, fd, into)}
	n := posix.read(fd, raw_data(into), len(into))
	return int(n), n < 0 ? posix.errno() : .NONE
}

// Appends what fd has until its end. budget 0 is a regular file, which never
// waits for a writer; any other bounds the whole transfer.
@(private = "file")
load_all :: proc(ops: Load_Ops, fd: posix.FD, limit: int, budget: time.Duration, out: ^[dynamic]u8) -> Run_Status {
	started := ops.now != nil ? ops.now(ops.stream.ctx) : time.tick_now()
	buf: [32768]u8
	for {
		left: time.Duration
		if budget > 0 {
			left = budget - load_elapsed(ops, started)
			if left <= 0 {return .Timeout}
			if stop_pending() {return .Failed}
		}
		n, err := load_read(ops, fd, buf[:])
		switch {
		case n == 0:
			// An end that comes late is no end of the body.
			return .Timeout if budget > 0 && load_elapsed(ops, started) >= budget else .Ok
		case n > 0:
			if len(out) + n > limit {return .Too_Large}
			if count, append_err := append(out, ..buf[:n]); append_err != nil || count != n {return .Memory}
		case err == .EINTR: // bounded by the budget
		case err == .EAGAIN && budget > 0:
			fds := [1]posix.pollfd{{fd = fd, events = {.IN}}}
			// The result is not used: the next read says what the stream has.
			_ = posix.poll(raw_data(fds[:]), 1, c.int(min(time.duration_milliseconds(left), LOAD_STEP_MS)) + 1)
		case: return .Failed
		}
	}
}

// Standard input is borrowed: it is made nonblocking for the transfer and its
// flags are the caller's again on every exit, also when SIGINT or SIGTERM arrive,
// which are held back until then. It is never closed.
@(private = "file")
load_input :: proc(ops: Load_Ops, fd: posix.FD, limit: int, out: ^[dynamic]u8) -> Run_Status {
	held, before: posix.sigset_t
	posix.sigemptyset(&held)
	if posix.sigaddset(&held, .SIGINT) != .OK || posix.sigaddset(&held, .SIGTERM) != .OK {return .Setup}
	if !stream_mask(ops.stream, .BLOCK, &held, &before) {return .Setup}

	status := Run_Status.Setup
	changed := false
	flags, read := stream_control(ops.stream, fd, .GETFL)
	if read {
		_, changed = stream_control(ops.stream, fd, .SETFL, flags | c.int(posix.O_NONBLOCK))
		confirmed := false
		if changed {
			now, ok := stream_control(ops.stream, fd, .GETFL)
			confirmed = ok && now & c.int(posix.O_NONBLOCK) != 0
		}
		// Without the flag only input that cannot stall is read.
		if confirmed || never_stalls(fd) {status = load_all(ops, fd, limit, ops.budget > 0 ? ops.budget : LOAD_TIME, out)}
	}
	restored := true
	if changed {_, restored = stream_control(ops.stream, fd, .SETFL, flags)}
	if !stream_mask(ops.stream, .SETMASK, &before, nil) {restored = false}
	return status if restored else .Failed
}

// Reads a regular file, or standard input for "-". A pipe or device by name is
// refused, because opening one can wait for ever.
@(private)
native_load_with :: proc(ops: Load_Ops, path: string, limit: int, out: ^[dynamic]u8) -> Run_Status {
	if path == "-" {return load_input(ops, ops.input.? or_else posix.FD(posix.STDIN_FILENO), limit, out)}
	cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {return .Memory}
	fd := posix.open(cpath, {.CLOEXEC, .NONBLOCK})
	if fd < 0 {return .Failed}
	status := Run_Status.Failed
	info: posix.stat_t
	if posix.fstat(fd, &info) == .OK && posix.S_ISREG(info.st_mode) {status = load_all(ops, fd, limit, 0, out)}
	// Closed once and not again: a body is used only when the close succeeded,
	// and an earlier failure is the one that is reported.
	closed := ops.close != nil ? ops.close(ops.stream.ctx, fd) : posix.close(fd) == .OK
	return .Failed if status == .Ok && !closed else status
}

@(private)
native_load :: proc(ctx: rawptr, path: string, limit: int, out: ^[dynamic]u8) -> Run_Status {
	return native_load_with({}, path, limit, out)
}

// Opens a file that only full disk access can read. It never asks and reads nothing.
@(private)
native_probe :: proc(ctx: rawptr) -> Access {
	n := (^Native)(ctx)
	if !strings.has_prefix(n.home, "/") {return .Undetermined}
	path, err := strings.concatenate({n.home, "/Library/Application Support/com.apple.TCC/TCC.db"}, context.temp_allocator)
	if err != nil {return .Undetermined}
	cpath, cerr := strings.clone_to_cstring(path, context.temp_allocator)
	if cerr != nil {return .Undetermined}
	fd := posix.open(cpath, {.CLOEXEC, .NONBLOCK})
	if fd >= 0 {
		posix.close(fd)
		return .Granted
	}
	e := posix.errno()
	return .Denied if e == .EPERM || e == .EACCES else .Undetermined
}
