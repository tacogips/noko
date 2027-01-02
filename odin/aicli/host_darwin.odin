#+build darwin
package aicli

// The real Host and `process_main` (design sections 6 and 10). macOS only,
// like the adapter's Claude path.
//
// Difference from design section 2, recorded in implementation.md: the signal,
// poll, read and write calls are declared directly against libc, as
// the process backend does, instead of through core:sys/posix, whose exact
// surface could not be confirmed in this session. The handler only stores one
// atomic flag. SA_RESTART is never set, so a blocking call returns EINTR.
//
// This package delegates process execution to the selected adapter.

import "base:intrinsics"
import "core:c"
import "core:mem"
import "core:reflect"
import "core:sys/posix"
import "../adapter"
import "../httpturns"
import agent "../../vendor/miko/agent"

foreign import libc "system:c"

@(private)
SIGHUP :: 1
@(private)
SIGINT :: 2
@(private)
SIGPIPE :: 13
@(private)
SIGTERM :: 15
@(private)
SIG_DFL :: uintptr(0)
@(private)
SIG_IGN :: uintptr(1)
@(private)
POLLIN :: 0x0001
@(private)
POLLOUT :: 0x0004
@(private)
EINTR :: 4
@(private)
EAGAIN :: 35
@(private)
CLOCK_MONOTONIC_RAW :: 4
@(private)
F_GETFL :: 3
@(private)
F_SETFL :: 4
@(private)
O_NONBLOCK :: 0x0004

// Darwin struct sigaction: handler (or SIG_DFL/SIG_IGN), u32 mask, int flags.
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
	@(private, link_name = "isatty")
	c_isatty :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "clock_gettime_nsec_np")
	c_clock_nsec :: proc(clock_id: c.int) -> u64 ---
}

// The one flag the handler writes. 0 = clear.
@(private)
g_signalled: u32

codex_private_paths :: adapter.validate_codex_paths

@(private)
on_signal :: proc "c" (sig: c.int) {
	intrinsics.atomic_store(&g_signalled, 1)
}

@(private)
signal_list :: proc "contextless" () -> [3]c.int {
	return [3]c.int{SIGINT, SIGTERM, SIGHUP}
}

@(private)
restore_defaults :: proc "contextless" () {
	dfl := Sigaction{handler = SIG_DFL}
	for sig in signal_list() {
		_ = c_sigaction(sig, &dfl, nil)
	}
}

@(private)
host_arm :: proc(ctx: rawptr) -> bool {
	intrinsics.atomic_store(&g_signalled, 0)
	act := Sigaction{handler = transmute(uintptr)on_signal} // mask 0, flags 0: no SA_RESTART
	for sig in signal_list() {
		if c_sigaction(sig, &act, nil) != 0 {
			restore_defaults()
			return false
		}
	}
	return true
}

@(private)
host_disarm :: proc(ctx: rawptr) {
	restore_defaults()
}

@(private)
host_cancel_requested :: proc(ctx: rawptr) -> bool {
	return intrinsics.atomic_load(&g_signalled) != 0
}

@(private)
host_now_ms :: proc(ctx: rawptr) -> u64 {
	return c_clock_nsec(CLOCK_MONOTONIC_RAW) / 1_000_000
}

@(private)
host_stdin_is_terminal :: proc(ctx: rawptr) -> bool {
	return c_isatty(0) != 0
}

@(private)
STDIN_POLL_WITNESS :: #config(AICLI_STDIN_POLL_WITNESS, false)

