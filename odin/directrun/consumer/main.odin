package main

// External consumer of the public directrun surface: grammar, delegation and
// one decision cycle. It opens no store and starts nothing.

import "core:fmt"
import "core:os"
import dr ".."

run :: proc() -> bool {
	options, refusal := dr.parse_run({"w.json", "--timeout-ms", "9"})
	if refusal.code != .None {return false}
	buf: [dr.MAX_DELEGATED]string
	tail := dr.delegated_tail(&options, &buf)
	if len(tail) != 3 || tail[0] != "--deadline-ms" || tail[2] != "w.json" {return false}
	identity := dr.call_fingerprint({}, {}, {})
	facts := dr.Call_Facts{
		run_right = true, caller_live = true, caller_match = true, target_live = true, target_match = true,
		same_authority = true, distinct_workflows = true, target_admitted = true, route_approved = true,
		max_steps = 1, host_max = 1, plan_max = 1, timeout_ms = 1,
	}
	state, reserved := dr.reserve({}, identity, 1)
	if !reserved {return false}
	verdict: dr.Verdict
	state, verdict = dr.issue(state, identity, facts)
	if verdict != .Issue {return false}
	joined, settled: bool
	state, joined = dr.join(state, 1)
	state, settled = dr.settle(state, identity, 1, .Completed, false, false)
	return joined && settled && state.status == .Completed
}

main :: proc() {
	if !run() {
		fmt.eprintln("directrun consumer failed")
		os.exit(1)
	}
	fmt.println("directrun consumer ok")
}
