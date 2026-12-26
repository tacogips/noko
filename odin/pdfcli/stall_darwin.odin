#+build darwin
package pdfcli

// Bounded descriptor transfers, shared by the output writer of the `pdf` and
// `workflow` commands and by the password reader. A transfer fails when no byte
// moves for STALL_LIMIT. EINTR, EAGAIN and spurious readiness do not move the
// deadline; only bytes do, and no transfer is attempted once it has passed.
//
// A blocking pipe, socket or terminal would hold a write or a drained read
// inside the kernel, past any deadline. stall_write_nonblocking and
// stall_read_nonblocking therefore set O_NONBLOCK for their one transfer and
// restore the exact flags on every exit. File status flags belong to the open
// file description, not the descriptor: every duplicate of it (2>&1, or the
// shell that handed it over) sees the change while the transfer runs, and
// another process that clears O_NONBLOCK on a shared description mid-transfer
// can make a write block again. A process killed during a transfer leaves the
// flag set; no signal handler is installed here. stall_flags_guard keeps two
// transfers of this process from restoring under each other.
//
// Gekko gap: descriptor readiness with a progress deadline belongs in Gekko. It
// is kept once inside Noko until then.

import "core:c"
import "core:mem"
import "core:sync"
import "core:time"

@(private) STALL_LIMIT    :: i64(30 * time.Second)
@(private) STALL_SLICE_MS :: 100
@(private) POLLIN         :: 0x0001
@(private) POLLERR        :: 0x0008
@(private) POLLHUP        :: 0x0010
@(private) POLLNVAL       :: 0x0020

// The effects of a transfer, replaceable by a scripted clock and descriptor.
@(private)
Stall_Io :: struct {
	ctx:   rawptr,
	limit: i64,                            // nanoseconds without progress
	now:   proc(ctx: rawptr) -> i64, // monotonic nanoseconds
	// revents is 0 on a timeout; err is the errno of a failed poll, else 0.
	wait:  proc(ctx: rawptr, fd: c.int, events: c.short, timeout_ms: c.int) -> (revents: c.short, err: c.int),
	// n < 0 on failure, with its errno.
	read:  proc(ctx: rawptr, fd: c.int, dst: []u8) -> (n: int, err: c.int),
	write: proc(ctx: rawptr, fd: c.int, data: string) -> (n: int, err: c.int),
	// Optional, nil in the command. Called when a write finds stall_flags_guard
	// held by another transfer, before it waits for the guard.
	blocked: proc(ctx: rawptr),
}

// Held from the first flag read of a transfer until its restore.
@(private)
stall_flags_guard: sync.Mutex

// An interrupted fcntl is retried this many times.
@(private) FLAG_TRIES :: 16

// The file status flags of a descriptor, replaceable by a script.
@(private)
Flag_Io :: struct {
	ctx: rawptr,
	// flags < 0 on failure, with its errno.
	get: proc(ctx: rawptr, fd: c.int) -> (flags: c.int, err: c.int),
	// 0 on success, else the errno.
	set: proc(ctx: rawptr, fd: c.int, flags: c.int) -> (err: c.int),
}

// The next poll slice before the deadline, false when it has passed.
@(private)
stall_slice :: proc(io: Stall_Io, deadline: i64) -> (ms: c.int, ok: bool) {
	left := deadline - io.now(io.ctx)
	if left <= 0 {
		return 0, false
	}
	return c.int(min((left - 1) / i64(time.Millisecond) + 1, STALL_SLICE_MS)), true
}

// All bytes or false. EPIPE (SIGPIPE is ignored) and every other error fail.
@(private)
stall_write :: proc(io: Stall_Io, fd: c.int, data: string) -> bool {
	deadline := io.now(io.ctx) + io.limit
	off := 0
	for off < len(data) {
		wrote, err := io.write(io.ctx, fd, data[off:])
		if wrote > 0 {
			off += wrote
			deadline = io.now(io.ctx) + io.limit
			continue
		}
		if wrote == 0 || err != EINTR && err != EAGAIN {
			return false
		}
		ms, in_time := stall_slice(io, deadline)
		if !in_time {
			return false
		}
		if err == EAGAIN {
			revents, poll_err := io.wait(io.ctx, fd, POLLOUT, ms)
			if poll_err != 0 && poll_err != EINTR || revents & (POLLERR | POLLHUP | POLLNVAL) != 0 {
				return false
			}
			// The poll may have used up the rest of the time.
			if _, still := stall_slice(io, deadline); !still {
				return false
			}
		}
	}
	return true
}

// Reads to end of file into dst. Readiness is checked before every read, so a
// writer that stays open and silent cannot hold the command. A full dst is
// Too_Large: the caller passes one byte more than it accepts.
@(private)
stall_read :: proc(io: Stall_Io, fd: c.int, dst: []u8) -> (n: int, st: Secret_Status) {
	deadline := io.now(io.ctx) + io.limit
	for n < len(dst) {
		ms, in_time := stall_slice(io, deadline)
		if !in_time {
			return 0, .Read_Failed
		}
		revents, poll_err := io.wait(io.ctx, fd, POLLIN, ms)
		if poll_err != 0 {
			if poll_err != EINTR {
				return 0, .Read_Failed
			}
			continue
		}
		if revents & (POLLERR | POLLNVAL) != 0 {
			return 0, .Read_Failed
		}
		// A hangup is read too: buffered bytes come first, then end of file.
		if revents & (POLLIN | POLLHUP) == 0 {
			continue
		}
		// The poll may have used up the rest of the time: no byte and no end of
		// file is accepted after the deadline.
		if _, still := stall_slice(io, deadline); !still {
			return 0, .Read_Failed
		}
		got, err := io.read(io.ctx, fd, dst[n:])
		if got > 0 {
			n += got
			deadline = io.now(io.ctx) + io.limit
			continue
		}
		if got == 0 {
			return n, .Ok
		}
		if err != EINTR && err != EAGAIN {
			return 0, .Read_Failed
		}
	}
	return n, .Too_Large
}