when STDIN_POLL_WITNESS {
	@(private)
	witness_descriptor :: proc(name: cstring) -> (c.int, bool) {
		raw := posix.getenv(name)
		if raw == nil { return -1, false }
		fd: c.int
		for digit in transmute([]u8)string(raw) {
			if digit < '0' || digit > '9' { return -1, false }
			n := c.int(digit - '0')
			if fd > (max(c.int) - n) / 10 { return -1, false }
			fd = fd * 10 + n
		}
		return fd, fd >= 3
	}

	@(private)
	witness_byte :: proc(fd: c.int, value: u8) -> bool {
		byte := value
		for {
			written := c_write(fd, &byte, 1)
			if written == 1 { return true }
			if written >= 0 || c_errno_loc()^ != EINTR { return false }
		}
	}

	// Only the witnessed binary holds the real stdin operation open past its poll.
	@(private)
	witness_stdin_poll :: proc(ctx: rawptr, deadline: u64) -> bool {
		ready, ready_ok := witness_descriptor("AICLI_POLL_READY_FD")
		ack, ack_ok := witness_descriptor("AICLI_POLL_ACK_FD")
		if !ready_ok || !ack_ok || ready == ack || host_cancel_requested(ctx) { return false }
		if !witness_byte(ready, 'P') { return false }
		latched := false
		for host_now_ms(ctx) < deadline {
			if !latched && host_cancel_requested(ctx) {
				if !witness_byte(ready, 'S') { return false }
				latched = true
			}
			pfd := Pollfd{fd = ack, events = POLLIN}
			count := c_poll(&pfd, 1, 25)
			if count == 0 || (count < 0 && c_errno_loc()^ == EINTR) { continue }
			if count < 0 || pfd.revents != POLLIN || !latched { return false }
			byte: u8
			got := c_read(ack, &byte, 1)
			if got < 0 && c_errno_loc()^ == EINTR { continue }
			return got == 1 && byte == 'A'
		}
		return false
	}
}

// Waits at most one slice with poll, then reads once: a signal is seen within
// one slice and is never lost between the check and a blocking read.
@(private)
host_read_stdin :: proc(ctx: rawptr, buf: []u8, deadline_ms: u64) -> (n: int, status: Read_Status) {
	return read_stdin_with_poll(ctx, 0, buf, deadline_ms, c_poll)
}

@(private)
read_stdin_with_poll :: proc(ctx: rawptr, fd: c.int, buf: []u8, deadline_ms: u64, poll_fn: proc "c" (^Pollfd, c.uint, c.int) -> c.int, decision: ^Decision_Live = nil) -> (n: int, status: Read_Status) {
	if len(buf) == 0 {
		return 0, .Failed
	}
	flags := posix.fcntl(posix.FD(fd), .GETFL)
	if flags < 0 || posix.fcntl(posix.FD(fd), .SETFL, flags | O_NONBLOCK) < 0 {
		return 0, .Failed
	}
	nread, status_read := read_stdin_once(ctx, fd, buf, deadline_ms, poll_fn, decision)
	if posix.fcntl(posix.FD(fd), .SETFL, flags) < 0 && decision != nil {
		return 0, .Failed
	}
	return nread, status_read
}

@(private)
read_stdin_once :: proc(ctx: rawptr, fd: c.int, buf: []u8, deadline_ms: u64, poll_fn: proc "c" (^Pollfd, c.uint, c.int) -> c.int, decision: ^Decision_Live) -> (n: int, status: Read_Status) {
	if decision != nil {
		if _, live := decision_poll(decision); !live { return 0, .Again }
	}
	if host_cancel_requested(ctx) { return 0, .Again }
	now := host_now_ms(ctx)
	wait_ms, within_budget := stdin_poll_wait(deadline_ms, now)
	if !within_budget { return 0, .Again }
	pfd := Pollfd{fd = fd, events = POLLIN}
	ready := poll_fn(&pfd, 1, c.int(min(wait_ms, 1000)))
	if ready < 0 {
		if c_errno_loc()^ == EINTR {
			return 0, .Again
		}
		return 0, .Failed
	}
	if ready == 0 {
		when STDIN_POLL_WITNESS {
			if fd == 0 && poll_fn == c_poll && !witness_stdin_poll(ctx, deadline_ms) {
				return 0, .Failed
			}
		}
		return 0, .Again
	}
	if host_cancel_requested(ctx) || host_now_ms(ctx) >= deadline_ms {
		return 0, .Again
	}
	if decision != nil {
		if _, live := decision_poll(decision); !live { return 0, .Again }
	}
	got := c_read(fd, raw_data(buf), uint(len(buf)))
	if got > 0 {
		return got, .Data
	}
	if got == 0 {
		return 0, .Eof
	}
	err := c_errno_loc()^
	if err == EINTR || err == EAGAIN {
		return 0, .Again
	}
	return 0, .Failed
}

