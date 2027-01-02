#+test
package runstore

import fc "../flowcore"
import rs "../runstate"
import "core:testing"

// One data step and one agent step are enough: the limit is chosen by the kind
// and the wave of the ticket.
@(private = "file")
limit_plan :: proc() -> ^fc.Plan {
	plan := new(fc.Plan)
	plan.n_nodes, plan.n_steps = 2, 2
	plan.nodes[0].kind = .Data
	plan.nodes[1].kind = .Agent
	plan.steps[0].node, plan.steps[1].node = 0, 1
	return plan
}

@(private = "file")
record_of :: proc(step, wave: u32, outcome: rs.Outcome) -> (r: rs.Record) {
	r.event.op = .Complete
	r.event.outcome = outcome
	r.event.key.ticket = {run_id = 1, serial = 1, step = step, wave = wave}
	return
}

@(test)
a_data_result_replays_at_its_limit_and_not_above :: proc(t: ^testing.T) {
	plan := limit_plan()
	defer free(plan)
	bytes := make([]u8, 65537)
	defer delete(bytes)
	for &b in bytes {b = 'x'}
	success := record_of(0, 0, .Success)
	testing.expect(t, replay_text_ok(plan, success, bytes[:4097]))
	testing.expect(t, replay_text_ok(plan, success, bytes[:65536]))
	testing.expect(t, !replay_text_ok(plan, success, bytes[:65537]))
	// Failure evidence stays one text.
	failed := record_of(0, 0, .Failed)
	testing.expect(t, replay_text_ok(plan, failed, bytes[:4096]))
	testing.expect(t, !replay_text_ok(plan, failed, bytes[:4097]))
}

@(test)
a_worker_result_keeps_the_small_limit :: proc(t: ^testing.T) {
	plan := limit_plan()
	defer free(plan)
	bytes := make([]u8, 4097)
	defer delete(bytes)
	for &b in bytes {b = 'x'}
	testing.expect(t, replay_text_ok(plan, record_of(0, 1, .Success), bytes[:4096]))
	testing.expect(t, !replay_text_ok(plan, record_of(0, 1, .Success), bytes[:4097]))
	testing.expect(t, !replay_text_ok(plan, record_of(1, 0, .Success), bytes[:4097]))
}
