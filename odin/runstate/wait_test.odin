#+test
package runstate

// Durable boolean question: park, single guarded consume, takeover, stale
// steps and replay of impossible histories through the real prepare and
// rebuild. Pure and offline. Launch counts here are Dispatch decisions only.

import "core:testing"
import fc "../flowcore"

WAIT_PLAN :: `{"format":"noko-local-v1","id":"wait","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
"fanoutDecl":{"items":["left","right"],"concurrency":1,
"question":{"item":1,"prompt":"Publish result?","response":"boolean"}}}}]}`

@(private)
wstep :: proc(cur, scratch: ^^Workspace, j: ^Journal, p: ^fc.Plan, h: Header, cmd: Command) -> Decision {
	d := prepare(cur^, p, h.identity, cur^.revision, {now_ms = 5}, cmd, scratch^)
	if d.status == .Prepared {
		j.records[j.n] = d.record
		j.bytes[j.n] = string(cmd.payload)
		j.n += 1
		cur^, scratch^ = scratch^, cur^
	}
	return d
}

@(test)
test_question_park_answer_dispatch_and_replay :: proc(t: ^testing.T) {
	p, code := fc.plan_compile_durable(transmute([]u8)string(WAIT_PLAN), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	h := Header{identity = {run_id = 21, definition = {0 = 7}, policy = {0 = 3}}, limit = 8, deadline_ms = 1000}
	cur, scratch := new(Workspace), new(Workspace)
	defer free(cur)
	defer free(scratch)
	j := new(Journal)
	defer free(j)
	testing.expect(t, create(cur, p, h))

	// Seed literal, then item 0 of the serial fanout. Neither is questioned.
	d := wstep(&cur, &scratch, j, p, h, {event = {op = .Reserve}})
	k1 := d.record.issued[0]
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Dispatch, key = k1}}).status, Status.Prepared)
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Complete, key = k1, outcome = .Success}}).status, Status.Prepared)
	d = wstep(&cur, &scratch, j, p, h, {event = {op = .Reserve}})
	k2 := d.record.issued[0]
	testing.expect(t, !park_due(cur, p, k2))
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Dispatch, key = k2}}).status, Status.Prepared)
	left := Command{event = {op = .Complete, key = k2, outcome = .Success}, payload = transmute([]u8)string("L")}
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, left).status, Status.Prepared)

	// Item 1 is questioned. No launch right exists before Park and answer.
	d = wstep(&cur, &scratch, j, p, h, {event = {op = .Reserve}})
	k3 := d.record.issued[0]
	reserved_revision := cur.revision
	testing.expect(t, k3.ticket.item == 1 && k3.ticket.wave != 0)
	testing.expect(t, park_due(cur, p, k3))
	_, _, input_ok := reservation_input(cur, p, k3)
	testing.expect(t, !input_ok)
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Dispatch, key = k3}}).status, Status.Stale)
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Answer_True, key = k3}}).status, Status.Stale)
	_, pending := pending_question(cur, p)
	testing.expect(t, !pending)

	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Park, key = k3}}).status, Status.Prepared)
	park_revision := cur.revision
	q, pending2 := pending_question(cur, p)
	testing.expect(t, pending2 && q.key == k3 && q.revision == park_revision && q.prompt == "Publish result?")
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Park, key = k3}}).status, Status.Stale)
	// Takeover and polling leave the pending attempt untouched.
	before := cur.revision
	rec := prepare(cur, p, h.identity, cur.revision, {now_ms = 6}, {event = {op = .Recover}}, scratch)
	testing.expect_value(t, rec.status, Status.Idle)
	testing.expect_value(t, cur.revision, before)
	testing.expect_value(t, prepare(cur, p, h.identity, cur.revision, {now_ms = 6}, {event = {op = .Poll}}, scratch).status, Status.Idle)
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Dispatch, key = k3}}).status, Status.Stale)

	// A stale or foreign key cannot consume. The exact key consumes once.
	forged := k3
	forged.attempt += 1
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Answer_True, key = forged}}).status, Status.Stale)
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Answer_True, key = k3}}).status, Status.Prepared)
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Answer_False, key = k3}}).status, Status.Stale)
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Answer_True, key = k3}}).status, Status.Stale)
	_, pending3 := pending_question(cur, p)
	testing.expect(t, !pending3)
	kind, input, ok := reservation_input(cur, p, k3)
	testing.expect(t, ok && kind == .Agent && input == "true")

	// Loss before Dispatch replaces the reservation and carries the answer.
	d = wstep(&cur, &scratch, j, p, h, {event = {op = .Recover}})
	testing.expect_value(t, d.status, Status.Prepared)
	k3b := d.record.issued[0]
	testing.expect(t, k3b.ticket == k3.ticket && k3b.attempt != k3.attempt)
	_, input2, ok2 := reservation_input(cur, p, k3b)
	testing.expect(t, ok2 && input2 == "true")
	testing.expect(t, !park_due(cur, p, k3b))
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Dispatch, key = k3}}).status, Status.Stale)
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Park, key = k3b}}).status, Status.Stale)
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Dispatch, key = k3b}}).status, Status.Prepared)
	right := Command{event = {op = .Complete, key = k3b, outcome = .Success}, payload = transmute([]u8)string("ok")}
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, right).status, Status.Prepared)
	testing.expect_value(t, cur.wait.phase, Wait_Phase.None)
	testing.expect(t, cur.scheduler.joins == 1)

	// The journal alone reproduces the same head, with no launch authority.
	a, b := new(Workspace), new(Workspace)
	defer free(a)
	defer free(b)
	j.cursor = 0
	head, rebuilt := rebuild(a, b, p, h, h.identity, cur.revision, read_next, j)
	testing.expect(t, rebuilt && head != nil && head^ == cur^)

	// Fabricated histories that skip Park or answer are impossible.
	forge := new(Journal)
	defer free(forge)
	for i in 0 ..< int(reserved_revision) - 1 {
		forge.records[i] = j.records[i]
		forge.bytes[i] = j.bytes[i]
	}
	forge.n = int(reserved_revision) - 1
	direct := Record{
		identity = h.identity, expected = reserved_revision, revision = reserved_revision + 1,
		now_ms = 5, event = {op = .Dispatch, key = k3},
	}
	forge.records[forge.n] = direct
	forge.n += 1
	forge.cursor = 0
	_, direct_ok := rebuild(a, b, p, h, h.identity, reserved_revision + 1, read_next, forge)
	testing.expect(t, !direct_ok)
	forge.records[forge.n-1].event = {op = .Answer_True, key = k3}
	forge.cursor = 0
	_, answer_ok := rebuild(a, b, p, h, h.identity, reserved_revision + 1, read_next, forge)
	testing.expect(t, !answer_ok)
	forge.records[forge.n-1].event = {op = .Park, key = k3}
	forge.cursor = 0
	_, park_ok := rebuild(a, b, p, h, h.identity, reserved_revision + 1, read_next, forge)
	testing.expect(t, park_ok)
}