// All bytes or false. EPIPE (SIGPIPE is ignored) and every other error fail.
@(private)
host_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	fd: c.int = 1
	if stream == .Err {
		fd = 2
	}
	if stream == .Err {
		flags := posix.fcntl(posix.FD(fd), .GETFL)
		if flags < 0 || posix.fcntl(posix.FD(fd), .SETFL, flags | O_NONBLOCK) < 0 { return false }
		defer _ = posix.fcntl(posix.FD(fd), .SETFL, flags)
		return c_write(fd, raw_data(data), uint(len(data))) == len(data)
	}
	// A full pipe must not trap an armed termination signal in a blocking write.
	flags := posix.fcntl(posix.FD(fd), .GETFL)
	if flags < 0 || posix.fcntl(posix.FD(fd), .SETFL, flags | O_NONBLOCK) < 0 { return false }
	defer _ = posix.fcntl(posix.FD(fd), .SETFL, flags)
	base := raw_data(data)
	off := 0
	for off < len(data) {
		if host_cancel_requested(ctx) { return false }
		wrote := c_write(fd, rawptr(&base[off]), uint(len(data)) - uint(off))
		if wrote > 0 {
			off += wrote
			continue
		}
		if wrote == 0 {
			return false
		}
		err := c_errno_loc()^
		if err == EINTR {
			continue
		}
		if err == EAGAIN {
			pfd := Pollfd{fd = fd, events = POLLOUT}
			ready := c_poll(&pfd, 1, 100)
			if ready < 0 && c_errno_loc()^ != EINTR { return false }
			if ready > 0 && pfd.revents & POLLOUT == 0 { return false }
			continue
		}
		return false
	}
	return true
}

// Publish both segments under one monotonic deadline. The return count includes
// every byte accepted by the kernel, even if the deadline expires during write.
@(private)
host_publish :: proc(ctx: rawptr, data: string) -> (int, bool) {
 flags := posix.fcntl(1, .GETFL)
 if flags < 0 || posix.fcntl(1, .SETFL, flags | O_NONBLOCK) < 0 { return 0, false }
 defer _ = posix.fcntl(1, .SETFL, flags)
 return publish_with_io(ctx, data, host_now_ms, publish_write, publish_wait)
}

@(private)
publish_write :: proc(ctx: rawptr, data: string) -> (int, c.int) {
 n := c_write(1, raw_data(data), uint(len(data)))
 return n, c_errno_loc()^ if n < 0 else 0
}

@(private)
publish_wait :: proc(ctx: rawptr, remaining: u64) -> bool {
 pfd := Pollfd{fd = 1, events = POLLOUT}
 n := c_poll(&pfd, 1, c.int(remaining))
 return n >= 0 || c_errno_loc()^ == EINTR
}

@(private)
publish_with_io :: proc(ctx: rawptr, data: string, now_ms: proc(rawptr) -> u64, write: proc(rawptr, string) -> (int, c.int), wait: proc(rawptr, u64) -> bool) -> (int, bool) {
 deadline := now_ms(ctx) + 1000
 accepted := 0
 for segment in ([2]string{data, "\n"}) {
  off := 0
  for off < len(segment) {
   now := now_ms(ctx)
   if now >= deadline { return accepted, false }
   n, err := write(ctx, segment[off:])
   if n > 0 { off += n; accepted += n; continue }
   if n == 0 { return accepted, false }
   if err == EINTR { continue }
   if err != EAGAIN { return accepted, false }
   now = now_ms(ctx)
   if now >= deadline { return accepted, false }
   if !wait(ctx, deadline - now) { return accepted, false }
  }
 }
 return accepted, true
}

Progress_State :: struct { seen, partial: bool }

@(private)
host_partial_progress :: proc(ctx: rawptr) -> bool {
 return (cast(^Progress_State)ctx).partial
}

// Emit at most one payload-free progress record for a live turn. Regular files
// and non-terminal devices are skipped because their writes can block.
@(private)
progress_emit :: proc(ctx: rawptr, event: agent.Event) -> bool {
 return progress_with_io(ctx, event, progress_write)
}

@(private)
progress_with_io :: proc(ctx: rawptr, event: agent.Event, write: proc(rawptr, string) -> int) -> bool {
 seen := cast(^Progress_State)ctx
 if event.kind != .TextDelta || seen.seen { return true }
 seen.seen = true
 line := "noko codex progress\n"
 wrote := write(ctx, line)
 seen.partial = wrote > 0 && wrote < len(line)
 return true
}

