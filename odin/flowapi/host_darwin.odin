#+build darwin
package flowapi

// The Darwin host: process-wide signals and timers, the one stdin credential,
// the one file snapshot, the loopback listener and the serving loop.
//
// Time. One absolute run deadline of 60 seconds starts before any secret or
// file input. Startup is bounded to 10 seconds. Every serve_one call is bounded
// to 8 seconds or the remaining run time. A checked ITIMER_REAL/SIGALRM
// watchdog is re-armed from absolute deadlines before every blocking step. The
// handlers use only _exit (124 expiry, 130 SIGINT, 143 SIGTERM): no allocator,
// no logging and no deferred cleanup. Orderly paths run the deferred release
// driven by Session; the hard paths rely on kernel teardown.
//
// Effects. stdin is read for the secret; the one path is opened once; stdout
// gets the announcement; stderr gets fixed codes. Nothing else is read or
// written. The host never closes an accepted descriptor: transport.serve_one
// owns it.

import "core:c"
import "core:mem"
import "core:net"
import "core:time"
import "../../vendor/odin-graphql/graphql/transport"
import fg "../flowgraph"

foreign import libc "system:c"

@(private) O_RDONLY   :: 0x0000
@(private) O_NONBLOCK :: 0x0004
@(private) O_NOFOLLOW :: 0x0100
@(private) O_NOCTTY   :: 0x20000
@(private) O_CLOEXEC  :: 0x01000000
@(private) S_IFMT     :: 0o170000
@(private) S_IFREG    :: 0o100000
@(private) MNT_LOCAL  :: 0x00001000
@(private) EINTR      :: 4
@(private) EAGAIN     :: 35
@(private) SIGINT     :: 2
@(private) SIGPIPE    :: 13
@(private) SIGALRM    :: 14
@(private) SIGTERM    :: 15
@(private) SIG_SETMASK :: 3
@(private) SIG_IGN    :: uintptr(1)
@(private) POLLIN     :: 0x0001
@(private) POLLOUT    :: 0x0004
@(private) ITIMER_REAL :: 0

@(private) STAT_BYTES   :: 144
@(private) STATFS_BYTES :: 2176

@(private) RUN_NS     :: i64(60) * 1_000_000_000
@(private) STARTUP_NS :: i64(10) * 1_000_000_000
@(private) CALL_NS    :: i64(8) * 1_000_000_000
@(private) POLL_MS    :: 100
@(private) MAX_ATTEMPTS :: 64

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

// Darwin 64-bit: tv_sec is 64 bits, tv_usec is 32 bits plus padding.
@(private)
Timeval :: struct {
	sec:  i64,
	usec: i32,
	pad:  i32,
}

@(private)
Itimerval :: struct {
	interval: Timeval,
	value:    Timeval,
}

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error")
	c_errno_loc :: proc() -> ^c.int ---
	@(private, link_name = "sigaction")
	c_sigaction :: proc(sig: c.int, act: ^Sigaction, old: ^Sigaction) -> c.int ---
	@(private, link_name = "sigprocmask")
	c_sigprocmask :: proc(how: c.int, set: ^u32, old: ^u32) -> c.int ---
	@(private, link_name = "setitimer")
	c_setitimer :: proc(which: c.int, value: ^Itimerval, old: ^Itimerval) -> c.int ---
	@(private, link_name = "_exit")
	c_exit :: proc(code: c.int) ---
	@(private, link_name = "isatty")
	c_isatty :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "poll")
	c_poll :: proc(fds: ^Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
	@(private, link_name = "open$NOCANCEL")
	c_open :: proc(path: cstring, flags: c.int) -> c.int ---
	@(private, link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "write")
	c_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
}

when ODIN_ARCH == .arm64 {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstat")
		c_fstat :: proc(fd: c.int, buf: rawptr) -> c.int ---
		@(private, link_name = "fstatfs")
		c_fstatfs :: proc(fd: c.int, buf: rawptr) -> c.int ---
	}
} else {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstat$INODE64")
		c_fstat :: proc(fd: c.int, buf: rawptr) -> c.int ---
		@(private, link_name = "fstatfs$INODE64")
		c_fstatfs :: proc(fd: c.int, buf: rawptr) -> c.int ---
	}
}

