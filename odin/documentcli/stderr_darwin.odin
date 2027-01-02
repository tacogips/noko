#+build darwin
// The stderr guard of the converter run. Native PDF code logs to fd 2 even without
// CG_PDF_VERBOSE and stderr carries fixed reason codes only, so fd 2 points at a
// read-only /dev/null while the converter runs: its writes fail and print nothing.
// The converter runs only when that state is certain.
package documentcli

import "base:runtime"
import "core:c"
import "core:sys/posix"
import anydoc "../anydoc"
import local "../anydoc/local"

@(private) EBADF :: 9

// The descriptor calls of the guard, so that a test can fail each of them. Every
// errno is 0 on success. `user` is borrowed for the call.
@(private)
Guard_Calls :: struct {
	user:      rawptr,
	// Whether `fd` is open: EBADF when it is closed.
	probe:     proc(user: rawptr, fd: c.int) -> c.int,
	// A close-on-exec copy of `fd` above the standard descriptors.
	dup_above: proc(user: rawptr, fd: c.int) -> (dupfd: c.int, errno: c.int),
	open_null: proc(user: rawptr) -> (fd: c.int, errno: c.int),
	redirect:  proc(user: rawptr, from, to: c.int) -> c.int,
	// Tried once: after a failure the state of the descriptor is unspecified.
	close:     proc(user: rawptr, fd: c.int) -> c.int,
}

@(private)
Stderr_Guard :: struct {
	saved: c.int, // the original stderr, -1 when nothing was redirected
}

@(private)
Convert :: proc(req: ^anydoc.Request, grant: ^local.Grant, probe: ^local.Probe, allocator: runtime.Allocator) -> (anydoc.Batch, anydoc.Reject)

@(private)
dup_above_retry :: proc(calls: Guard_Calls, fd: c.int) -> (dupfd, err: c.int) {
	for _ in 0 ..= EINTR_RETRIES {
		dupfd, err = calls.dup_above(calls.user, fd)
		if err != EINTR {break}
	}
	return
}

@(private)
redirect_retry :: proc(calls: Guard_Calls, from, to: c.int) -> (err: c.int) {
	for _ in 0 ..= EINTR_RETRIES {
		err = calls.redirect(calls.user, from, to)
		if err != EINTR {break}
	}
	return
}

// Moves an owned descriptor off the standard slots. `fd` is consumed: the result is the
// same open file above stderr, or false with nothing left open (as far as close allows).
@(private)
lift_fd :: proc(calls: Guard_Calls, fd: c.int) -> (c.int, bool) {
	if fd > STDERR_FD {return fd, true}
	moved, err := dup_above_retry(calls, fd)
	// The standard slot is freed whether or not the copy was made.
	freed := calls.close(calls.user, fd) == 0
	if err != 0 {return -1, false}
	if !freed {
		_ = calls.close(calls.user, moved)
		return -1, false
	}
	return moved, true
}

// Points fd 2 at /dev/null. A closed stderr stays closed. On failure nothing is
// left open and stderr is as it was, unless putting it back failed too.
@(private)
guard_stderr :: proc(calls: Guard_Calls) -> (Stderr_Guard, bool) {
	none := Stderr_Guard{saved = -1}
	perr: c.int
	for _ in 0 ..= EINTR_RETRIES {
		perr = calls.probe(calls.user, STDERR_FD)
		if perr != EINTR {break}
	}
	if perr == EBADF {return none, true}
	if perr != 0 {return none, false}
	saved, serr := dup_above_retry(calls, STDERR_FD)
	if serr != 0 {return none, false}
	null, oerr := c.int(-1), c.int(0)
	for _ in 0 ..= EINTR_RETRIES {
		null, oerr = calls.open_null(calls.user)
		if oerr != EINTR {break}
	}
	if oerr != 0 {
		_ = calls.close(calls.user, saved)
		return none, false
	}
	// The open may have taken a closed standard slot: move away from it and free it again.
	lifted: bool
	null, lifted = lift_fd(calls, null)
	if !lifted {
		_ = calls.close(calls.user, saved)
		return none, false
	}
	if redirect_retry(calls, null, STDERR_FD) != 0 {
		_ = calls.close(calls.user, null)
		_ = calls.close(calls.user, saved)
		return none, false
	}
	if calls.close(calls.user, null) != 0 {
		_ = redirect_retry(calls, saved, STDERR_FD)
		_ = calls.close(calls.user, saved)
		return none, false
	}
	return Stderr_Guard{saved = saved}, true
}

@(private)
restore_stderr :: proc(calls: Guard_Calls, guard: Stderr_Guard) -> bool {
	if guard.saved < 0 {return true}
	restored := redirect_retry(calls, guard.saved, STDERR_FD) == 0
	closed := calls.close(calls.user, guard.saved) == 0
	return restored && closed
}

// `convert` under the guard. It is not called when the setup is uncertain. A batch
// it returned is handed on also when the restore fails; the caller releases it.
@(private)
run_guarded :: proc(
	calls: Guard_Calls,
	convert: Convert,
	req: ^anydoc.Request,
	grant: ^local.Grant,
	probe: ^local.Probe,
	allocator: runtime.Allocator,
) -> (
	anydoc.Batch,
	anydoc.Reject,
	Run_Failure,
) {
	guard, ok := guard_stderr(calls)
	if !ok {return {}, .None, .Diagnostics}
	batch, reject := convert(req, grant, probe, allocator)
	if !restore_stderr(calls, guard) {return batch, reject, .Diagnostics}
	return batch, reject, .None
}

@(private)
real_guard_calls :: proc() -> Guard_Calls {
	probe :: proc(user: rawptr, fd: c.int) -> c.int {
		return errno() if posix.fcntl(posix.FD(fd), .GETFD) == -1 else 0
	}
	dup_above :: proc(user: rawptr, fd: c.int) -> (c.int, c.int) {
		r := posix.fcntl(posix.FD(fd), .DUPFD_CLOEXEC, c.int(STDERR_FD + 1))
		return r, errno() if r < 0 else 0
	}
	open_null :: proc(user: rawptr) -> (c.int, c.int) {
		r := c.int(posix.open("/dev/null", {.CLOEXEC}))
		return r, errno() if r < 0 else 0
	}
	redirect :: proc(user: rawptr, from, to: c.int) -> c.int {
		return errno() if c_dup2(from, to) < 0 else 0
	}
	close :: proc(user: rawptr, fd: c.int) -> c.int {
		return errno() if posix.close(posix.FD(fd)) != .OK else 0
	}
	return Guard_Calls{probe = probe, dup_above = dup_above, open_null = open_null, redirect = redirect, close = close}
}
