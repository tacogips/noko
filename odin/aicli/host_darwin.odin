#+build darwin
package aicli

// The real Host and `process_main` (design sections 6 and 10). macOS only,
// like the adapter's Claude path.
//
// Difference from design section 2, recorded in implementation.md: the signal,
// poll, read and write calls are declared directly against libc, as
// vendor/miko/process does, instead of through core:sys/posix, whose exact
// surface could not be confirmed in this session. The handler only stores one
// atomic flag. SA_RESTART is never set, so a blocking call returns EINTR.
//
// This package never spawns: Host.run only forwards to adapter.run_claude_step.

import "base:intrinsics"
import "core:c"
import "core:mem"
import "../adapter"
import codexturn "../codexturn"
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
host_read_stdin :: proc(ctx: rawptr, buf: []u8, wait_ms: u64) -> (n: int, status: Read_Status) {
	if len(buf) == 0 {
		return 0, .Failed
	}
	pfd := Pollfd{fd = 0, events = POLLIN}
	ready := c_poll(&pfd, 1, c.int(min(wait_ms, 1000)))
	if ready < 0 {
		if c_errno_loc()^ == EINTR {
			return 0, .Again
		}
		return 0, .Failed
	}
	if ready == 0 {
		return 0, .Again
	}
	got := c_read(0, raw_data(buf), uint(len(buf)))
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
	base := raw_data(data)
	off := 0
	for off < len(data) {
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
			_ = c_poll(&pfd, 1, 100)
			continue
		}
		return false
	}
	return true
}

@(private)
host_run_codex :: proc(
	ctx: rawptr,
	profile: codexturn.Profile,
	input: codexturn.Input,
	hooks: codexturn.Hooks,
	a: mem.Allocator,
) -> codexturn.Result {
	return codexturn.run(profile, input, hooks, a)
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
	host := Host {
		arm               = host_arm,
		disarm            = host_disarm,
		cancel            = agent.Cancel{requested = host_cancel_requested},
		now_ms            = host_now_ms,
		stdin_is_terminal = host_stdin_is_terminal,
		read_stdin        = host_read_stdin,
		write             = host_write,
		run               = host_run,
		run_codex         = host_run_codex,
	}
	return execute(args, host, context.allocator)
}
