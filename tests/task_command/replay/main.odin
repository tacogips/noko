#+build darwin
package main

// Replays model inputs through the public decisions used before commit. stdin
// holds one op per line and each output line is the resulting world.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import tc "../../../odin/taskcommand"

World :: struct {
	state:    string,
	facts:    tc.Facts,
	handover: bool,
	schema:   bool,
	writes:   int,
	reason:   tc.Refusal,
}

start :: proc() -> World {
	return {
		state = "needsDecision",
		facts = {
			needs_decision = true, version = 3, expected = 3, fence = 2, superseded_by_fence = 2,
			reconciled = true, latest = true, accept_clear = true,
		},
		handover = true,
		schema = true,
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

perform :: proc(w: ^World, op: string) -> bool {
	w.reason = .None
	switch op {
	case "init": w^ = start()
	case "stale":
		if w.facts.expected > 0 {w.facts.expected -= 1}
	case "wrongFence": w.facts.superseded_by_fence = w.facts.fence - 1
	case "busy": w.facts.busy = true
	case "reserve": w.facts.reserved = true
	case "dropEvidence": w.facts.accept_clear = false
	case "exhaust": w.facts.version, w.facts.expected = tc.MAX_COUNTER, u64(tc.MAX_COUNTER)
	case "park":
		w.state = "waiting"
		w.facts.needs_decision = false
	case "breakHandover": w.handover = false
	case "refuseSchema": w.schema = false
	case "answer": reply(w)
	case "accept": settle(w, .Accept)
	case "reject": settle(w, .Reject)
	case "rerun": settle(w, .Rerun)
	case "cancel": settle(w, .Cancel)
	case: return false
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
		fmt.println(w.state, f.version, f.expected, f.fence, f.superseded_by_fence, int(f.busy), int(f.reserved),
			int(f.accept_clear), int(f.cancel_pending), int(w.handover), int(w.schema), w.writes, w.reason)
	}
}
