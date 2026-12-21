#+build darwin
package quotacli

// The real host: process stdio, a monotonic clock and an independent UTC
// clock. Calls are declared against libc like the other noko CLI hosts.
// Nothing here opens a path or reads the environment.

import "core:c"
import "core:time"
import q "../agentquota"

foreign import libc "system:c"

@(private) SIGPIPE :: 13
@(private) SIG_IGN :: uintptr(1)
@(private) POLLIN :: 0x0001
@(private) POLLOUT :: 0x0004
@(private) EINTR :: 4
@(private) EAGAIN :: 35

@(private)
Sigaction :: struct {
	handler: uintptr,
	mask:    u32,
	flags:   c.int,
}

@(private)
Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error")
	c_errno_loc :: proc() -> ^c.int ---
	@(private, link_name = "sigaction")
	c_sigaction :: proc(sig: c.int, act: ^Sigaction, old: ^Sigaction) -> c.int ---
	@(private, link_name = "poll")
	c_poll :: proc(fds: ^Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
	@(private, link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "write")
	c_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
}

@(private)
Real :: struct {
	origin: time.Tick,
}

// Monotonic milliseconds start at 1. UTC comes from the system clock apart
// from the monotonic one. A pre-epoch or unreadable UTC fails the sample.
@(private)
real_sample :: proc(ctx: rawptr) -> (mono_ms, utc_ms: u64, ok: bool) {
	real := (^Real)(ctx)
	mono := time.duration_milliseconds(time.tick_since(real.origin))
	nanos := time.to_unix_nanoseconds(time.now())
	if mono < 0 || nanos <= 0 { return 0, 0, false }
	return 1 + u64(mono), u64(nanos / 1_000_000), true
}

@(private)
wait_slice :: proc(wait_ms: u64) -> c.int {
	return c.int(min(wait_ms, 1000))
}

// Poll for readability within the wait, then read once. Never blocks past it.
@(private)
real_read :: proc(ctx: rawptr, buf: []u8, wait_ms: u64) -> (n: int, st: Io_Status) {
	if len(buf) == 0 { return 0, .Failed }
	pfd := Pollfd{fd = 0, events = POLLIN}
	ready := c_poll(&pfd, 1, wait_slice(wait_ms))
	if ready < 0 { return 0, .Ok if c_errno_loc()^ == EINTR else .Failed }
	if ready == 0 { return 0, .Ok }
	got := c_read(0, raw_data(buf), uint(len(buf)))
	if got > 0 { return got, .Ok }
	if got == 0 { return 0, .Eof }
	err := c_errno_loc()^
	if err == EINTR || err == EAGAIN { return 0, .Ok }
	return 0, .Failed
}

// Wait for writability, then write at most one pipe-safe chunk.
@(private)
real_write :: proc(ctx: rawptr, stream: Stream, data: []u8, wait_ms: u64) -> (n: int, st: Io_Status) {
	fd: c.int = 1 if stream == .Out else 2
	pfd := Pollfd{fd = fd, events = POLLOUT}
	ready := c_poll(&pfd, 1, wait_slice(wait_ms))
	if ready < 0 { return 0, .Ok if c_errno_loc()^ == EINTR else .Failed }
	if ready == 0 { return 0, .Ok }
	if pfd.revents & POLLOUT == 0 { return 0, .Failed }
	wrote := c_write(fd, raw_data(data), uint(len(data)))
	if wrote > 0 { return wrote, .Ok }
	if wrote < 0 && (c_errno_loc()^ == EINTR || c_errno_loc()^ == EAGAIN) { return 0, .Ok }
	return 0, .Failed
}

// process_main runs `noko ai quota` with the tail after the verb.
process_main :: proc(args: []string) -> int {
	ignore := Sigaction{handler = SIG_IGN}
	_ = c_sigaction(SIGPIPE, &ignore, nil)
	real := Real{origin = time.tick_now()}
	host := Host{
		ctx = &real,
		clock = q.Clock{ctx = &real, sample = real_sample},
		read = real_read,
		write = real_write,
	}
	return run(args, host)
}
