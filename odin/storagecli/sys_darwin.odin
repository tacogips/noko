#+build darwin
package storagecli

// Descriptor primitives for the storage host. Every wait is bounded by a deadline and
// by the stop flag that SIGINT and SIGTERM set. Nothing here blocks without a poll.

import "base:intrinsics"
import "core:c"
import "core:sys/posix"
import "core:time"
import storage "../storage"

foreign import libc "system:c"

Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

// Darwin struct sigaction: handler (or SIG_DFL/SIG_IGN), u32 mask, int flags.
// No restart flag, so a signal interrupts poll and the stop flag is seen at once.
Sigaction :: struct {
	handler: uintptr,
	mask:    u32,
	flags:   c.int,
}

POLLIN :: c.short(0x1)
POLLOUT :: c.short(0x4)
WNOHANG :: c.int(1)
SIG_IGN :: uintptr(1)
O_NONBLOCK :: 0x0004
F_DUPFD_CLOEXEC :: i32(67)
// Child bound descriptors move above this floor, clear of the fixed slots 0 to 4.
FD_LIFT :: c.int(16)

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "poll")
	c_poll :: proc(fds: ^Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
	@(private, link_name = "waitpid")
	c_waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
	@(private, link_name = "sigaction")
	c_sigaction :: proc(sig: c.int, act: ^Sigaction, old: ^Sigaction) -> c.int ---
	@(private, link_name = "_NSGetExecutablePath")
	c_exe_path :: proc(buf: [^]u8, size: ^c.uint) -> c.int ---
}

@(private)
stop_signal: c.int

@(private)
on_stop :: proc "c" (sig: c.int) {
	intrinsics.atomic_store(&stop_signal, sig)
}

// SIGPIPE is ignored so a closed pipe is a reported write failure. SIGINT and SIGTERM only
// set the stop flag so the owner can revoke, reap and report.
signals_install :: proc() -> bool {
	intrinsics.atomic_store(&stop_signal, 0)
	ignore := Sigaction {
		handler = SIG_IGN,
	}
	if c_sigaction(c.int(posix.SIGPIPE), &ignore, nil) != 0 {
		return false
	}
	stop := Sigaction {
		handler = transmute(uintptr)on_stop,
	}
	if c_sigaction(c.int(posix.SIGINT), &stop, nil) != 0 {
		return false
	}
	return c_sigaction(c.int(posix.SIGTERM), &stop, nil) == 0
}

// Compaction needs only the reported write failure. SIGINT keeps its default,
// and SQLite's journal recovers an interrupted VACUUM.
ignore_broken_pipe :: proc() -> bool {
	ignore := Sigaction {
		handler = SIG_IGN,
	}
	return c_sigaction(c.int(posix.SIGPIPE), &ignore, nil) == 0
}

signals_restore :: proc() {
	dfl := Sigaction{}
	_ = c_sigaction(c.int(posix.SIGINT), &dfl, nil)
	_ = c_sigaction(c.int(posix.SIGTERM), &dfl, nil)
}

stop_requested :: proc() -> bool {
	return intrinsics.atomic_load(&stop_signal) != 0
}

Deadline :: struct {
	start:  time.Tick,
	budget: time.Duration,
}

deadline_after :: proc(budget: time.Duration) -> Deadline {
	return Deadline{start = time.tick_now(), budget = budget}
}

left_ms :: proc(d: Deadline) -> int {
	left := d.budget - time.tick_since(d.start)
	if left <= 0 {
		return 0
	}
	// Round up so a sub millisecond remainder still polls once.
	return int((left + time.Millisecond - 1) / time.Millisecond)
}

Io :: enum u8 {
	Ok,
	Eof,
	Timeout,
	Cancelled,
	Failed,
}

io_status :: proc(io: Io) -> storage.Status {
	switch io {
	case .Ok:
		return .Ok
	case .Eof:
		return .Protocol
	case .Timeout:
		return .Timeout
	case .Cancelled:
		return .Cancelled
	case .Failed:
		return .Unavailable
	}
	return .Unavailable
}

poll_fds :: proc(fds: []Pollfd, ms: int) -> int {
	if len(fds) == 0 {
		return 0
	}
	return int(c_poll(&fds[0], c.uint(len(fds)), c.int(ms)))
}

set_nonblock :: proc(fd: posix.FD) -> bool {
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 {
		return false
	}
	return posix.fcntl(fd, .SETFL, flags | O_NONBLOCK) >= 0
}

// Reads at most len(dst) bytes. A zero count with eof set is the end of the stream.
// Would block and interrupted calls report no bytes and no error.
read_some :: proc(fd: posix.FD, dst: []u8) -> (n: int, eof: bool, failed: bool) {
	if len(dst) == 0 {
		return 0, false, false
	}
	got := posix.read(fd, raw_data(dst), c.size_t(len(dst)))
	if got > 0 {
		return int(got), false, false
	}
	if got == 0 {
		return 0, true, false
	}
	e := posix.errno()
	if e == .EINTR || e == .EAGAIN {
		return 0, false, false
	}
	return 0, false, true
}

