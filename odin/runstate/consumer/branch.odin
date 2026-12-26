package main

import fc "../../flowcore"
import rs ".."

// Separate steps deliberately reuse the same agent node. Expected ticket
// indices and terminal strings are independent of the scheduler's route.
PREFIX :: `{"format":"noko-local-v1","id":"chooser","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"ask"},{"id":"ag","kind":"agent"},
{"id":"stop","kind":"literal","text":"declined"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"choose","nodeId":"ag"},
{"id":"accept","nodeId":"ag"},{"id":"reject","nodeId":"stop"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"choose"}},`
EQUAL :: `{"fromStepId":"choose","target":{"kind":"local","toStepId":"accept","equals":"green"}}`
FALLBACK :: `{"fromStepId":"choose","target":{"kind":"local","toStepId":"reject","otherwise":true}}`

reject_wrong_keys :: proc(s, scratch: ^rs.Workspace, plan: ^fc.Plan, key: rs.Key) {
	rev := rs.head_revision(s)
	for i in 0..<9 {
		bad := key
		switch i {
		case 0: bad.identity.run_id += 1
		case 1: bad.identity.definition[0] += 1
		case 2: bad.identity.policy[0] += 1
		case 3: bad.ticket.run_id += 1
		case 4: bad.ticket.serial += 1
		case 5: bad.ticket.step += 1
		case 6: bad.ticket.wave += 1
		case 7: bad.ticket.item += 1
		case 8: bad.attempt += 1
		}
		for op in ([]rs.Operation{.Progress, .Complete}) {
			c := rs.Command{event={key=bad, op=op}}
			if op == .Complete {c.outcome = .Success}
			rejected := rs.prepare(s, plan, key.identity, rev, {}, c, scratch)
			assert(rejected.status == .Stale && rs.head_revision(s) == rev)
		}
	}
}

branch_case :: proc(plan: ^fc.Plan, spaces: []rs.Workspace, answer: string, invalid: bool) {
	s, scratch := &spaces[0], &spaces[1]
	h := rs.Header{identity={run_id=5, definition={0=1}, policy={0=2}}, limit=3, deadline_ms=30}
	assert(rs.create(s, plan, h))
	direct, ok := fc.sched_init(plan, 5, 3)
	assert(ok)
	chosen := u32(2) if answer == "green" else u32(3)
	for step in ([3]u32{0, 1, chosen}) {
		ticket, issued := fc.sched_issue(&direct)
		assert(issued && ticket.step == step)
		issue := rs.prepare(s, plan, h.identity, rs.head_revision(s), {}, {event={op=.Reserve}}, scratch)
		assert(issue.status == .Prepared && issue.record.issued_count == 1)
		key := issue.record.issued[0]
		assert(key.ticket == ticket)
		s, scratch = scratch, s
		if step == 1 || step == 2 {
			kind, input, found := rs.reservation_input(s, plan, key)
			assert(found && kind == .Agent && input == ("ask" if step == 1 else "green"))
		}
		dispatch := rs.prepare(s, plan, h.identity, rs.head_revision(s), {}, {event={op=.Dispatch, key=key}}, scratch)
		assert(dispatch.status == .Prepared)
		s, scratch = scratch, s
		if step == 1 {reject_wrong_keys(s, scratch, plan, key)}
		command := rs.Command{event={op=.Complete, key=key, outcome=.Success}}
		result := [4]string{"ask", answer, "受理", "declined"}
		bytes := transmute([]u8)result[step]
		if step == 1 || step == 2 {command.payload = bytes}
		finish := rs.prepare(s, plan, h.identity, rs.head_revision(s), {}, command, scratch)
		assert(finish.status == .Prepared)
		s, scratch = scratch, s
		if step == 1 && invalid {
			assert(fc.sched_settle_fail(&direct, ticket, .Failed))
			assert(finish.record.event.outcome == .Failed)
			end, text, terminal := rs.terminal_result(s)
			assert(terminal && end.cause == .Failed && end.used == 2 && text == "")
			return
		}
		assert(fc.sched_settle_success(&direct, ticket, fc.plan_route(plan, step, bytes)))
	}
	end, text, terminal := rs.terminal_result(s)
	assert(terminal && end.cause == .Succeeded && end.used == 3)
	assert(text == ("受理" if chosen == 2 else "declined"))
}

branch_matrix :: proc() {
	spaces := make([]rs.Workspace, 2)
	defer delete(spaces)
	for limit in 2..=4 {wave_case(spaces, u32(limit), false)}
	wave_case(spaces, 7, true)
	capacity_case(spaces, false)
	capacity_case(spaces, true)
	clock_matrix(spaces)
	large: [4097]u8
	for &b in large {b = 'x'}
	for json in ([2]string{PREFIX + EQUAL + "," + FALLBACK + "]}", PREFIX + FALLBACK + "," + EQUAL + "]}"}) {
		plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
		assert(code == .None)
		defer fc.plan_release(&plan)
		branch_case(plan, spaces, "green", false)
		branch_case(plan, spaces, "Green", false)
		for bad in ([5]string{"", " \t\n", "a\x00b", "\xff", string(large[:])}) {
			branch_case(plan, spaces, bad, true)
		}
	}
}
