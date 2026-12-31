#+build darwin
package httpturns

// Inherited private descriptors of the operator: one revocation pipe and one
// credential pipe. Both are distinct from stdin, stdout and stderr. The probe
// is a poll of zero milliseconds, so it never blocks. Data, closure or any
// error on the revocation pipe means revoked, and that never reverts.

import "core:c"
import "core:mem"

foreign import libc "system:c"

@(private)
POLLIN :: 0x0001
@(private)
EINTR :: 4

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
	@(private, link_name = "poll")
	c_poll :: proc(fds: ^Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
	@(private, link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
}

Fd_Probe :: struct {
	fd: c.int, // negative once closed
}

// The Revoke callback of one revocation descriptor.
fd_revoked :: proc(ctx: rawptr) -> bool {
	p := (^Fd_Probe)(ctx)
	if p.fd < 0 {
		return true
	}
	pfd := Pollfd{fd = p.fd, events = POLLIN}
	ready := c_poll(&pfd, 1, 0)
	if ready < 0 {
		return c_errno_loc()^ != EINTR
	}
	return ready > 0
}

// Closes a consumed descriptor once. Repeated calls are harmless.
fd_close :: proc(p: ^Fd_Probe) {
	if p.fd >= 0 {
		_ = c_close(p.fd)
		p.fd = -1
	}
}

// Reads the whole credential from `fd` through EOF in slices of at most 20 ms,
// polling `cancelled` and the monotonic clock between them. `buf` needs
// MAX_CREDENTIAL_BYTES + 1 bytes so an oversized token is seen and refused.
// Returns the valid token length. On any failure the buffer is wiped.
read_credential :: proc(
	fd: c.int,
	buf: []u8,
	ctx: rawptr,
	cancelled: proc(ctx: rawptr) -> bool,
	now_ms: proc(ctx: rawptr) -> u64,
	deadline_ms: u64,
) -> (n: int, ok: bool) {
	fail :: proc(buf: []u8) -> (int, bool) {
		_ = mem.zero_explicit(raw_data(buf), len(buf))
		return 0, false
	}
	if len(buf) < MAX_CREDENTIAL_BYTES + 1 || fd < 0 || now_ms == nil {
		return fail(buf)
	}
	remaining :: proc(ctx: rawptr, stop: proc(rawptr) -> bool, clock: proc(rawptr) -> u64, end: u64, previous: ^u64) -> u64 {
		if stop != nil && stop(ctx) { return 0 }
		now := clock(ctx)
		if now < previous^ || now >= end { return 0 }
		previous^ = now
		return end - now
	}
	previous: u64
	for {
		left := remaining(ctx, cancelled, now_ms, deadline_ms, &previous)
		if left == 0 { return fail(buf) }
		pfd := Pollfd{fd = fd, events = POLLIN}
		ready := c_poll(&pfd, 1, c.int(min(left, 20)))
		if ready < 0 {
			if c_errno_loc()^ == EINTR { continue }
			return fail(buf)
		}
		if ready == 0 { continue }
		if remaining(ctx, cancelled, now_ms, deadline_ms, &previous) == 0 { return fail(buf) }
		room := MAX_CREDENTIAL_BYTES + 1 - n
		got := c_read(fd, raw_data(buf[n:]), uint(room))
		read_errno := c_errno_loc()^ if got < 0 else 0
		if remaining(ctx, cancelled, now_ms, deadline_ms, &previous) == 0 { return fail(buf) }
		if got < 0 {
			if read_errno == EINTR { continue }
			return fail(buf)
		}
		if got == 0 { break }
		if got >= room { return fail(buf) }
		n += got
	}
	if !credential_valid(buf[:n]) { return fail(buf) }
	return n, true
}
