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
import "core:sys/posix"
import "../adapter"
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

// Waits at most one slice with poll, then reads once: a signal is seen within
// one slice and is never lost between the check and a blocking read.
@(private)
host_read_stdin :: proc(ctx: rawptr, buf: []u8, deadline_ms: u64) -> (n: int, status: Read_Status) {
	return read_stdin_with_poll(ctx, 0, buf, deadline_ms, c_poll)
}

@(private)
read_stdin_with_poll :: proc(ctx: rawptr, fd: c.int, buf: []u8, deadline_ms: u64, poll_fn: proc "c" (^Pollfd, c.uint, c.int) -> c.int) -> (n: int, status: Read_Status) {
	if len(buf) == 0 {
		return 0, .Failed
	}
	flags := posix.fcntl(posix.FD(fd), .GETFL)
	if flags < 0 || posix.fcntl(posix.FD(fd), .SETFL, flags | O_NONBLOCK) < 0 {
		return 0, .Failed
	}
	defer _ = posix.fcntl(posix.FD(fd), .SETFL, flags)
	if host_cancel_requested(ctx) { return 0, .Again }
	now := host_now_ms(ctx)
	wait_ms, live := stdin_poll_wait(deadline_ms, now)
	if !live { return 0, .Again }
	pfd := Pollfd{fd = fd, events = POLLIN}
	ready := poll_fn(&pfd, 1, c.int(min(wait_ms, 1000)))
	if ready < 0 {
		if c_errno_loc()^ == EINTR {
			return 0, .Again
		}
		return 0, .Failed
	}
	if ready == 0 {
		return 0, .Again
	}
	if host_cancel_requested(ctx) || host_now_ms(ctx) >= deadline_ms {
		return 0, .Again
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
	}
	return execute(args, host, context.allocator)
}
