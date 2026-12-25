#+build darwin
package connector_host

// The bounded write of the process sink. A caller stream is borrowed: it is made
// nonblocking only for one write, every wait is bounded by a deadline, and SIGINT,
// SIGTERM and SIGPIPE cannot end the process while its flags are changed. Flags and
// dispositions are the caller's again on return.

import "core:c"
import "core:sys/posix"
import "core:time"

foreign import output_libc "system:c"

@(private)
Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(default_calling_convention = "c")
foreign output_libc {
	@(private, link_name = "poll")
	output_poll :: proc(fds: ^Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
}

@(private) SIGTERM :: 15
@(private) POLLOUT :: c.short(0x4)
@(private) O_NONBLOCK :: c.int(0x0004)
// Time one whole object or diagnostic may take to leave.
@(private) OUTPUT_TIME :: 10 * time.Second
// The longest single wait, so a stop is seen soon after it.
@(private) OUTPUT_STEP_MS :: 100
// Attempts at an interrupted restoration of the flags.
@(private) RESTORE_TRIES :: 16

// What is being written. A result of a stopped run is not delivered. The diagnostic
// that says so still gets to a reader that is ready for it.
@(private)
Output_Kind :: enum u8 {
	Result,
	Diagnostic,
}

// The calls of one write, nil except in tests; ctx is theirs.
@(private)
Write_Ops :: struct {
	write:   proc(ctx: rawptr, fd: c.int, data: []u8) -> (n: int, err: posix.Errno),
	wait:    proc(ctx: rawptr, fd: c.int, ms: int),
	stopped: proc(ctx: rawptr) -> bool,
	ctx:     rawptr, // lifetime: the test's, for the one call
}

@(private)
output_write :: proc(ops: Write_Ops, fd: c.int, data: []u8) -> (int, posix.Errno) {
	if ops.write != nil {return ops.write(ops.ctx, fd, data)}
	n := cli_write(fd, raw_data(data), c.size_t(len(data)))
	return int(n), n < 0 ? posix.errno() : .NONE
}

@(private)
output_wait :: proc(ops: Write_Ops, fd: c.int, ms: int) {
	if ops.wait != nil {
		ops.wait(ops.ctx, fd, ms)
		return
	}
	p := Pollfd{fd = fd, events = POLLOUT}
	_ = output_poll(&p, 1, c.int(ms))
}

@(private)
output_stopped :: proc(ops: Write_Ops) -> bool {
	if ops.stopped != nil {return ops.stopped(ops.ctx)}
	return sigint_latched()
}

// The loop on a descriptor that is already nonblocking, under one deadline. A stop ends
// a result before its next write, the first included. It ends a diagnostic only where
// the write would have to wait.
@(private)
write_until :: proc(fd: c.int, data: []u8, budget: time.Duration, kind: Output_Kind, ops: Write_Ops) -> bool {
	start := time.tick_now()
	done := 0
	for done < len(data) {
		left := budget - time.tick_since(start)
		if left <= 0 {return false}
		if kind == .Result && output_stopped(ops) {return false}
		n, err := output_write(ops, fd, data[done:])
		if n > 0 {
			done += n
			continue
		}
		if n == 0 {return false}
		#partial switch err {
		case .EINTR: // the deadline above bounds a storm
		case .EAGAIN:
			if output_stopped(ops) {return false}
			ms := int((left + time.Millisecond - 1) / time.Millisecond)
			output_wait(ops, fd, min(ms, OUTPUT_STEP_MS))
		case:
			return false
		}
	}
	return true
}

@(private)
flags_restore :: proc(fd: c.int, flags: c.int) -> bool {
	for _ in 0 ..< RESTORE_TRIES {
		if posix.fcntl(posix.FD(fd), .SETFL, flags) >= 0 {return true}
		if posix.errno() != .EINTR {return false}
	}
	return false
}

// All of data, or false: a partial write, a stall past the budget, a lost reader, a
// stop (see write_until) or a failed restoration. Nothing is retried after a failure.
@(private)
write_bounded :: proc(fd: c.int, data: []u8, budget: time.Duration, kind: Output_Kind, ops := Write_Ops{}) -> bool {
	signals := [3]c.int{SIGPIPE, SIGINT, SIGTERM}
	old: [3]Sigaction
	held := 0
	ok := true
	for sig, i in signals {
		act := Sigaction {
			handler = i == 0 ? SIG_IGN : transmute(uintptr)on_sigint,
		}
		if cli_sigaction(sig, &act, &old[i]) != 0 {
			ok = false
			break
		}
		held = i + 1
	}
	// Without that protection nothing is changed or written.
	if ok {
		flags := c.int(posix.fcntl(posix.FD(fd), .GETFL))
		ok = flags >= 0 && posix.fcntl(posix.FD(fd), .SETFL, flags | O_NONBLOCK) >= 0
		if ok {
			ok = write_until(fd, data, budget, kind, ops)
			if !flags_restore(fd, flags) {ok = false}
		}
	}
	for held > 0 {
		held -= 1
		if cli_sigaction(signals[held], &old[held], nil) != 0 {ok = false}
	}
	return ok
}