@(private)
stall_get_flags :: proc(flags: Flag_Io, fd: c.int) -> (held: c.int, ok: bool) {
	for _ in 0 ..< FLAG_TRIES {
		got, err := flags.get(flags.ctx, fd)
		if got >= 0 {
			return got, true
		}
		if err != EINTR {
			break
		}
	}
	return 0, false
}

@(private)
stall_set_flags :: proc(flags: Flag_Io, fd: c.int, value: c.int) -> bool {
	for _ in 0 ..< FLAG_TRIES {
		err := flags.set(flags.ctx, fd, value)
		if err == 0 {
			return true
		}
		if err != EINTR {
			break
		}
	}
	return false
}

// Takes stall_flags_guard for a write, reporting an actual wait to io.blocked.
@(private)
stall_lock_flags :: proc(io: Stall_Io) {
	if io.blocked != nil {
		if sync.mutex_try_lock(&stall_flags_guard) {
			return
		}
		io.blocked(io.ctx)
	}
	sync.mutex_lock(&stall_flags_guard)
}

// stall_write on a descriptor whose write could block. It is non-blocking for
// this transfer; nothing is written if that cannot be set. A failed restore
// fails the write even when every byte was taken: the caller's descriptor is no
// longer as it was. An empty write makes no call.
@(private)
stall_write_nonblocking :: proc(flags: Flag_Io, io: Stall_Io, fd: c.int, data: string) -> bool {
	if len(data) == 0 {
		return true
	}
	stall_lock_flags(io)
	defer sync.mutex_unlock(&stall_flags_guard)
	held, got := stall_get_flags(flags, fd)
	if !got {
		return false
	}
	change := held & O_NONBLOCK == 0
	if change && !stall_set_flags(flags, fd, held | O_NONBLOCK) {
		return false
	}
	ok := stall_write(io, fd, data)
	if change && !stall_set_flags(flags, fd, held) {
		return false
	}
	return ok
}

// stall_read on a descriptor whose read could block: a terminal, pipe or
// socket. Another reader may drain it between the readiness check and the read,
// so it is non-blocking for this transfer; nothing is read if that cannot be
// set. The original flags are restored before any result is returned. A failed
// restore wipes dst and fails the read.
@(private)
stall_read_nonblocking :: proc(flags: Flag_Io, io: Stall_Io, fd: c.int, dst: []u8) -> (int, Secret_Status) {
	sync.mutex_guard(&stall_flags_guard)
	held, got := stall_get_flags(flags, fd)
	if !got {
		return 0, .Read_Failed
	}
	change := held & O_NONBLOCK == 0
	if change && !stall_set_flags(flags, fd, held | O_NONBLOCK) {
		return 0, .Read_Failed
	}
	n, st := stall_read(io, fd, dst)
	if change && !stall_set_flags(flags, fd, held) {
		mem.zero_explicit(raw_data(dst), len(dst))
		return 0, .Read_Failed
	}
	return n, st
}

@(private)
stall_now :: proc(ctx: rawptr) -> i64 {
	return i64(time.tick_diff((^time.Tick)(ctx)^, time.tick_now()))
}

@(private)
stall_wait :: proc(ctx: rawptr, fd: c.int, events: c.short, timeout_ms: c.int) -> (c.short, c.int) {
	pfd := Pollfd{fd = fd, events = events}
	got := c_poll(&pfd, 1, timeout_ms)
	if got < 0 {
		return 0, c_errno_loc()^
	}
	return pfd.revents if got > 0 else 0, 0
}

@(private)
stall_host_read :: proc(ctx: rawptr, fd: c.int, dst: []u8) -> (int, c.int) {
	n := c_read(fd, raw_data(dst), uint(len(dst)))
	return n, c_errno_loc()^ if n < 0 else 0
}

@(private)
stall_host_write :: proc(ctx: rawptr, fd: c.int, data: string) -> (int, c.int) {
	n := c_write(fd, rawptr(raw_data(data)), uint(len(data)))
	return n, c_errno_loc()^ if n < 0 else 0
}

// `start` is borrowed: it must outlive every use of the returned value.
@(private)
stall_host :: proc(start: ^time.Tick) -> Stall_Io {
	return Stall_Io{ctx = start, limit = STALL_LIMIT, now = stall_now, wait = stall_wait, read = stall_host_read, write = stall_host_write}
}

// The bounded writer of this package, for other command packages. All bytes or
// false. A blocking descriptor is non-blocking while it is written (see the top
// of this file).
write_descriptor :: proc(fd: i32, data: string) -> bool {
	// lifetime: start lives in this frame and the transfer is synchronous.
	start := time.tick_now()
	flags := Flag_Io{get = write_host_get_flags, set = write_host_set_flags}
	return stall_write_nonblocking(flags, stall_host(&start), c.int(fd), data)
}
