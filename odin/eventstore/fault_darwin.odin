#+build darwin
package eventstore

// Cooperative cancellation and the deterministic fault points of the race and
// crash fixtures.
//
// The shipped command has no fault point and never reads the environment. A
// binary built with -define:EVENTSTORE_FAULTS=true reads NOKO_EVENTS_FAULT as
// ACTION@POINT and acts once at the named point.
//
//   crash   leave the process at once with status 86, as a killed child
//   cancel  raise the cancellation flag, as a delivered signal would
//   fail    make the next write at the point fail as a full disk
//   hold    write reached-POINT in the directory NOKO_EVENTS_BARRIER, then wait
//           a bounded time for release-POINT there
//
// Points: receive-write, receive-committed, issue-before, issue-write,
// issue-committed, stage-written, publish-linked, publish-synced,
// mark-before, ack-verified, ack-write, ack-committed, occurrence-write,
// occurrence-binding, occurrence-commit, occurrence-committed, hook-migrate,
// hook-repair, hook-before, hook-write, hook-committed. Bound stores add
// arm-before, arm-write, arm-committed, link-before, mark-committed,
// reconcile-write and reconcile-committed.

import "base:intrinsics"
import "core:sys/posix"
import "core:time"

EVENTSTORE_FAULTS :: #config(EVENTSTORE_FAULTS, false)

@(private)
cancel_flag: u32

// Async-signal safe. The command installs it for SIGINT and SIGTERM.
request_cancel :: proc "c" () {
	intrinsics.atomic_store(&cancel_flag, 1)
}

// Clears the flag. Used by tests that run several operations in one process.
clear_cancel :: proc "contextless" () {
	intrinsics.atomic_store(&cancel_flag, 0)
}

@(private)
cancel_requested :: proc "contextless" () -> bool {
	return intrinsics.atomic_load(&cancel_flag) != 0
}

// True when a fail fault is injected at point.
@(private)
fault :: proc(point: string) -> bool {
	when EVENTSTORE_FAULTS {
		return fault_act(point)
	} else {
		return false
	}
}

@(private = "file")
BARRIER_POLLS :: 2000
@(private = "file")
BARRIER_WAIT :: 10 * time.Millisecond

@(private = "file")
fault_act :: proc(point: string) -> bool {
	env := posix.getenv("NOKO_EVENTS_FAULT")
	if env == nil {
		return false
	}
	spec := string(env)
	at := -1
	for i in 0 ..< len(spec) {
		if spec[i] == '@' {
			at = i
			break
		}
	}
	if at < 0 || spec[at + 1:] != point {
		return false
	}
	switch spec[:at] {
	case "crash":
		ev_exit(86)
	case "cancel":
		request_cancel()
	case "fail":
		return true
	case "hold":
		barrier_hold(point)
	}
	return false
}

@(private = "file")
barrier_path :: proc(buf: []u8, dir: string, prefix: string, point: string) -> bool {
	if len(dir) + len(prefix) + len(point) + 1 > len(buf) {
		return false
	}
	n := copy(buf, dir)
	n += copy(buf[n:], prefix)
	n += copy(buf[n:], point)
	buf[n] = 0
	return true
}

@(private = "file")
barrier_hold :: proc(point: string) {
	env := posix.getenv("NOKO_EVENTS_BARRIER")
	if env == nil {
		return
	}
	dir := string(env)
	buf: [PATH_MAX]u8
	if !barrier_path(buf[:], dir, "/reached-", point) {
		return
	}
	fd := ev_openat(-2, cstring(&buf[0]), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, i32(0o600))
	if fd >= 0 {
		ev_close(fd)
	}
	if !barrier_path(buf[:], dir, "/release-", point) {
		return
	}
	for _ in 0 ..< BARRIER_POLLS {
		s: posix.stat_t
		if posix.stat(cstring(&buf[0]), &s) == .OK {
			return
		}
		time.sleep(BARRIER_WAIT)
	}
}