@(test)
test_question_cancel_clears_pending_and_blocks_answer :: proc(t: ^testing.T) {
	p, code := fc.plan_compile_durable(transmute([]u8)string(WAIT_PLAN), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	h := Header{identity = {run_id = 22, definition = {0 = 7}, policy = {0 = 3}}, limit = 8, deadline_ms = 1000}
	cur, scratch := new(Workspace), new(Workspace)
	defer free(cur)
	defer free(scratch)
	j := new(Journal)
	defer free(j)
	testing.expect(t, create(cur, p, h))
	d := wstep(&cur, &scratch, j, p, h, {event = {op = .Reserve}})
	k1 := d.record.issued[0]
	_ = wstep(&cur, &scratch, j, p, h, {event = {op = .Dispatch, key = k1}})
	_ = wstep(&cur, &scratch, j, p, h, {event = {op = .Complete, key = k1, outcome = .Success}})
	d = wstep(&cur, &scratch, j, p, h, {event = {op = .Reserve}})
	k2 := d.record.issued[0]
	_ = wstep(&cur, &scratch, j, p, h, {event = {op = .Dispatch, key = k2}})
	_ = wstep(&cur, &scratch, j, p, h, {event = {op = .Complete, key = k2, outcome = .Success}, payload = transmute([]u8)string("L")})
	d = wstep(&cur, &scratch, j, p, h, {event = {op = .Reserve}})
	k3 := d.record.issued[0]
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Park, key = k3}}).status, Status.Prepared)
	// A winning stop closes the parked reservation as unlaunched. The answer
	// cannot restore the question and nothing was ever dispatched.
	stop := wstep(&cur, &scratch, j, p, h, {event = {op = .Stop, reason = .Cancel}})
	testing.expect_value(t, stop.status, Status.Prepared)
	testing.expect_value(t, cur.terminal.cause, Cause.Cancelled)
	testing.expect_value(t, cur.wait.phase, Wait_Phase.None)
	_, pending := pending_question(cur, p)
	testing.expect(t, !pending)
	r, has := receipt(cur, k3.ticket)
	testing.expect(t, has && r.disposition == .Unlaunched)
	testing.expect_value(t, prepare(cur, p, h.identity, cur.revision, {now_ms = 5}, {event = {op = .Answer_True, key = k3}}, scratch).status, Status.Frozen)
}

@(test)
test_unquestioned_plan_never_parks :: proc(t: ^testing.T) {
	plain := `{"format":"noko-local-v1","id":"w","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
"fanoutDecl":{"items":["left","right"],"concurrency":1}}}]}`
	p, code := fc.plan_compile_durable(transmute([]u8)string(plain), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	h := Header{identity = {run_id = 23, definition = {0 = 7}, policy = {0 = 3}}, limit = 8, deadline_ms = 1000}
	cur, scratch := new(Workspace), new(Workspace)
	defer free(cur)
	defer free(scratch)
	j := new(Journal)
	defer free(j)
	testing.expect(t, create(cur, p, h))
	d := wstep(&cur, &scratch, j, p, h, {event = {op = .Reserve}})
	k1 := d.record.issued[0]
	testing.expect(t, !park_due(cur, p, k1))
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Park, key = k1}}).status, Status.Stale)
	testing.expect_value(t, wstep(&cur, &scratch, j, p, h, {event = {op = .Dispatch, key = k1}}).status, Status.Prepared)
}
