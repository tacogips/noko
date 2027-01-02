#+test
package runstate

import "core:testing"
import fc "../flowcore"
import rp "../reviewpersist"

@(private = "file")
PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
digest :: proc(n: u8) -> (d: [32]u8) {
	d[0] = n
	return
}

@(private = "file")
Rig :: struct {
	plan: ^fc.Plan,
	cur, scratch: ^Review_Workspace,
	header: Review_Header,
	clock: u64,
	tree: u8,
	records: [dynamic]Review_Record,
}

@(private = "file")
rig_new :: proc(t: ^testing.T, initial: rp.Target) -> (r: Rig, ok: bool) {
	plan, code := fc.plan_compile(transmute([]u8)string(PLAN), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if code != .None || plan == nil {return {}, false}
	r.plan, r.tree = plan, 20
	r.cur, r.scratch = new(Review_Workspace), new(Review_Workspace)
	r.header = {
		base = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 16, deadline_ms = 1000},
		steps = {1, 2, 3, 4}, contract = {0 = 3},
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL, device = 5, inode = 6,
		initial = initial,
	}
	ok = review_create(r.cur, plan, r.header)
	testing.expect(t, ok)
	return
}

@(private = "file")
rig_free :: proc(r: ^Rig) {
	free(r.cur)
	free(r.scratch)
	fc.plan_release(&r.plan)
	delete(r.records)
}

@(private = "file")
step :: proc(r: ^Rig, c: Review_Command) -> Review_Decision {
	r.clock += 1
	d := review_prepare(r.cur, r.plan, r.header.base.identity, r.cur.revision, {now_ms = r.clock}, c, r.scratch)
	if d.status == .Prepared {
		append(&r.records, d.record)
		r.cur, r.scratch = r.scratch, r.cur
	}
	return d
}

// Reserve and dispatch the pending role.
@(private = "file")
start :: proc(t: ^testing.T, r: ^Rig) -> Key {
	d := step(r, {event = {op = .Reserve}})
	testing.expect(t, d.status == .Prepared && d.record.has_issued)
	key := d.record.issued
	testing.expect_value(t, step(r, {event = {op = .Dispatch, key = key, claim = r.cur.conv.claim}}).status, Status.Prepared)
	return key
}

@(private = "file")
finish :: proc(r: ^Rig, key: Key, verdict: fc.Review_Verdict, e: Review_Evidence) -> Status {
	c := Review_Command{
		event = {op = .Complete, key = key, claim = r.cur.conv.claim, content = r.cur.gate.revision, outcome = .Success, verdict = verdict},
		evidence = e, output = {size = 40, hash = digest(77)},
	}
	return step(r, c).status
}

@(private = "file")
plain :: proc(r: ^Rig) -> Review_Evidence {
	return {input = digest(1), tree = digest(r.tree), proof = digest(21), gate = r.cur.target}
}

@(private = "file")
rejection :: proc(r: ^Rig, to: rp.Target, set: u8) -> (e: Review_Evidence) {
	e = plain(r)
	e.destination = to
	e.findings = digest(set)
	e.findings_ref = {size = 40, hash = digest(set + 100)}
	return
}

@(private = "file")
verify :: proc(t: ^testing.T, r: ^Rig) {
	key := start(t, r)
	testing.expect_value(t, finish(r, key, .Passed, plain(r)), Status.Prepared)
}

@(private = "file")
reject :: proc(t: ^testing.T, r: ^Rig, to: rp.Target, set: u8) {
	key := start(t, r)
	testing.expect_value(t, finish(r, key, .Rejected, rejection(r, to, set)), Status.Prepared)
}

@(private = "file")
repair :: proc(t: ^testing.T, r: ^Rig) {
	key := start(t, r)
	r.tree += 1
	e := plain(r)
	e.proof = {}
	testing.expect_value(t, finish(r, key, .Repaired, e), Status.Prepared)
}

@(private = "file")
rounds :: proc(t: ^testing.T, r: ^Rig, to: []rp.Target, sets: []u8) {
	for target, i in to {
		verify(t, r)
		reject(t, r, target, sets[i])
		if _, done := review_terminal_view(r.cur); done {return}
		repair(t, r)
	}
}

// Replay computes every successor again from the committed records alone.
@(private = "file")
replays :: proc(t: ^testing.T, r: ^Rig) {
	a, b := new(Review_Workspace), new(Review_Workspace)
	defer {
		free(a)
		free(b)
	}
	testing.expect(t, review_create(a, r.plan, r.header))
	current, scratch := a, b
	for record in r.records {
		applied := review_apply_record(current, r.plan, record, scratch)
		testing.expect(t, applied)
		if !applied {return}
		current, scratch = scratch, current
	}
	testing.expect(t, current^ == r.cur^)
}

