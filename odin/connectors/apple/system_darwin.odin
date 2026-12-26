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
	started := time.tick_now()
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
		left := deadline - time.tick_since(started)
		if left <= 0 {
			status = .Timeout
			break
		}
		fds := [2]posix.pollfd{{fd = read_fd, events = {.IN}}, {fd = write_fd if input_open else -1, events = {.OUT}}}
		wait := c.int(min(time.duration_milliseconds(left), 1000)) + 1
		ready_count := posix.poll(raw_data(fds[:]), len(fds), wait)
		if ready_count < 0 && posix.errno() != .EINTR {
			status = .Failed
			break
		}
		if ready_count <= 0 {continue}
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
			// Exited and reaped.
			return .Ok if state.success && sent == len(script) else .Failed, false
		}
		if reaped_already(err) {return .Failed, false}
		if err != os.General_Error.Timeout && err != os.Platform_Error(posix.Errno.EINTR) {
			status = .Failed
		} else if time.tick_since(started) >= deadline {
			status = .Timeout
		} else {
			time.sleep(time.Millisecond)
		}
	}
	return status, !reap_child(ops, process)
}

// Reads a regular file, or standard input for "-". A pipe or device by name is
// refused, because opening one can wait for ever.
@(private)
native_load :: proc(ctx: rawptr, path: string, limit: int, out: ^[dynamic]u8) -> Run_Status {
	fd := posix.FD(posix.STDIN_FILENO)
	named := path != "-"
	if named {
		cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
		if err != nil {return .Memory}
		fd = posix.open(cpath, {.CLOEXEC, .NONBLOCK})
		if fd < 0 {return .Failed}
	}
	defer if named {posix.close(fd)}
	info: posix.stat_t
	if named && (posix.fstat(fd, &info) != .OK || !posix.S_ISREG(info.st_mode)) {return .Failed}
	buf: [32768]u8
	for {
		got := posix.read(fd, raw_data(buf[:]), len(buf))
		if got == 0 {return .Ok}
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			return .Failed
		}
		if len(out) + int(got) > limit {return .Too_Large}
		if count, err := append(out, ..buf[:got]); err != nil || count != int(got) {return .Memory}
	}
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