// Writes at most len(src) bytes. Would block and interrupted calls report no bytes.
write_some :: proc(fd: posix.FD, src: []u8) -> (n: int, failed: bool) {
	if len(src) == 0 {
		return 0, false
	}
	put := posix.write(fd, raw_data(src), c.size_t(len(src)))
	if put > 0 {
		return int(put), false
	}
	if put < 0 {
		e := posix.errno()
		if e == .EINTR || e == .EAGAIN {
			return 0, false
		}
	}
	return 0, true
}

// Blocking write of a whole buffer to a caller stream, with a bounded interrupt retry.
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	retries := 0
	for done < len(data) {
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(len(data)) - c.size_t(done))
		if n < 0 {
			if posix.errno() == .EINTR && retries < 16 {
				retries += 1
				continue
			}
			return false
		}
		if n == 0 {
			return false
		}
		done += int(n)
	}
	return true
}

// Reads exactly len(dst) bytes from a pipe, socket or terminal inside the deadline.
read_exact :: proc(fd: posix.FD, dst: []u8, d: Deadline) -> Io {
	got := 0
	for got < len(dst) {
		if stop_requested() {
			return .Cancelled
		}
		left := left_ms(d)
		if left <= 0 {
			return .Timeout
		}
		p := Pollfd {
			fd     = c.int(fd),
			events = POLLIN,
		}
		if poll_fds([]Pollfd{p}, min(left, 200)) <= 0 {
			continue
		}
		n, eof, failed := read_some(fd, dst[got:])
		if failed {
			return .Failed
		}
		if eof {
			return .Eof
		}
		got += n
	}
	return .Ok
}

// The host end of the grant channel. poll and read are nil except in tests, which
// replace the two system calls of a probe; ctx is theirs.
Channel :: struct {
	fd:   posix.FD,
	poll: proc(ctx: rawptr, fd: posix.FD) -> (ready: int, err: posix.Errno),
	read: proc(ctx: rawptr, fd: posix.FD) -> (got: int, err: posix.Errno),
	ctx:  rawptr,
}

// Interrupted and empty probes before the channel counts as lost.
PROBE_TRIES :: 16

@(private = "file")
probe_poll :: proc(ch: Channel) -> (int, posix.Errno) {
	if ch.poll != nil {
		return ch.poll(ch.ctx, ch.fd)
	}
	p := Pollfd {
		fd     = c.int(ch.fd),
		events = POLLIN,
	}
	ready := poll_fds([]Pollfd{p}, 0)
	return ready, ready < 0 ? posix.errno() : .NONE
}

@(private = "file")
probe_read :: proc(ch: Channel) -> (int, posix.Errno) {
	if ch.read != nil {
		return ch.read(ch.ctx, ch.fd)
	}
	probe: [1]u8
	got := posix.read(ch.fd, &probe[0], 1)
	return int(got), got < 0 ? posix.errno() : .NONE
}

// True only when a probe confirmed that the grant channel is silent and open. End of
// stream, an error or any byte closes authority for good, exactly as the worker reads
// it. An interrupted probe is repeated while there is no stop and time is left;
// readiness alone never counts as silence.
channel_quiet :: proc(ch: Channel, d: Deadline) -> bool {
	for _ in 0 ..< PROBE_TRIES {
		if stop_requested() || left_ms(d) <= 0 {
			return false
		}
		ready, poll_err := probe_poll(ch)
		if ready == 0 {
			return true
		}
		if ready < 0 {
			if poll_err == .EINTR {
				continue
			}
			return false
		}
		got, read_err := probe_read(ch)
		if got >= 0 || (read_err != .EINTR && read_err != .EAGAIN) {
			return false
		}
	}
	return false
}

// Why a channel that is not quiet ends the attempt. A stop comes before the deadline.
closed_reason :: proc(d: Deadline) -> storage.Status {
	if !stop_requested() && left_ms(d) <= 0 {
		return .Timeout
	}
	return .Cancelled
}

// Moves a descriptor above the fixed child slots and keeps close on exec. Returns -1 on
// failure. The original stays open for the caller.
lift_fd :: proc(fd: posix.FD) -> posix.FD {
	n := posix.fcntl(fd, transmute(posix.FCNTL_Cmd)F_DUPFD_CLOEXEC, FD_LIFT)
	if n < 0 {
		return -1
	}
	return posix.FD(n)
}

close_fd :: proc(fd: ^posix.FD) {
	if fd^ >= 0 {
		posix.close(fd^)
		fd^ = -1
	}
}