@(test)
target_repeat_stops_only_the_repeating_gate :: proc(t: ^testing.T) {
	for first in ([2]rp.Target{.Design, .Implementation}) {
		second: rp.Target = .Implementation if first == .Design else .Design
		r, ok := rig_new(t, first)
		if !ok {return}
		defer rig_free(&r)
		rounds(t, &r, {first, second, first}, {1, 1, 1})
		view, _ := review_view(r.cur)
		end, terminal := review_terminal_view(r.cur)
		testing.expect(t, terminal && end.cause == .Failed && view.stop == .Repeat && view.target == first)
		design := [2]u32{view.design_visits, view.design_streak}
		implementation := [2]u32{view.implementation_visits, view.implementation_streak}
		want_first, want_second := [2]u32{2, 2}, [2]u32{1, 1}
		testing.expect_value(t, design, want_first if first == .Design else want_second)
		testing.expect_value(t, implementation, want_second if first == .Design else want_first)
		testing.expect_value(t, step(&r, {event = {op = .Reserve}}).status, Status.Frozen)
		replays(t, &r)
	}
}

@(test)
target_cap_ignores_the_other_gate :: proc(t: ^testing.T) {
	r, ok := rig_new(t, .Design)
	if !ok {return}
	defer rig_free(&r)
	rounds(t, &r, {.Design, .Implementation, .Design, .Design, .Design}, {1, 9, 2, 3, 3})
	view, _ := review_view(r.cur)
	testing.expect(t, view.stop == .Cap && view.design_visits == 4 && view.design_streak == 2)
	testing.expect(t, view.implementation_visits == 1 && view.implementation_streak == 1)
	replays(t, &r)
}

@(test)
target_foreign_evidence_changes_nothing :: proc(t: ^testing.T) {
	r, ok := rig_new(t, .Design)
	if !ok {return}
	defer rig_free(&r)
	saved := new(Review_Workspace)
	defer free(saved)
	verify(t, &r)
	key := start(t, &r)
	saved^ = r.cur^
	foreign_gate := plain(&r)
	foreign_gate.gate = .Implementation
	testing.expect_value(t, finish(&r, key, .Passed, foreign_gate), Status.Invalid)
	untyped := plain(&r)
	untyped.gate = .Invalid
	testing.expect_value(t, finish(&r, key, .Passed, untyped), Status.Invalid)
	undirected := rejection(&r, .Invalid, 1)
	testing.expect_value(t, finish(&r, key, .Rejected, undirected), Status.Invalid)
	approving := plain(&r)
	approving.destination = .Implementation
	testing.expect_value(t, finish(&r, key, .Passed, approving), Status.Invalid)
	testing.expect(t, r.cur^ == saved^)
}

@(test)
target_redirect_clears_proofs_and_pass_binds_one_gate :: proc(t: ^testing.T) {
	r, ok := rig_new(t, .Design)
	if !ok {return}
	defer rig_free(&r)
	verify(t, &r)
	reject(t, &r, .Implementation, 1)
	view, _ := review_view(r.cur)
	testing.expect(t, view.pending == .Repair && view.target == .Implementation && !view.verified && !view.approved)
	testing.expect(t, r.cur.sets[.Implementation].origin == 2 && r.cur.sets[.Design].origin == 0)
	// A reopen between the rejection and the repair keeps both histories.
	testing.expect_value(t, step(&r, {event = {op = .Claim}}).status, Status.Prepared)
	repair(t, &r)
	verify(t, &r)
	reject(t, &r, .Design, 1)
	repair(t, &r)
	verify(t, &r)
	key := start(t, &r)
	testing.expect_value(t, finish(&r, key, .Passed, plain(&r)), Status.Prepared)
	view, _ = review_view(r.cur)
	testing.expect(t, view.design_visits == 1 && view.design_streak == 0)
	testing.expect(t, view.implementation_visits == 1 && view.implementation_streak == 1)
	testing.expect(t, r.cur.approval.gate == .Design && r.cur.verify.gate == .Design)
	key = start(t, &r)
	testing.expect_value(t, finish(&r, key, .Accepted, plain(&r)), Status.Prepared)
	view, _ = review_view(r.cur)
	testing.expect(t, view.accepted && view.target == .Design)
	replays(t, &r)
}

@(test)
target_legacy_gate_rejects_typed_evidence :: proc(t: ^testing.T) {
	r, ok := rig_new(t, .Invalid)
	if !ok {return}
	defer rig_free(&r)
	verify(t, &r)
	key := start(t, &r)
	typed := rejection(&r, .Design, 1)
	testing.expect_value(t, finish(&r, key, .Rejected, typed), Status.Invalid)
	testing.expect_value(t, finish(&r, key, .Rejected, rejection(&r, .Invalid, 1)), Status.Prepared)
	view, _ := review_view(r.cur)
	testing.expect(t, view.target == .Invalid && view.visits == 1 && view.design_visits == 0)
	for record in r.records {testing.expect(t, record.target == .Invalid)}
}