@(private)
progress_write :: proc(ctx: rawptr, line: string) -> int {
 st: posix.stat_t
 if posix.fstat(posix.FD(2), &st) != .OK { return 0 }
 mode := transmute(posix._mode_t)st.st_mode & 0o170000
 if mode != 0o010000 && mode != 0o140000 && c_isatty(2) == 0 { return 0 }
 flags := posix.fcntl(2, .GETFL)
 if flags < 0 || posix.fcntl(2, .SETFL, flags | O_NONBLOCK) < 0 { return 0 }
 defer _ = posix.fcntl(2, .SETFL, flags)
 return c_write(2, raw_data(line), uint(len(line)))
}

// The only production caller of the adapter.
@(private)
host_run :: proc(
	ctx: rawptr,
	step: adapter.Step,
	auth: ^adapter.Authorization,
	launch: adapter.Launch,
	limits: adapter.Limits,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> adapter.Step_Outcome {
	if step.route == .Cursor {
		// No progress sink: the host reports one fixed status line afterwards.
		return adapter.run_cursor_step(step, auth, launch, limits, {}, cancel, a)
	}
	if adapter.is_protocol_route(step.route) {
		// No progress sink: the host reports one fixed status line afterwards.
		return adapter.run_protocol_step(step, auth, limits, {}, cancel, a)
	}
	if step.route == .Codex {
		if !codex_private_paths(launch.executable, launch.working_dir, launch.env[0].value) {
			return adapter.Step_Outcome{reason = .Invalid_Working_Dir, category = .Invalid_Input}
		}
		sink := agent.Event_Sink{ctx = ctx, emit = progress_emit}
		return adapter.run_codex_step(step, auth, launch, limits, sink, cancel, a)
	}
	return adapter.run_claude_step(step, auth, launch, limits, {}, cancel, a)
}

// The HTTP binding classified before the prompt is read. Pure checks first, then
// the one descriptor probe. Nothing is read from a descriptor and nothing dials.
@(private)
host_validate_http :: proc(ctx: rawptr, req: Request) -> Http_Check {
	mode := httpturns.Mode.Public
	if req.test_loopback {
		mode = .Loopback
	}
	switch httpturns.check_binding(
		req.route, adapter.http_provider_name(req.route), req.grant_provider, req.model, req.grant_model,
		req.endpoint, req.grant_endpoint, mode,
	) {
	case .Ok:
	case .Public_Unavailable:
		return .Blocked
	case .Unknown_Provider, .Provider_Mismatch, .Model_Mismatch, .Model_Invalid, .Endpoint_Mismatch, .Endpoint_Invalid:
		return .Invalid
	}
	for fd in ([2]i32{req.credential_fd, req.revoke_fd}) {
		if fd >= 0 && posix.fcntl(posix.FD(fd), .GETFD) < 0 {
			return .Invalid
		}
	}
	return .Ok
}

// The only production caller of the HTTP host. The credential, when one is
// needed, lives in this frame and is wiped before return.
@(private)
host_run_http :: proc(
	ctx: rawptr,
	req: Request,
	prompt: string,
	limits: adapter.Limits,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> (adapter.Step_Outcome, Http_Facts) {
	mode := httpturns.Mode.Public
	if req.test_loopback {
		mode = .Loopback
	}
	probe := httpturns.Fd_Probe{fd = c.int(req.revoke_fd)}
	defer httpturns.fd_close(&probe)
	revoke: httpturns.Revoke
	if req.revoke_fd >= 0 {
		revoke = httpturns.Revoke{ctx = &probe, revoked = httpturns.fd_revoked}
	}
	secret: [httpturns.MAX_CREDENTIAL_BYTES + 1]u8
	defer _ = mem.zero_explicit(raw_data(secret[:]), len(secret))
	credential: string
	if mode == .Public {
		got, ok := httpturns.read_credential(
			c.int(req.credential_fd), secret[:], nil, host_cancel_requested, host_now_ms, limits.absolute_deadline_ms,
		)
		_ = c_close_fd(req.credential_fd)
		if !ok {
			return adapter.Step_Outcome{reason = .Invalid_Environment, category = .Invalid_Input}, {}
		}
		credential = string(secret[:got])
	}
	out, f := httpturns.run(
		httpturns.Run_Input {
			route      = req.route,
			identity   = identity(),
			provider   = adapter.http_provider_name(req.route),
			model      = req.model,
			endpoint   = req.endpoint,
			grant      = httpturns.Grant_Input{provider = req.grant_provider, model = req.grant_model, endpoint = req.grant_endpoint},
			mode       = mode,
			prompt     = prompt,
			credential = credential,
			revoke     = revoke,
			limits     = limits,
		},
		{},
		cancel,
		a,
	)
	return out, Http_Facts {
		status         = f.status,
		fault          = reflect.enum_string(f.latch),
		client_error   = f.client_error,
		client_phase   = f.client_phase,
		possible_write = f.possible_write,
		sends          = f.counts.sends,
		dials          = f.counts.dials,
		writes         = f.counts.writes,
		heads          = f.counts.heads,
		chunks         = f.counts.chunks,
	}
}

@(private)
c_close_fd :: proc(fd: i32) -> bool {
	return posix.close(posix.FD(fd)) == .OK
}

// argv includes the program name, which is never read.
process_main :: proc(argv: []string) -> int {
	ignore := Sigaction{handler = SIG_IGN}
	_ = c_sigaction(SIGPIPE, &ignore, nil)
	args := argv
	if len(args) > 0 {
		args = args[1:]
	}
	progress: Progress_State
	host := Host {
		ctx = &progress,
		partial_progress = host_partial_progress,
		arm               = host_arm,
		disarm            = host_disarm,
		cancel            = agent.Cancel{requested = host_cancel_requested},
		now_ms            = host_now_ms,
		stdin_is_terminal = host_stdin_is_terminal,
		read_stdin        = host_read_stdin,
		write             = host_write,
		publish           = host_publish,
		run               = host_run,
		validate_codex    = codex_private_paths,
		validate_protocol = adapter.validate_protocol_paths,
		validate_cursor   = adapter.validate_cursor_paths,
		validate_http     = host_validate_http,
		run_http          = host_run_http,
		decision_io      = {valid_fd = decision_valid_fd, revoked = decision_fd_revoked,
		                    close_fd = c_close_fd, publish = publish_decision,
		                    pipe_identity = darwin_decision_pipe, secure_pipe = darwin_secure_decision_pipe,
		                    read_public_stdin = darwin_read_decision_stdin, read_credential = httpturns.read_credential},
	}
	return execute(args, host, context.allocator)
}

@(private)
decision_valid_fd :: proc(fd: i32) -> bool {
 return posix.fcntl(posix.FD(fd), .GETFD) >= 0
}

@(private)
decision_fd_revoked :: proc(fd: i32) -> bool {
 probe := httpturns.Fd_Probe{fd = c.int(fd)}
 return httpturns.fd_revoked(&probe)
}

@(private)
publish_decision :: proc(data: string, ctx: rawptr, live: proc(rawptr) -> (u64, bool)) -> bool {
 flags := posix.fcntl(1, .GETFL)
 if flags < 0 || posix.fcntl(1, .SETFL, flags | O_NONBLOCK) < 0 { return false }
 written := publish_decision_line(data, ctx, live, publish_write, decision_output_wait)
 restored := posix.fcntl(1, .SETFL, flags) >= 0
 return written && restored
}

@(private)
decision_output_wait :: proc(ctx: rawptr, now: u64) -> bool {
 s := (^Decision_Live)(ctx)
 wait, within := stdin_poll_wait(s.deadline.start_ms + s.deadline.budget_ms, now)
 if !within { return false }
 pfd := Pollfd{fd = 1, events = POLLOUT}
 ready := c_poll(&pfd, 1, c.int(wait))
 return (ready == 0 || ready < 0 && c_errno_loc()^ == EINTR || ready > 0 && pfd.revents & POLLOUT != 0)
}

@(private)
publish_decision_line :: proc(
 data: string, ctx: rawptr, live: proc(rawptr) -> (u64, bool),
 write: proc(rawptr, string) -> (int, c.int), wait: proc(rawptr, u64) -> bool,
) -> bool {
 // A partial kernel write fails this record. Never start it again.
 for {
  now, ok := live(ctx)
  if !ok { return false }
  n, err := write(ctx, data)
  if n >= 0 {
   _, still_live := live(ctx)
   return n == len(data) && still_live
  }
  if err == EINTR { continue }
  if err != EAGAIN { return false }
  if !wait(ctx, now) { return false }
 }
}
