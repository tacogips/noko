#+build darwin
package main

// Replays TaskRun model inputs through the public run decisions. stdin holds one
// op per line and each output line is the resulting world. Completion is modelled
// as a task that still needs human acceptance, so a rerun can follow.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import tc "../../../odin/taskcommand"

World :: struct {
	state:   string,
	facts:   tc.Admit_Facts,
	lease:   tc.Lease_Facts,
	status:  tc.Session_Status,
	started: bool,
	looping: bool,
	orphan:  bool, // fenced by an external reconcile
	exit:    int,
	writes:  int,
	reason:  tc.Run_Refusal,
}

start :: proc() -> World {
	return {
		state = "ready",
		facts = {
			preflighted = true, runnable_state = true, consistent = true, version = 1, expected = 1,
			dependencies_met = true, local_placement = true, guard_supported = true, prior_reconciled = true,
			prior_latest = true,
		},
		lease = {fence_matches = true, digest_matches = true, unexpired = true},
		exit = -1,
	}
}

admit :: proc(w: ^World) {
	w.facts.runnable_state = w.state == "ready" || w.state == "scheduled"
	w.facts.scheduled = w.state == "scheduled"
	w.facts.busy = w.lease.active
	w.facts.cancel_pending = w.lease.cancel_pending
	verdict := tc.admit(w.facts)
	w.reason = verdict.refusal
	if verdict.refusal != .None {return}
	w.writes += 1
	w.state = "running"
	w.facts.version, w.facts.expected, w.facts.fence = verdict.version, verdict.version, verdict.fence
	w.facts.prior_attempt, w.facts.rerun_authorized, w.facts.prior_reconciled = true, false, false
	w.facts.prior_generation += 1
	w.lease = {active = true, fence_matches = true, digest_matches = true, unexpired = true}
	w.status, w.started, w.looping, w.orphan, w.exit = .Running, true, false, false, -1
}

// Applies an accepted close of the attempt.
finish :: proc(w: ^World, verdict: tc.Settlement) -> bool {
	w.reason = verdict.refusal
	if verdict.refusal != .None {return false}
	w.writes += 1
	w.state = verdict.state
	w.facts.version, w.facts.expected, w.facts.fence = verdict.version, verdict.version, verdict.fence
	w.facts.prior_superseded, w.facts.prior_reconciled = verdict.fence, true
	w.lease.active = false
	return true
}

close_facts :: proc(w: ^World) -> tc.Close_Facts {
	return {
		running = w.state == "running", lease = w.lease, human_decides = true,
		version = w.facts.version, fence = w.facts.fence,
	}
}

settle :: proc(w: ^World) {
	if !finish(w, tc.settle({
		running = w.state == "running", lease = w.lease, status = w.status,
		version = w.facts.version, fence = w.facts.fence,
	})) {return}
	failure := tc.LOOP_NOT_CONVERGING if w.looping else ""
	w.exit = tc.run_exit_code(w.status, failure, false, false, w.status == .Suspended)
}

cancel_settle :: proc(w: ^World) {
	if !finish(w, tc.cancel_run(close_facts(w))) {return}
	w.lease.cancel_pending = false
	w.exit = tc.run_exit_code(.Cancelled, "", false, false, false)
}

abort :: proc(w: ^World) {
	if !finish(w, tc.abort_run(close_facts(w))) {return}
	w.exit = tc.run_exit_code(w.status, "", false, true, false)
}

orphan :: proc(w: ^World) {
	if w.state != "running" || !w.lease.active || w.lease.unexpired || w.lease.cancel_pending {return}
	w.writes += 1
	w.lease.active, w.orphan = false, true
	w.facts.version += 1
	w.facts.expected = w.facts.version
	w.facts.fence += 1
	w.facts.prior_superseded = w.facts.fence
}

rerun :: proc(w: ^World) {
	recovered := w.orphan && tc.recoverable({
		running = w.state == "running", terminal = true, fenced = true,
		superseded_by_fence = w.facts.prior_superseded, task_fence = w.facts.fence,
		leased = w.lease.active, cancel_pending = w.lease.cancel_pending,
	})
	if (w.state != "needsDecision" && !recovered) || w.lease.cancel_pending {return}
	w.state = "scheduled"
	w.facts.version += 1
	w.facts.expected = w.facts.version
	w.facts.rerun_authorized, w.facts.prior_reconciled, w.orphan = true, true, false
}

perform :: proc(w: ^World, op: string) -> bool {
	w.reason = .None
	switch op {
	case "init": w^ = start()
	case "unregistered", "badCallee": w.facts.preflighted = false
	case "admit": admit(w)
	case "renew": w.reason = tc.lease_stop(w.lease)
	case "loseLease": w.lease.active = false
	case "expire": w.lease.unexpired = false
	case "wrongFence": w.lease.fence_matches = false
	case "wrongSecret": w.lease.digest_matches = false
	case "cancel": w.lease.cancel_pending = true
	case "reserve": w.facts.reserved = true
	case "unreconciled": w.facts.prior_reconciled = false
	case "stalePrior": w.facts.prior_superseded -= 1
	case "complete": w.status, w.looping, w.started = .Completed, false, true
	case "suspend": w.status, w.looping, w.started = .Suspended, false, true
	case "diverge": w.status, w.looping, w.started = .Failed, true, true
	case "settle": settle(w)
	case "cancelSettle": cancel_settle(w)
	case "abort": abort(w)
	case "orphan": orphan(w)
	case "rerun": rerun(w)
	case: return false
	}
	return true
}

status_name :: proc(w: ^World) -> string {
	if !w.started {return "none"}
	return "looping" if w.looping else tc.SESSION_STATUS_NAMES[w.status]
}

main :: proc() {
	input: [64 * 1024]u8
	total := 0
	for total < len(input) {
		n := posix.read(posix.STDIN_FILENO, raw_data(input[total:]), uint(len(input) - total))
		if n <= 0 {break}
		total += int(n)
	}
	w := start()
	rest := string(input[:total])
	for line in strings.split_lines_iterator(&rest) {
		if !perform(&w, line) {os.exit(2)}
		f := w.facts
		fmt.println(w.state, f.version, f.expected, f.fence, int(f.preflighted), int(w.lease.fence_matches),
			int(w.lease.digest_matches), int(w.lease.active), status_name(&w), int(f.prior_attempt),
			int(f.rerun_authorized), int(w.lease.cancel_pending), int(w.lease.unexpired), int(f.reserved),
			int(f.prior_reconciled), f.prior_superseded, int(w.orphan), w.exit, w.writes, w.reason)
	}
}
