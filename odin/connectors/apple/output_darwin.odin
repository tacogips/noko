#+build darwin
package connector_apple

// The bounded write of the finished line. A reader that stops reading cannot hold
// the command: each stream has its own time budget. The descriptor is borrowed, so
// its flags are the caller's again on return.

import "core:c"
import "core:sys/posix"
import "core:time"

// <sys/fcntl.h>
@(private)
F_GETNOSIGPIPE :: posix.FCNTL_Cmd(74)

// The calls of one write that can be replaced, the zero value of each is the real one.
// lifetime: ctx is the test's, for the one call.
@(private)
Stream_Ops :: struct {
	ctx:   rawptr,
	write: proc(ctx: rawptr, fd: posix.FD, data: []u8) -> (n: int, err: posix.Errno),
	wait:  proc(ctx: rawptr, fd: posix.FD, ms: int),
	ctl:   proc(ctx: rawptr, fd: posix.FD, cmd: posix.FCNTL_Cmd, arg: c.int) -> (value: c.int, err: posix.Errno),
	mask:  proc(ctx: rawptr, how: posix.Sig, set, old: ^posix.sigset_t) -> posix.Errno,
}

// The longest single wait, so that a held back stop is seen soon after it.
@(private = "file")
STEP_MS :: 100

// How often one interrupted flag or mask call is made before it counts as failed.
@(private)
CALL_TRIES :: 16

@(private)
stream_write :: proc(ops: Stream_Ops, fd: posix.FD, data: []u8) -> (int, posix.Errno) {
	if ops.write != nil {return ops.write(ops.ctx, fd, data)}
	n := posix.write(fd, raw_data(data), uint(len(data)))
	return int(n), n < 0 ? posix.errno() : .NONE
}

// One fcntl with an int argument. False when it failed or stayed interrupted.
@(private)
stream_control :: proc(ops: Stream_Ops, fd: posix.FD, cmd: posix.FCNTL_Cmd, arg: c.int = 0) -> (c.int, bool) {
	for _ in 0 ..< CALL_TRIES {
		value: c.int
		err: posix.Errno
		if ops.ctl != nil {
			value, err = ops.ctl(ops.ctx, fd, cmd, arg)
		} else {
			value = posix.fcntl(fd, cmd, arg)
			if value == -1 {err = posix.errno()}
		}
		if value != -1 {return value, true}
		if err != .EINTR {break}
	}
	return -1, false
}

// pthread_sigmask returns its error and leaves errno alone.
@(private = "file")
stream_mask :: proc(ops: Stream_Ops, how: posix.Sig, set, old: ^posix.sigset_t) -> bool {
	for _ in 0 ..< CALL_TRIES {
		err := ops.mask != nil ? ops.mask(ops.ctx, how, set, old) : posix.pthread_sigmask(how, set, old)
		if err == .NONE {return true}
		if err != .EINTR {break}
	}
	return false
}

@(private = "file")
stream_wait :: proc(ops: Stream_Ops, fd: posix.FD, ms: int) {
	if ops.wait != nil {
		ops.wait(ops.ctx, fd, ms)
		return
	}
	// The result is not used: the next write says what the stream can take.
	fds := [1]posix.pollfd{{fd = fd, events = {.OUT}}}
	_ = posix.poll(raw_data(fds[:]), 1, c.int(ms))
}

// Whether a blocking write to fd cannot wait for a reader: a regular file or the
// null device. What cannot be identified is neither.
@(private = "file")
never_stalls :: proc(fd: posix.FD) -> bool {
	info, null: posix.stat_t
	if posix.fstat(fd, &info) != .OK {return false}
	if posix.S_ISREG(info.st_mode) {return true}
	return posix.S_ISCHR(info.st_mode) && posix.stat("/dev/null", &null) == .OK && posix.S_ISCHR(null.st_mode) && info.st_rdev == null.st_rdev
}

@(private = "file")
stop_pending :: proc() -> bool {
	pending: posix.sigset_t
	if posix.sigpending(&pending) != .OK {return false}
	return posix.sigismember(&pending, .SIGINT) == 1 || posix.sigismember(&pending, .SIGTERM) == 1
}

// What one write has changed on the borrowed descriptor, with the value from before.
@(private = "file")
Borrowed :: struct {
	quiet, flags:         c.int,
	quiet_set, flags_set: bool,
}

// Takes the descriptor over as far as needed, records each change in b and writes.
@(private = "file")
send :: proc(ops: Stream_Ops, stream: posix.FD, data: []u8, budget: time.Duration, b: ^Borrowed) -> bool {
	quiet, quiet_read := stream_control(ops, stream, F_GETNOSIGPIPE)
	flags, flags_read := stream_control(ops, stream, .GETFL)
	if !quiet_read || !flags_read {return false}
	// A closed reader is a failed write here, not a signal that ends the process.
	if _, ok := stream_control(ops, stream, F_SETNOSIGPIPE, 1); !ok {return false}
	b.quiet, b.quiet_set = quiet, true

	confirmed := false
	if _, ok := stream_control(ops, stream, .SETFL, flags | c.int(posix.O_NONBLOCK)); ok {
		b.flags, b.flags_set = flags, true
		now, read := stream_control(ops, stream, .GETFL)
		confirmed = read && now & c.int(posix.O_NONBLOCK) != 0
	}
	// Without the flag only a sink that cannot stall is written.
	if !confirmed && !never_stalls(stream) {return false}

	started := time.tick_now()
	sent := 0
	for sent < len(data) {
		left := budget - time.tick_since(started)
		if left <= 0 || stop_pending() {return false}
		n, err := stream_write(ops, stream, data[sent:])
		switch {
		case n > 0: sent += n
		case err == .EAGAIN: stream_wait(ops, stream, int(min(time.duration_milliseconds(left), STEP_MS)) + 1)
		case err == .EINTR: // bounded by the budget
		case: return false
		}
	}
	return true
}

// Writes all of data to fd within budget. False when the reader is gone or stalls,
// a stop arrives, or the descriptor or signal mask cannot be given back as it was;
// part or all of data may then have left.
@(private)
write_stream :: proc(fd: int, data: []u8, budget: time.Duration, ops := Stream_Ops{}) -> bool {
	stream := posix.FD(fd)
	// SIGINT and SIGTERM are held back while the flags are changed, so that a stop
	// cannot leave the caller's stream nonblocking. They arrive on the way out.
	held, before: posix.sigset_t
	posix.sigemptyset(&held)
	if posix.sigaddset(&held, .SIGINT) != .OK || posix.sigaddset(&held, .SIGTERM) != .OK {return false}
	if !stream_mask(ops, .BLOCK, &held, &before) {return false}

	b: Borrowed
	delivered := send(ops, stream, data, budget, &b)

	// Every step is tried, in this order, whatever an earlier one did.
	flags_back, quiet_back := true, true
	if b.flags_set {_, flags_back = stream_control(ops, stream, .SETFL, b.flags)}
	if b.quiet_set {_, quiet_back = stream_control(ops, stream, F_SETNOSIGPIPE, b.quiet)}
	mask_back := stream_mask(ops, .SETMASK, &before, nil)
	return delivered && flags_back && quiet_back && mask_back
}
