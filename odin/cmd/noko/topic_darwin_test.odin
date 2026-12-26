#+build darwin
#+test
package main

import topics "../../topics"
import "core:c"
import "core:sys/posix"
import "core:testing"

@(test)
topic_paths_resolve_against_the_invocation_directory :: proc(t: ^testing.T) {
	out: [topics.MAX_ROOT]u8
	n, ok := topic_absolute(nil, "/synthetic/child", out[:])
	testing.expect(t, ok)
	testing.expect_value(t, string(out[:n]), "/synthetic/child")
	n, ok = topic_absolute(nil, "child", out[:])
	testing.expect(t, ok && n > len("/child") && out[0] == '/')
	testing.expect_value(t, string(out[n - len("/child"):n]), "/child")
	_, ok = topic_absolute(nil, "", out[:])
	testing.expect(t, !ok)
	small: [4]u8
	_, ok = topic_absolute(nil, "/too-long", small[:])
	testing.expect(t, !ok)
}

@(test)
topic_probe_refuses_missing_and_non_repository_roots :: proc(t: ^testing.T) {
	out: [topics.MAX_ROOT]u8
	for path in ([]string{"/", "/synthetic-missing-topic-root", "/dev/null", "/a\x00b"}) {
		_, ok := topic_repository_root(nil, path, out[:])
		testing.expectf(t, !ok, "%q must be refused", path)
	}
}

@(private = "file")
SCRIPT_PID :: c.int(4242)

// One scripted answer of wait.
@(private = "file")
Script_Step :: struct {
	done:  c.int,
	error: posix.Errno,
}

@(private = "file")
Script :: struct {
	steps:       []Script_Step,
	next:        int,
	expire_at:   int, // waits answered before the deadline has passed, -1 never
	kill_fails:  bool,
	collections: int,
	kills:       int,
	late_kills:  int, // signals after a collection or a lost child
	lost:        bool,
	waits:       int, // every call, including one beyond the script
	blocking:    int, // calls without TOPIC_WNOHANG
	late_waits:  int, // calls after a collection or a lost child
	pauses:      int,
}

@(private = "file")
script_wait :: proc(ctx: rawptr, pid: c.int, status: ^c.int, options: c.int) -> (done: c.int, error: posix.Errno) {
	script := (^Script)(ctx)
	script.waits += 1
	if options != TOPIC_WNOHANG {script.blocking += 1}
	if script.collections > 0 || script.lost {script.late_waits += 1}
	if script.next >= len(script.steps) {
		script.lost = true
		return -1, .ECHILD
	}
	step := script.steps[script.next]
	script.next += 1
	if step.done == pid {script.collections += 1}
	if step.done < 0 && step.error == .ECHILD {script.lost = true}
	return step.done, step.error
}

@(private = "file")
script_kill :: proc(ctx: rawptr, pid: c.int) -> bool {
	script := (^Script)(ctx)
	script.kills += 1
	if script.collections > 0 || script.lost {script.late_kills += 1}
	return !script.kill_fails
}

@(private = "file")
script_expired :: proc(ctx: rawptr) -> bool {
	script := (^Script)(ctx)
	return script.expire_at >= 0 && script.next >= script.expire_at
}

@(private = "file")
script_pause :: proc(ctx: rawptr) {(^Script)(ctx).pauses += 1}

@(private = "file")
run_script :: proc(script: ^Script) -> Topic_Collect {
	status: c.int
	return topic_collect({script, script_wait, script_kill, script_expired, script_pause}, SCRIPT_PID, &status)
}

@(test)
topic_child_is_collected_once_and_never_signalled_afterwards :: proc(t: ^testing.T) {
	running := Script_Step{done = 0}
	exited := Script_Step{done = SCRIPT_PID}
	interrupted := Script_Step{done = -1, error = .EINTR}
	gone := Script_Step{done = -1, error = .ECHILD}

	ordinary := Script{steps = {running, interrupted, exited}, expire_at = -1}
	testing.expect_value(t, run_script(&ordinary), Topic_Collect.Exited)
	testing.expect(t, ordinary.collections == 1 && ordinary.kills == 0)

	// The deadline passes, then the final wait is interrupted twice.
	slow := Script{steps = {running, interrupted, interrupted, exited}, expire_at = 1}
	testing.expect_value(t, run_script(&slow), Topic_Collect.Timed_Out)
	testing.expect_value(t, slow.collections, 1)
	testing.expect_value(t, slow.kills, 1)
	testing.expect_value(t, slow.late_kills, 0)
	testing.expect_value(t, slow.next, 4)

	broken := Script{steps = {running, gone}, expire_at = 1}
	testing.expect_value(t, run_script(&broken), Topic_Collect.Failed)
	testing.expect(t, broken.kills == 1 && broken.late_kills == 0 && broken.collections == 0)

	lost := Script{steps = {gone}, expire_at = 0}
	testing.expect_value(t, run_script(&lost), Topic_Collect.Failed)
	testing.expect_value(t, lost.kills, 0)

	// A signal that could not be delivered must not end in a blocking wait, yet
	// an exit that is already there is collected once.
	stuck := Script{steps = {running, exited}, expire_at = 1, kill_fails = true}
	testing.expect_value(t, run_script(&stuck), Topic_Collect.Failed)
	testing.expect_value(t, stuck.waits, 2)
	testing.expect_value(t, stuck.blocking, 0)
	testing.expect(t, stuck.kills == 1 && stuck.collections == 1 && stuck.late_kills == 0 && stuck.late_waits == 0)
}

@(test)
topic_failed_signal_polls_for_an_exit_within_a_bound :: proc(t: ^testing.T) {
	running := Script_Step{done = 0}
	exited := Script_Step{done = SCRIPT_PID}
	interrupted := Script_Step{done = -1, error = .EINTR}
	gone := Script_Step{done = -1, error = .ECHILD}
	broken := Script_Step{done = -1, error = .EINVAL}
	// The first step answers the poll before the deadline; the rest follow the signal.
	Row :: struct {
		steps:                      []Script_Step,
		waits, collections, pauses: int,
	}
	// More answers than the budget, so the fake's implicit ECHILD cannot end a loop.
	endless_running, endless_interrupted: [3 * TOPIC_CLEANUP_POLLS]Script_Step
	for &step in endless_running {step = running}
	for &step in endless_interrupted {step = interrupted}
	endless_interrupted[0] = running
	rows := [?]Row {
		{{running, interrupted, exited}, 3, 1, 0},
		{{running, gone, exited}, 2, 0, 0},
		{{running, broken, exited}, 2, 0, 0},
		{endless_interrupted[:], 1 + TOPIC_CLEANUP_POLLS, 0, 0},
		{endless_running[:], 1 + TOPIC_CLEANUP_POLLS, 0, TOPIC_CLEANUP_POLLS},
	}
	for row, index in rows {
		script := Script{steps = row.steps, expire_at = 1, kill_fails = true}
		testing.expectf(t, run_script(&script) == .Failed, "row %d", index)
		testing.expectf(t, script.waits == row.waits, "row %d: %d waits", index, script.waits)
		testing.expectf(t, script.collections == row.collections, "row %d: collections", index)
		testing.expectf(t, script.pauses == row.pauses, "row %d: %d pauses", index, script.pauses)
		testing.expectf(t, script.kills == 1 && script.late_kills == 0, "row %d: signals", index)
		testing.expectf(t, script.blocking == 0 && script.late_waits == 0, "row %d: waits", index)
	}
}
