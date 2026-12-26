#+test
package runstate

import "core:testing"
import fc "../flowcore"

@(test)
test_replacement_preserves_live_wave :: proc(t: ^testing.T) {
	plan_text :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start",
	"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],
	"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],
	"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each",
	"joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
	p, code := fc.plan_compile(transmute([]u8)string(plan_text), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	h := Header{identity = {run_id = 8, definition = {0 = 2}, policy = {0 = 3}}, limit = 4, deadline_ms = 50}
	testing.expect(t, header_valid(h))
	s, ok := fc.sched_init(p, h.identity.run_id, h.limit)
	testing.expect(t, ok)
	start, issued := fc.sched_issue(&s)
	testing.expect(t, issued)
	route := fc.plan_route(p, start.step, transmute([]u8)string("go"))
	testing.expect(t, fc.sched_settle_success(&s, start, route))
	first, left := fc.sched_issue(&s)
	second, right := fc.sched_issue(&s)
	testing.expect(t, left && right && first.item == 0 && second.item == 1)
	entries := [2]Active{
		{key = {h.identity, second, 3}, reservation_revision = 6},
		{key = {h.identity, first, 2}, reservation_revision = 5},
	}
	prior := entries
	next, high, replaced := replacement_wave(entries[:], 6, 3)
	testing.expect(t, replaced && high == 5 && entries == prior)
	for entry, i in next {
		testing.expect(t, entry.key.attempt == 4+u64(i) && entry.reservation_revision == 7)
		testing.expect(t, entry.key.ticket == prior[1-i].key.ticket)
		slot, fresh := worker_slot(h, &s, next[:], entry.key, .Reserved)
		testing.expect(t, fresh && slot == i)
		_, stale := worker_slot(h, &s, next[:], prior[1-i].key, .Reserved)
		_, wrong_phase := worker_slot(h, &s, next[:], entry.key, .Dispatched)
		testing.expect(t, !stale && !wrong_phase)
	}
	entries[1].phase = .Dispatched
	partial, old, accepted := replacement_wave(entries[:], 6, 3)
	testing.expect(t, !accepted && old == 3 && partial == [2]Active{})
	_, _, final_slot := replacement_wave(prior[:], MAX_REVISION-1, 3)
	testing.expect(t, !final_slot)
	testing.expect(t, s.used == 3 && s.live_n == 2)
}

@(test)
test_priority_dispatched_deadlines :: proc(t: ^testing.T) {
	last := max(u64)
	h := Header{start_ms = last-20, deadline_ms = 20, stall_ms = 5}
	entries: [2]Active
	for &entry, i in entries {
		entry.phase = .Dispatched
		entry.key.ticket.serial = 10-u32(i)
		entry.last_progress_ms = last-10
	}
	for reversed in 0..<2 {
		if reversed != 0 {entries[0], entries[1] = entries[1], entries[0]}
		for mask in 0..<16 {
			cancel := mask & 1 != 0
			lost := mask & 2 != 0
			recovering := mask & 4 != 0
			stall := mask & 8 != 0
			h.stall_ms = 5 if stall else 0
			for delta in 0..=11 {
				now := last-u64(delta)
				got := decide_priority(h, last-10, entries[:], {now, cancel}, lost, recovering)
				want: Priority = .Proceed
				if cancel {want = .Cancelled}
				else if lost || delta == 11 || delta == 0 {want = .Timeout}
				else if stall && delta <= 5 {want = .Stalled}
				else if recovering {want = .Ambiguous}
				testing.expect_value(t, got.priority, want)
				if want == .Stalled {
					testing.expect_value(t, got.decisive.ticket.serial, u32(9))
				} else {
					testing.expect(t, got.decisive == Key{})
				}
			}
		}
	}
}

// Admission must reject invalid durable identity and policy before publishing a head.
@(test)
test_create_rejects_invalid_headers :: proc(t: ^testing.T) {
	json :: `{"format":"noko-local-v1","id":"test","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	plan, code := fc.plan_compile(transmute([]u8)string(json), context.allocator)
	testing.expect(t, code == .None && plan != nil)
	if plan == nil {return}
	defer fc.plan_release(&plan)
	valid := Header{identity = {run_id = 1, definition = {0 = 1}, policy = {0 = 1}}, limit = 1, deadline_ms = 1}
	testing.expect(t, header_valid(valid))
	testing.expect(t, !create(nil, plan, valid))
	out := new(Workspace)
	defer free(out)
	testing.expect(t, !create(out, nil, valid) && head_revision(out) == 0)
	for variant in 0..<8 {
		h := valid
		switch variant {
		case 0: h.identity.run_id = 0
		case 1: h.identity.definition = {}
		case 2: h.identity.policy = {}
		case 3: h.limit = 0
		case 4: h.limit = fc.MAX_BUDGET + 1
		case 5: h.deadline_ms = 0
		case 6: h.deadline_ms = fc.MAX_DEADLINE_MS + 1
		case 7: h.stall_ms = fc.MAX_DEADLINE_MS + 1
		}
		out^ = {}
		testing.expectf(t, !header_valid(h) && !create(out, plan, h) && head_revision(out) == 0, "invalid header %d", variant)
	}
}