// ---------------------------------------------------------------------------
// Signals and the watchdog
// ---------------------------------------------------------------------------

// Handlers: async-signal-safe termination only.
@(private)
on_sigint :: proc "c" (sig: c.int) {
	c_exit(130)
}

@(private)
on_sigterm :: proc "c" (sig: c.int) {
	c_exit(143)
}

@(private)
on_sigalrm :: proc "c" (sig: c.int) {
	c_exit(124)
}

// Do not assume an inherited mask or disposition: install our own and unblock.
@(private)
install_signals :: proc() -> bool {
	ign := Sigaction{handler = SIG_IGN}
	if c_sigaction(SIGPIPE, &ign, nil) != 0 { return false }
	// transmute, as aicli does: the proven way to take a handler's address.
	hi := Sigaction{handler = transmute(uintptr)on_sigint}
	if c_sigaction(SIGINT, &hi, nil) != 0 { return false }
	ht := Sigaction{handler = transmute(uintptr)on_sigterm}
	if c_sigaction(SIGTERM, &ht, nil) != 0 { return false }
	ha := Sigaction{handler = transmute(uintptr)on_sigalrm}
	if c_sigaction(SIGALRM, &ha, nil) != 0 { return false }
	empty: u32
	return c_sigprocmask(SIG_SETMASK, &empty, nil) == 0
}

// Arm the one-shot real-time timer for `ns` nanoseconds from now, rounded
// down to microseconds with a nonzero minimum. Exhausted time ends the process
// at once with 124. False when the timer cannot be armed.
@(private)
arm_ns :: proc(ns: i64) -> bool {
	if ns <= 0 { c_exit(124) }
	us := ns / 1000
	if us < 1 { us = 1 }
	it := Itimerval{value = Timeval{sec = us / 1_000_000, usec = i32(us % 1_000_000)}}
	return c_setitimer(ITIMER_REAL, &it, nil) == 0
}

@(private)
Clock :: struct {
	origin: time.Tick,
}

@(private)
remaining_ns :: proc(k: ^Clock) -> i64 {
	return RUN_NS - i64(time.tick_since(k.origin))
}

// Re-arm for min(limit, time left in the run).
@(private)
arm_within :: proc(k: ^Clock, limit: i64) -> bool {
	return arm_ns(min(limit, remaining_ns(k)))
}

// ---------------------------------------------------------------------------
// Bounded descriptor I/O
// ---------------------------------------------------------------------------

// All bytes or false. EINTR retries; EAGAIN polls. The watchdog bounds the
// total time; SIGPIPE is ignored so EPIPE fails here.
@(private)
write_all :: proc(fd: c.int, data: string) -> bool {
	base := raw_data(data)
	off := 0
	for off < len(data) {
		wrote := c_write(fd, rawptr(&base[off]), uint(len(data)) - uint(off))
		if wrote > 0 {
			off += wrote
			continue
		}
		if wrote == 0 { return false }
		e := c_errno_loc()^
		if e == EINTR { continue }
		if e == EAGAIN {
			pfd := Pollfd{fd = fd, events = POLLOUT}
			_ = c_poll(&pfd, 1, POLL_MS)
			continue
		}
		return false
	}
	return true
}

// A fixed, interpolation-free diagnostic. Returns the exit status.
@(private)
fail_with :: proc(text: string, code: int) -> int {
	_ = write_all(2, "noko: workflow serve: ")
	_ = write_all(2, text)
	_ = write_all(2, "\n")
	return code
}

// Exactly 64 lowercase hex characters, one LF, then EOF. The staging buffer is
// cleared on every path. Terminal input, truncation, a bad alphabet and
// trailing data fail.
@(private)
read_secret :: proc(out: ^[TOKEN_BYTES]u8) -> bool {
	if c_isatty(0) != 0 { return false }
	stage: [TOKEN_BYTES + 2]u8
	defer mem.zero_explicit(raw_data(stage[:]), len(stage))
	total := 0
	for {
		room := len(stage) - total // at most one byte beyond the record
		got := c_read(0, rawptr(&stage[total]), uint(room))
		if got > 0 {
			total += got
			if total > TOKEN_BYTES + 1 { return false }
			continue
		}
		if got == 0 { break }
		e := c_errno_loc()^
		if e == EINTR { continue }
		if e == EAGAIN {
			pfd := Pollfd{fd = 0, events = POLLIN}
			_ = c_poll(&pfd, 1, POLL_MS)
			continue
		}
		return false
	}
	if total != TOKEN_BYTES + 1 || stage[TOKEN_BYTES] != '\n' { return false }
	if !token_valid(stage[:TOKEN_BYTES]) { return false }
	copy(out[:], stage[:TOKEN_BYTES])
	return true
}

