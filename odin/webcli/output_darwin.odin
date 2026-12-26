#+build darwin
package webcli

// Standard output and error. A reader that stops must not stall the host, so
// every write is nonblocking: under one time budget, or with no wait at all for
// a warning. No signal handler is installed and the descriptor flags are put
// back.

import "core:c"
import "core:sys/posix"
import "core:time"

@(private)
OUTPUT_BUDGET :: 5 * time.Second

// What one nonblocking write needs. elapsed is the time since the write began.
@(private)
Output_Ops :: struct {
	user:      rawptr,
	get_flags: proc(user: rawptr, fd: i32) -> (flags: c.int, ok: bool),
	set_flags: proc(user: rawptr, fd: i32, flags: c.int) -> bool,
	write:     proc(user: rawptr, fd: i32, data: []u8) -> (wrote: int, err: posix.Errno),
	// Waits for room for at most left. False when the wait itself failed.
	ready:     proc(user: rawptr, fd: i32, left: time.Duration) -> bool,
	elapsed:   proc(user: rawptr) -> time.Duration,
}

@(private = "file")
Send :: #type proc(ops: Output_Ops, fd: i32, data: []u8) -> bool

// Success means that every byte was taken before the budget ran out. A wait is
// offered what is left after the refused write, never more.
@(private = "file")
send_all :: proc(ops: Output_Ops, fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		if ops.elapsed(ops.user) >= OUTPUT_BUDGET {return false}
		wrote, err := ops.write(ops.user, fd, data[done:])
		switch {
		case wrote > 0: done += wrote
		case wrote < 0 && err == .EINTR:
		case wrote < 0 && err == .EAGAIN:
			// poll counts whole milliseconds, so a smaller rest has expired.
			left := OUTPUT_BUDGET - ops.elapsed(ops.user)
			if left < time.Millisecond || !ops.ready(ops.user, fd, left) {return false}
		case: return false
		}
	}
	return ops.elapsed(ops.user) < OUTPUT_BUDGET
}

// Writes what the descriptor takes at once. A refusal or an interrupt ends it.
@(private = "file")
send_now :: proc(ops: Output_Ops, fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		wrote, _ := ops.write(ops.user, fd, data[done:])
		if wrote <= 0 {return false}
		done += wrote
	}
	return true
}

// True only when send succeeded and the flags are as they were. Nothing is
// written when the descriptor cannot be made nonblocking.
@(private = "file")
nonblocking :: proc(ops: Output_Ops, fd: i32, data: []u8, send: Send) -> bool {
	flags, known := ops.get_flags(ops.user, fd)
	if !known {return false}
	nonblock := transmute(c.int)posix.O_Flags{.NONBLOCK}
	changed := flags & nonblock == 0
	if changed && !ops.set_flags(ops.user, fd, flags | nonblock) {return false}
	sent := send(ops, fd, data)
	if changed && !ops.set_flags(ops.user, fd, flags) {return false}
	return sent
}

@(private)
write_bounded :: proc(ops: Output_Ops, fd: i32, data: []u8) -> bool {
	return nonblocking(ops, fd, data, send_all)
}

// Never waits and never reads the clock: for a line that must not delay the
// caller.
@(private)
write_now :: proc(ops: Output_Ops, fd: i32, data: []u8) -> bool {
	return nonblocking(ops, fd, data, send_now)
}

// lifetime: since is borrowed and must outlive every use of the returned ops.
@(private)
fd_output_ops :: proc(since: ^time.Tick) -> Output_Ops {
	return {
		user = since,
		get_flags = proc(user: rawptr, fd: i32) -> (flags: c.int, ok: bool) {
			flags = posix.fcntl(posix.FD(fd), .GETFL)
			return flags, flags >= 0
		},
		set_flags = proc(user: rawptr, fd: i32, flags: c.int) -> bool {
			return posix.fcntl(posix.FD(fd), .SETFL, flags) == 0
		},
		write = proc(user: rawptr, fd: i32, data: []u8) -> (wrote: int, err: posix.Errno) {
			wrote = int(posix.write(posix.FD(fd), raw_data(data), uint(len(data))))
			if wrote < 0 {err = posix.errno()}
			return
		},
		ready = proc(user: rawptr, fd: i32, left: time.Duration) -> bool {
			room := [1]posix.pollfd{{fd = posix.FD(fd), events = {.OUT}}}
			// Rounded down, so that the wait stays inside what is left.
			millis := c.int(left / time.Millisecond)
			return posix.poll(&room[0], 1, millis) >= 0 || posix.errno() == .EINTR
		},
		elapsed = proc(user: rawptr) -> time.Duration {
			return time.tick_since((^time.Tick)(user)^)
		},
	}
}

@(private)
write_all :: proc(fd: i32, text: string) -> bool {
	since := time.tick_now()
	// lifetime: since lives in this frame, which outlives write_bounded.
	return write_bounded(fd_output_ops(&since), fd, transmute([]u8)text)
}
