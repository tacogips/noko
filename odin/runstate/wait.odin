package runstate

// Durable boolean question (R2-F2 / RC2). Pure decisions only. The state is
// derived from the journal by prepare and rebuild, never stored elsewhere.
//
// For one parked key and revision the history is
//   Reserve < Park < Answer < Dispatch < Complete
// with at most one Park and one Answer. Park commits only the sole active
// Reserved entry of the questioned item. An answer installs the typed input on
// the same reservation. Dispatch of the questioned ticket is refused until
// the answer is committed, so no pending state has a launch right.

import fc "../flowcore"

Wait_Phase :: enum u8 {None, Pending, Answered}

// park is the key of the Park record. After a pre-dispatch takeover the live
// reservation carries a newer attempt of the same ticket and the answer
// stays bound to the original park key and unchanged ticket.
Wait :: struct {
	phase: Wait_Phase,
	park: Key,
	revision: u64,
	answer: bool,
}

// Borrowed from the workspace and plan. Expires when either is reused.
Question :: struct {
	key: Key,
	revision: u64,
	prompt: string,
}

@(private)
wait_applies :: proc(s: ^Workspace, plan: ^fc.Plan, t: fc.Ticket) -> bool {
	return fc.plan_question_applies(plan, s.source_step, t.step, t.wave, t.item)
}

// Only the sole active Reserved entry may park, and only once per ticket.
@(private)
wait_may_park :: proc(s: ^Workspace, plan: ^fc.Plan, key: Key) -> bool {
	return s.wait.phase == .None && s.active_n == 1 && s.active[0].key == key &&
	       s.active[0].phase == .Reserved && wait_applies(s, plan, key.ticket)
}

@(private)
wait_may_answer :: proc(s: ^Workspace, key: Key) -> bool {
	return s.wait.phase == .Pending && s.wait.park == key && s.active_n == 1 &&
	       s.active[0].key == key && s.active[0].phase == .Reserved
}

// A questioned ticket needs a committed answer for its own park key.
@(private)
wait_blocks_dispatch :: proc(s: ^Workspace, plan: ^fc.Plan, key: Key) -> bool {
	if !wait_applies(s, plan, key.ticket) {return false}
	return s.wait.phase != .Answered || s.wait.park.ticket != key.ticket
}

// Reports the live pending question, if any. A pending head is never
// recovered, polled or dispatched. The prompt comes from the pinned plan.
pending_question :: proc(s: ^Workspace, plan: ^fc.Plan) -> (q: Question, ok: bool) {
	if s == nil || plan == nil || !plan.admitted || s.revision == 0 || s.terminal.cause != .None ||
	   s.wait.phase != .Pending {return {}, false}
	_, prompt, found := fc.plan_question(plan, s.source_step)
	if !found {return {}, false}
	return {key = s.wait.park, revision = s.wait.revision, prompt = prompt}, true
}

// True when the reservation must be parked before any Dispatch. The host
// still has to commit Park through prepare, which rechecks every condition.
park_due :: proc(s: ^Workspace, plan: ^fc.Plan, key: Key) -> bool {
	return s != nil && plan != nil && plan.admitted && s.revision != 0 && s.terminal.cause == .None &&
	       wait_may_park(s, plan, key)
}

wait_is_pending :: proc(s: ^Workspace) -> bool {
	return s != nil && s.revision != 0 && s.terminal.cause == .None && s.wait.phase == .Pending
}

wait_view :: proc(s: ^Workspace) -> (w: Wait, ok: bool) {
	if s == nil || s.revision == 0 || s.wait.phase == .None {return {}, false}
	return s.wait, true
}

// The typed answer carried by an answered reservation, if the ticket matches.
answer_for :: proc(s: ^Workspace, t: fc.Ticket) -> (answer: bool, ok: bool) {
	if s == nil || s.revision == 0 || s.wait.phase != .Answered || s.wait.park.ticket != t {return false, false}
	return s.wait.answer, true
}