Input_Status :: enum u8 {
	Ok,
	Io,
	Limit,
	Out_Of_Memory,
}

// Open the one regular local file once and read it through EOF into a buffer
// of MAX_INPUT_BYTES + 1 bytes. No final symlink is followed, a FIFO or
// directory is refused by fstat, and a non-local volume is refused by
// fstatfs. The descriptor is closed exactly once, by defer.
@(private)
read_input :: proc(path: string, a: mem.Allocator) -> (buf: []u8, n: int, st: Input_Status) {
	return read_bounded(path, fg.MAX_INPUT_BYTES, a)
}

// read_input with an explicit byte bound. The buffer holds limit + 1 bytes.
@(private)
read_bounded :: proc(path: string, limit: int, a: mem.Allocator) -> (buf: []u8, n: int, st: Input_Status) {
	if len(path) == 0 || len(path) > fg.MAX_PATH_BYTES { return nil, 0, .Io }
	pbuf: [fg.MAX_PATH_BYTES + 1]u8
	copy(pbuf[:], path)
	cpath := cstring(raw_data(pbuf[:]))

	fd: c.int
	for {
		fd = c_open(cpath, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC | O_NOFOLLOW)
		if fd >= 0 || c_errno_loc()^ != EINTR { break }
	}
	if fd < 0 { return nil, 0, .Io }
	defer c_close(fd)

	sb: [STAT_BYTES / 8]u64 // aligned; st_mode is the high half of word 0
	for {
		if c_fstat(fd, raw_data(sb[:])) == 0 { break }
		if c_errno_loc()^ != EINTR { return nil, 0, .Io }
	}
	if u32((sb[0] >> 32) & 0xFFFF) & S_IFMT != S_IFREG { return nil, 0, .Io }

	fs: [STATFS_BYTES / 8]u64 // f_flags is the u32 at byte offset 64
	for {
		if c_fstatfs(fd, raw_data(fs[:])) == 0 { break }
		if c_errno_loc()^ != EINTR { return nil, 0, .Io }
	}
	if u32(fs[8] & 0xFFFFFFFF) & MNT_LOCAL == 0 { return nil, 0, .Io }

	b, err := make([]u8, limit + 1, a)
	if err != nil { return nil, 0, .Out_Of_Memory }
	total := 0
	for total < len(b) {
		got := c_read(fd, rawptr(&b[total]), uint(len(b)) - uint(total))
		if got > 0 {
			total += got
			continue
		}
		if got == 0 { break }
		if c_errno_loc()^ == EINTR { continue }
		mem.zero_explicit(raw_data(b), len(b))
		delete(b, a)
		return nil, 0, .Io
	}
	if total > limit {
		mem.zero_explicit(raw_data(b), len(b))
		delete(b, a)
		return nil, 0, .Limit
	}
	return b, total, .Ok
}

// ---------------------------------------------------------------------------
// The run
// ---------------------------------------------------------------------------

@(private)
Run :: struct {
	alloc:         mem.Allocator,
	sess:          Session,
	svc:           Service,
	listener:      net.TCP_Socket,
	listener_live: bool, // the descriptor is open and not yet closed
}

@(private)
close_listener_once :: proc(r: ^Run) {
	if r.listener_live {
		r.listener_live = false
		transport.close_listener(r.listener)
	}
}

// The deferred orderly release. Stop is latched, then Session decides each
// step: listener first, then service, then Closed. A listener that never
// became session-owned (endpoint or announcement failure) is still closed
// once. Idempotent.
@(private)
run_close :: proc(r: ^Run) {
	_ = session_stop(&r.sess)
	if !r.sess.listener_owned {
		close_listener_once(r) // never session-owned: close before the service
	}
	for r.sess.phase == .Draining {
		had_listener := r.sess.listener_owned
		had_service := r.sess.service_owned
		if !session_release(&r.sess) { break }
		if had_listener && !r.sess.listener_owned {
			close_listener_once(r)
		}
		if had_service && !r.sess.service_owned {
			service_destroy(&r.svc)
		}
	}
	close_listener_once(r)
}

