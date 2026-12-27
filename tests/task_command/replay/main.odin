#+build darwin
package main

// Replays model inputs through the public decisions used before commit. stdin
// holds one op per line and each output line is the resulting world.

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import tc "../../../odin/taskcommand"

TASK :: `{"id":"t","intentId":"i","dependsOn":[],"title":"t","instruction":"review","completion":{"gates":[{"id":"g","stepId":"s","required":true}],"verification":[{"name":"v"}],"acceptance":[],"requiresHumanAccept":true},"guard":{"onViolation":"fail"},"director":{"deterministic":{"rerunOnAdapterFailure":true,"rerunOnNodeTimeout":true,"rerunOnInactivity":true,"recoverOnGateRejection":true,"handoverOnInactivity":false},"humanEscalation":{"escalateOnGuardViolation":true}},"trigger":{"kind":"manual"},"state":"needsDecision","version":3,"fence":2}`
OUTCOME :: `{"sessionStatus":"completed","gateResults":[{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"accepted","severityCounts":{"high":0,"medium":0,"low":0},"blockingFindings":[],"residualRisks":[],"diagnostics":[]}]}`
NO_OUTCOME :: `{"sessionStatus":"completed","gateResults":[]}`
VERIFIED :: `{"kind":"verification","payload":{"id":"v","outcome":"passed"}}`
FAILED :: `{"kind":"verification","payload":{"id":"v","outcome":"failed"}}`
ACCEPTED :: `{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"accepted","blockingFindingCount":0}}`
REJECTED :: `{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"rejected","blockingFindingCount":0}}`
WRONG_STEP :: `{"kind":"gate","payload":{"gateId":"g","stepId":"other","stepExecutionId":"e","decision":"accepted","blockingFindingCount":0}}`
WRONG_EXECUTION :: `{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"old","decision":"accepted","blockingFindingCount":0}}`
POISON :: `{"kind":"gate","payload":{}}`

World :: struct {
	state:    string,
	facts:    tc.Facts,
	handover: bool,
	schema:   bool,
	writes:   int,
	reason:   tc.Refusal,
	start_refusal: tc.Run_Refusal,
	evidence: [1024]string, // stable literal inputs, in arrival order
	record_count: int,
	missing_outcome, open_finding: bool,
}

start :: proc() -> World {
	return {
		state = "needsDecision",
		facts = {
			needs_decision = true, version = 3, expected = 3, fence = 2, superseded_by_fence = 2,
			reconciled = true, latest = true,
		},
		handover = true,
		schema = true,
		evidence = {0 = VERIFIED, 1 = ACCEPTED},
		record_count = 2,
	}
}

settle :: proc(w: ^World, choice: tc.Choice) {
	verdict := tc.decide(choice, w.facts)
	w.reason = verdict.refusal
	if verdict.refusal != .None {return}
	w.writes += 1
	w.facts.version, w.facts.fence = verdict.version, verdict.fence
	if verdict.effect == .Cancel_Request {
		w.facts.cancel_pending = true
		return
	}
	w.state = tc.effect_state(verdict.effect)
	w.facts.needs_decision = false
}

reply :: proc(w: ^World) {
	verdict := tc.decide_answer({
		sealed = w.handover,
		listed = true,
		matches = 1,
		schema = .Accepted if w.schema else .Rejected,
		linked = true,
		waiting = w.state == "waiting",
		version = w.facts.version,
		fence = w.facts.fence,
	})
	w.reason = verdict.refusal
	if verdict.refusal != .None {return}
	w.writes += 1
	w.facts.version, w.facts.fence = verdict.version, verdict.fence
	w.facts.reserved = true
	w.state = tc.effect_state(verdict.effect)
}

record :: proc(w: ^World, row: string) -> bool {
	if w.record_count >= len(w.evidence) {return false}
	w.evidence[w.record_count] = row
	w.record_count += 1
	return true
}

read_completion :: proc(w: ^World) -> bool {
	storage: virtual.Arena
	if virtual.arena_init_growing(&storage) != nil {return false}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	raw, parsed := tc.json_parse(TASK, arena)
	if !parsed {return false}
	task, typed := tc.decode_record(raw, .Task, arena)
	if !typed {return false}
	outcome, valid := tc.json_parse(NO_OUTCOME if w.missing_outcome else OUTCOME, arena)
	if !valid {return false}
	facts := tc.Acceptance_Input{task_id = "t", task = task, outcome = outcome, evidence = w.evidence[:w.record_count]}
	if w.open_finding {
		facts.findings = {{"f", `{"severity":"high","status":"open"}`}}
	}
	w.facts.accept_clear = tc.acceptance_clear(facts, arena)
	return true
}

perform :: proc(w: ^World, op: string) -> bool {
	w.reason = .None
	switch op {
	case "init": w^ = start()
	case "stale":
		if w.facts.expected > 0 {w.facts.expected -= 1}
	case "wrongFence": w.facts.superseded_by_fence = w.facts.fence - 1
	case "busy": w.facts.busy = true
	case "reserve": w.facts.reserved = true
	case "dropEvidence": w.missing_outcome = true
	case "appendRejected": if !record(w, REJECTED) {return false}
	case "appendAccepted": if !record(w, ACCEPTED) {return false}
	case "wrongGateStep": if !record(w, WRONG_STEP) {return false}
	case "wrongGateExecution": if !record(w, WRONG_EXECUTION) {return false}
	case "poisonGate": if !record(w, POISON) {return false}
	case "failVerification": if !record(w, FAILED) {return false}
	case "openFinding": w.open_finding = true
	case "exhaust": w.facts.version, w.facts.expected = tc.MAX_COUNTER, u64(tc.MAX_COUNTER)
	case "park":
		w.state = "waiting"
		w.facts.needs_decision = false
	case "breakHandover": w.handover = false
	case "refuseSchema": w.schema = false
	case "answer", "accept", "reject", "rerun", "cancel", "startAfterAnswer":
	case: return false
	}
	if !read_completion(w) {return false}
	switch op {
	case "answer": reply(w)
	case "startAfterAnswer":
		advance := tc.admit({
			preflighted = true, runnable_state = w.state == "scheduled", scheduled = w.state == "scheduled", consistent = true,
			version = w.facts.version, expected = w.facts.version, fence = w.facts.fence,
			reserved = w.facts.reserved, dependencies_met = true, local_placement = true, guard_supported = true,
			prior_attempt = true, prior_latest = true, prior_generation = 1, prior_reconciled = true,
		})
		w.start_refusal = advance.refusal
		if advance.refusal == .None {
			w.facts.version, w.facts.fence = advance.version, advance.fence
			w.state = "running"
			w.writes += 1
		}
	case "accept": settle(w, .Accept)
	case "reject": settle(w, .Reject)
	case "rerun": settle(w, .Rerun)
	case "cancel": settle(w, .Cancel)
	}
	return true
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
		reason: any = w.reason
		if line == "startAfterAnswer" {reason = w.start_refusal}
		fmt.println(w.state, f.version, f.expected, f.fence, f.superseded_by_fence, int(f.busy), int(f.reserved),
			int(f.accept_clear), int(f.cancel_pending), int(w.handover), int(w.schema), w.writes, reason)
	}
}
