#+build darwin
package eventstore

// Cooperative cancellation, the caller's time budget and the deterministic fault points of the race and
// crash fixtures.
//
// The shipped command has no fault point and never reads the environment. A
// binary built with -define:EVENTSTORE_FAULTS=true reads NOKO_EVENTS_FAULT as
// ACTION@POINT and acts once at the named point.
//
//   crash   leave the process at once with status 86, as a killed child
//   cancel  raise the cancellation flag, as a delivered signal would
//   fail    make the next write at the point fail as a full disk
//   expire  spend the caller's time budget, as a slow machine would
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
//
// The COMMIT points commit-receive, commit-issue, commit-arm, commit-mark,
// commit-uncertain, commit-ack, commit-reconcile, commit-occurrence and
// commit-hook take two more actions:
//
//   stuck  fail the COMMIT and the ROLLBACK after it: the transaction stays open
//   lost   commit durably, then report the COMMIT as failed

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

// One monotonic time budget the caller fixed when its exchange started. The
// zero value is unbounded.
Budget :: struct {
	start:    time.Tick,
	limit_ns: i64,
}

// Only a fault build raises it.
@(private)
expire_flag: u32

@(private)
budget_expired :: proc(b: Budget) -> bool {
	if b.limit_ns <= 0 {
		return false
	}
	when EVENTSTORE_FAULTS {
		if intrinsics.atomic_load(&expire_flag) != 0 {
			return true
		}
	}
	return i64(time.tick_since(b.start)) >= b.limit_ns
}

// Why work must stop before its next effect. Cancellation wins over expiry.
@(private)
halted :: proc(b: Budget) -> Error {
	if cancel_requested() {
		return .Cancelled
	}
	return .Expired if budget_expired(b) else .None
}

// The check before a read whose cost grows with the history, for a caller that
// set a budget. An unbudgeted caller runs to the end, cancelled or not. The
// check is between statements: a statement already running is not interrupted.
@(private)
read_halted :: proc(b: Budget) -> Error {
	if b.limit_ns <= 0 {
		return .None
	}
	return halted(b)
}

// Fault builds spend the budget while a chosen read runs and count the reads
// that still start afterwards.
@(private)
Scan_Probe :: struct {
	during:  cstring, // the read in which the budget is spent, nil when unarmed
	skip:    int, // earlier runs of it that pass
	cancel:  bool, // a cancellation arrives together with the expiry
	tripped: bool,
	later:   int,
}

when EVENTSTORE_FAULTS {
	@(private)
	scan_probe: Scan_Probe

	@(private)
	scan_probe_read :: proc(sql: cstring) {
		if scan_probe.tripped {
			scan_probe.later += 1
			return
		}
		if scan_probe.during == nil || string(sql) != string(scan_probe.during) {
			return
		}
		if scan_probe.skip > 0 {
			scan_probe.skip -= 1
			return
		}
		scan_probe.tripped = true
		intrinsics.atomic_store(&expire_flag, 1)
		if scan_probe.cancel {
			request_cancel()
		}
	}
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

// The action named for point, empty when there is none.
@(private = "file")
fault_action :: proc(point: string) -> string {
	env := posix.getenv("NOKO_EVENTS_FAULT")
	if env == nil {
		return ""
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
		return ""
	}
	return spec[:at]
}

@(private)
Commit_Fault :: enum u8 {
	None,
	Stuck,
	Lost,
}

@(private)
commit_fault :: proc(point: string) -> Commit_Fault {
	switch fault_action(point) {
	case "stuck":
		return .Stuck
	case "lost":
		return .Lost
	}
	return .None
}

@(private = "file")
fault_act :: proc(point: string) -> bool {
	switch fault_action(point) {
	case "crash":
		ev_exit(86)
	case "cancel":
		request_cancel()
	case "fail":
		return true
	case "expire":
		intrinsics.atomic_store(&expire_flag, 1)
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