// Transport identity: the credential check, then the session transition.
@(private)
host_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	r := cast(^Run)ctx
	p, ok := identify_headers(rawptr(impl_of(r.svc)), headers, arena)
	_ = session_identify(&r.sess, ok)
	return p, ok
}

// "127.0.0.1:PORT" into buf. Returns its length.
@(private)
format_authority :: proc(buf: []u8, port: int) -> int {
	prefix := "127.0.0.1:"
	copy(buf, prefix)
	n := len(prefix)
	tmp: [8]u8
	i := len(tmp)
	v := port
	for {
		i -= 1
		tmp[i] = u8('0' + v % 10)
		v /= 10
		if v == 0 { break }
	}
	copy(buf[n:], tmp[i:])
	return n + len(tmp) - i
}

@(private)
readable :: proc(fd: c.int, timeout_ms: int) -> int {
	pfd := Pollfd{fd = fd, events = POLLIN}
	got := c_poll(&pfd, 1, c.int(timeout_ms))
	if got < 0 {
		if c_errno_loc()^ == EINTR { return 0 }
		return -1
	}
	if got > 0 && pfd.revents & POLLIN == 0 { return -1 }
	return int(got)
}

@(private)
fail_workflow_detail :: proc(d: ^fg.Detail) -> int {
	_ = write_all(2, "noko: workflow: ")
	_ = write_all(2, string(d.buf[:d.n]))
	_ = write_all(2, "\n")
	return 1
}

@(private)
fail_workflow_code :: proc(text: string) -> int {
	_ = write_all(2, "noko: workflow: ")
	_ = write_all(2, text)
	_ = write_all(2, "\n")
	return 1
}

// Entry for `noko workflow serve ...`; `tail` is argv after `workflow serve`.
process_main :: proc(tail: []string) -> int {
	r, path, _, check_agent := route_ex(tail)
	// Signals and the startup watchdog come before any write, so a closed or
	// blocked stdout/stderr can neither kill nor hang this process.
	clock := Clock{origin = time.tick_now()}
	if !install_signals() { return fail_with("signal", 1) }
	if !arm_within(&clock, STARTUP_NS) { return fail_with("timer", 1) }
	switch r {
	case .Usage:
		_ = write_all(2, USAGE_LINE)
		return 2
	case .Help:
		if !write_all(1, HELP_TEXT) { return fail_with("write_failed", 1) }
		return 0
	case .Serve:
		return run_serve(path, false, false, false, &clock)
	case .Serve_Once:
		return run_serve(path, true, false, false, &clock)
	case .Serve_Strict:
		return run_serve(path, false, true, check_agent, &clock)
	case .Serve_Once_Strict:
		return run_serve(path, true, true, check_agent, &clock)
	}
	return fail_with("usage", 2)
}

