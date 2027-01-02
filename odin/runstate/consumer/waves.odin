package main

import rs ".."
import fc "../../flowcore"

WAVE_START :: `{"format":"noko-local-v1","id":"waves","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"worker","kind":"agent"},{"id":"join","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"worker"},{"id":"middle","nodeId":"join"}`
WAVE_MORE :: `,{"id":"again","nodeId":"worker"},{"id":"end","nodeId":"join"}`
FIRST_WAVE :: `],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"work",
"joinStepId":"middle","fanoutDecl":{"items":["left","right"],"concurrency":2}}}`
SECOND_WAVE :: `,{"fromStepId":"middle","target":{"kind":"fanout","targetStepId":"again",
"joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":1}}}`

// The golden is literal JSON, independent of the serializer in runstate.
FIRST_TEXT :: "日\"\\\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1a\x1b\x1c\x1d\x1e\x1f"
FIRST_JOIN :: `["日\"\\\u0001\u0002\u0003\u0004\u0005\u0006\u0007\u0008\u0009\u000a\u000b\u000c\u000d\u000e\u000f\u0010\u0011\u0012\u0013\u0014\u0015\u0016\u0017\u0018\u0019\u001a\u001b\u001c\u001d\u001e\u001f","右"]`
SECOND_JOIN :: `["x","second"]`

wave_case :: proc(spaces: []rs.Workspace, limit: u32, repeated: bool) {
	short :: WAVE_START + FIRST_WAVE + "]}"
	long :: WAVE_START + WAVE_MORE + FIRST_WAVE + SECOND_WAVE + "]}"
	json := string(long) if repeated else string(short)
	plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
	assert(code == .None)
	defer fc.plan_release(&plan)
	s, scratch := &spaces[0], &spaces[1]
	h := rs.Header{identity={run_id=3, definition={0=1}, policy={0=2}}, limit=limit, deadline_ms=30}
	assert(rs.create(s, plan, h))
	direct, ok := fc.sched_init(plan, 3, limit)
	assert(ok)
	joined, settled := 0, 0
	for {
		_, terminal := rs.terminal_view(s)
		if terminal {break}
		rev := rs.head_revision(s)
		assert(rev < 30)
		ticket, issued := fc.sched_issue(&direct)
		d := rs.prepare(s, plan, h.identity, rev, {}, {event={op=.Reserve}}, scratch)
		if issued {
			assert(d.status == .Prepared && d.record.issued_count == 1 && d.record.issued[0].ticket == ticket)
		} else if direct.cause == .Step_Limit {
			assert(d.status == .Prepared && d.record.issued_count == 0)
		} else {
			assert(d.status == .Idle)
			entries := rs.active_view(s)
			assert(len(entries) > 0)
			entry := entries[len(entries)-1]
			t := entry.key.ticket
			c := rs.Command{event={op=.Dispatch, key=entry.key}}
			if entry.phase == .Reserved {
				kind, input, found := rs.reservation_input(s, plan, entry.key)
				assert(found)
				if kind == .Pass {
					assert(input == (FIRST_JOIN if joined == 0 else SECOND_JOIN))
					joined += 1
				} else if kind == .Agent {
					assert(input == ("left" if t.item == 0 else "right"))
				}
			} else {
				c.op, c.outcome = .Complete, .Success
				route: fc.Route
				if t.wave != 0 {
					// Reverse completion for width two. The next wave is serial.
					order := [4]u32{1,0,0,1}
					assert(t.item == order[settled])
					outputs := [4]string{"右", FIRST_TEXT, "x", "second"}
					c.payload = transmute([]u8)outputs[settled]
					settled += 1
				} else {
					output := string("go")
					if joined == 1 {output = FIRST_JOIN}
					if joined == 2 {output = SECOND_JOIN}
					route = fc.plan_route(plan, t.step, transmute([]u8)output)
				}
				assert(fc.sched_settle_success(&direct, t, route))
			}
			d = rs.prepare(s, plan, h.identity, rev, {}, c, scratch)
			assert(d.status == .Prepared)
		}
		s, scratch = scratch, s
	}
	end, text, valid := rs.terminal_result(s)
	assert(valid && end.used == direct.used)
	if limit < 4 {
		assert(end.cause == .Step_Limit && direct.cause == .Step_Limit && text == "")
		assert(end.used == (1 if limit == 2 else 3))
	} else {
		assert(end.cause == .Succeeded && direct.cause == .Succeeded && end.used == limit)
		assert(text == (SECOND_JOIN if repeated else FIRST_JOIN))
	}
}