@(private)
run_serve :: proc(path: string, once: bool, strict: bool, check_agent: bool, clock: ^Clock) -> int {
	run := Run{alloc = context.allocator}
	session_init(&run.sess, u64(1) if once else u64(MAX_ATTEMPTS))
	defer run_close(&run)

	secret: [TOKEN_BYTES]u8
	defer mem.zero_explicit(raw_data(secret[:]), len(secret))
	if !read_secret(&secret) {
		_ = session_prepare(&run.sess, false)
		return fail_with("secret", 1)
	}

	input, input_len, ist := read_input(path, run.alloc)
	switch ist {
	case .Ok:
	case .Io:
		_ = session_prepare(&run.sess, false)
		return fail_with("io", 1)
	case .Limit:
		_ = session_prepare(&run.sess, false)
		if strict {
			detail_lim: fg.Detail
			_ = fg.strict_limit_detail(&detail_lim)
			return fail_workflow_detail(&detail_lim)
		}
		return fail_with("limit", 1)
	case .Out_Of_Memory:
		_ = session_prepare(&run.sess, false)
		if strict { return fail_workflow_code("out_of_memory") }
		return fail_with("out_of_memory", 1)
	}
	detail: fg.Detail
	svc, cerr, fcode := service_create_ex(input[:input_len], secret[:], Create_Options{strict = strict, check_agent = check_agent}, &detail, run.alloc)
	mem.zero_explicit(raw_data(input), input_len)
	delete(input, run.alloc)
	mem.zero_explicit(raw_data(secret[:]), len(secret))
	if cerr != .None {
		_ = session_prepare(&run.sess, false)
		if strict {
			// Host errors (mount, secret/token, mismatch) retain the
			// serve prefix (design.md strict reporting rule 3); only
			// admission/OOM failures use the workflow prefix (rule 1-2).
			switch cerr {
			case .Mount:    return fail_with("mount", 1)
			case .Bad_Token: return fail_with("secret", 1)
			case .Mismatch: return fail_with("mismatch", 1)
			case .Out_Of_Memory:
				if detail.n > 0 { return fail_workflow_detail(&detail) }
				return fail_workflow_code("out_of_memory")
			case .Rejected:
				if detail.n > 0 { return fail_workflow_detail(&detail) }
				return fail_workflow_code(fg.code_text(fcode))
			case .None:
			}
			return fail_workflow_code("internal")
		}
		switch cerr {
		case .Rejected:      return fail_with(fg.code_text(fcode), 1)
		case .Out_Of_Memory: return fail_with("out_of_memory", 1)
		case .Mismatch:      return fail_with("mismatch", 1)
		case .Mount:         return fail_with("mount", 1)
		case .Bad_Token:     return fail_with("secret", 1)
		case .None:
		}
		return fail_with("io", 1)
	}
	run.svc = svc
	_ = session_prepare(&run.sess, true)

	listener, port, lerr := transport.listen(0)
	if lerr != nil {
		_ = session_bind(&run.sess, false)
		return fail_with("bind", 1)
	}
	// The listener is host-owned from this point: run_close closes it exactly
	// once, even when the endpoint check or the announcement fails.
	run.listener = listener
	run.listener_live = true
	ep, eerr := net.bound_endpoint(listener)
	addr, is4 := ep.address.(net.IP4_Address)
	if eerr != nil || !is4 || addr != net.IP4_Loopback || ep.port != port || port < 1 || port > 65535 {
		_ = session_bind(&run.sess, false)
		return fail_with("bind", 1)
	}
	auth: [32]u8
	auth_len := format_authority(auth[:], port)
	if !service_set_authority(svc, string(auth[:auth_len])) {
		_ = session_bind(&run.sess, false)
		return fail_with("bind", 1)
	}
	line: [64]u8
	n := 0
	for s in ([]string{"http://", string(auth[:auth_len]), "/graphql\n"}) {
		copy(line[n:], s)
		n += len(s)
	}
	if !write_all(1, string(line[:n])) {
		_ = session_bind(&run.sess, false)
		return fail_with("announce", 1)
	}
	_ = session_bind(&run.sess, true)

	return serve_loop(&run, clock)
}

@(private)
serve_loop :: proc(run: ^Run, clock: ^Clock) -> int {
	im := impl_of(run.svc)
	fd := c.int(run.listener)
	code := 0
	for {
		rem := remaining_ns(clock)
		if rem <= 0 { c_exit(124) }
		if !arm_ns(rem) { return fail_with("timer", 1) }
		wait_ms := int(min(i64(POLL_MS), rem / 1_000_000 + 1))
		ready := readable(fd, wait_ms)
		if ready < 0 { return fail_with("accept", 1) }
		if ready == 0 { continue }

		// Reserve one slot before the transport is entered, then bound the
		// whole call, including a stale readiness race.
		// Arm first: a timer failure must never leave the session Busy.
		if !arm_within(clock, CALL_NS) { return fail_with("timer", 1) }
		if !session_begin(&run.sess) { return fail_with("serve", 1) }
		_, serr := transport.serve_one(run.listener, &im.server, host_identify, rawptr(run), im.limits, im.alloc)
		nonfatal := serr == .None || serr == .Io
		_ = session_finish(&run.sess, nonfatal)
		if !nonfatal { return fail_with("serve", 1) }
		code = 1 if serr == .Io else 0
		if run.sess.phase != .Ready { return code }
	}
}
