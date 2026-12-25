#+test
package runstate

import "core:testing"
import fc "../flowcore"

@(test)
test_crash_cut_dispatch_and_recovery :: proc(t: ^testing.T) {
	json :: `{"format":"noko-local-v1","id":"recovery","entryStepId":"start",
	"nodes":[{"id":"seed","kind":"literal","text":"ok"}],
	"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
	p, code := fc.plan_compile(transmute([]u8)string(json), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	h := Header{identity = {run_id = 13, definition = {0 = 7}, policy = {0 = 3}}, limit = 1, deadline_ms = 50, stall_ms = 10}
	initial, reserved, dispatched := new(Workspace), new(Workspace), new(Workspace)
	defer free(initial)
	defer free(reserved)
	defer free(dispatched)
	candidate, other := new(Workspace), new(Workspace)
	defer free(candidate)
	defer free(other)
	testing.expect(t, create(initial, p, h))
	res := prepare(initial, p, h.identity, 1, {}, {event = {op = .Reserve}}, reserved)
	testing.expect_value(t, res.status, Status.Prepared)
	old := res.record.issued[0]
	send := Command{event = {op = .Dispatch, key = old}}
	// Every part of the worker key is an ownership fence. A forged key must
	// remain stale even when a simultaneous sample would otherwise stop work.
	saved := new(Workspace)
	defer free(saved)
	saved^ = reserved^
	rejected_journal: Journal
	rejected_journal.n = 1
	rejected_journal.records[0] = res.record
	for field in 0..<9 {
		forged := old
		switch field {
		case 0: forged.identity.run_id += 1
		case 1: forged.identity.definition[0] += 1
		case 2: forged.identity.policy[0] += 1
		case 3: forged.ticket.run_id += 1
		case 4: forged.ticket.serial += 1
		case 5: forged.ticket.step += 1
		case 6: forged.ticket.wave += 1
		case 7: forged.ticket.item += 1
		case 8: forged.attempt += 1
		}
		decision := prepare(reserved, p, h.identity, 2, {now_ms = 50, cancel = true}, {event = {op = .Dispatch, key = forged}}, candidate)
		testing.expectf(t, decision.status == .Stale && decision.record == (Record{}) && reserved^ == saved^, "forged key field %d", field)
		// Reconstruct the durable prefix after each refusal, not merely the
		// in-memory head, and verify that its reservation remains usable.
		rejected_journal.cursor = 0
		rebuilt, ok := rebuild(candidate, other, p, h, h.identity, 2, read_next, &rejected_journal)
		testing.expectf(t, ok && rebuilt != nil && rebuilt^ == saved^, "rebuild after forged key field %d", field)
	}
	dis := prepare(reserved, p, h.identity, 2, {now_ms = 2}, send, dispatched)
	testing.expect_value(t, dis.status, Status.Prepared)
	// Loss before dispatch commit. Takeover replaces the reservation.
	recover := Command{event = {op = .Recover}}
	take := prepare(reserved, p, h.identity, 2, {now_ms = 3}, recover, candidate)
	testing.expect_value(t, take.status, Status.Prepared)
	fresh := take.record.issued[0]
	testing.expect(t, old.ticket == fresh.ticket && old.attempt+1 == fresh.attempt)
	testing.expect(t, !apply_record(candidate, p, dis.record, nil, other))
	testing.expect_value(t, other.revision, u64(0))
	stale := prepare(candidate, p, h.identity, 3, {now_ms = 50, cancel = true}, send, other)
	testing.expect_value(t, stale.status, Status.Stale)
	testing.expect(t, stale.record == Record{})
	send.key = fresh
	retry := prepare(candidate, p, h.identity, 3, {now_ms = 4}, send, other)
	testing.expect_value(t, retry.status, Status.Prepared)
	testing.expect_value(t, other.scheduler.used, u32(1))

	// Loss after dispatch commit (including lost acknowledgement). Rebuild
	// does not authorize another launch, even if no worker reply was saved.
	j: Journal
	j.n = 2
	j.records[0], j.records[1] = res.record, dis.record
	head, ok := rebuild(candidate, other, p, h, h.identity, 3, read_next, &j)
	testing.expect(t, ok && head^ == dispatched^)
	if !ok {return}
	duplicate := prepare(head, p, h.identity, 3, {now_ms = 3}, {event = dis.record.event}, initial)
	testing.expect_value(t, duplicate.status, Status.Stale)
	ambiguous := prepare(head, p, h.identity, 3, {now_ms = 3}, recover, initial)
	testing.expect_value(t, ambiguous.status, Status.Prepared)
	end := ambiguous.record.terminal
	testing.expect(t, end.cause == .Ambiguous && end.uncertain_count == 1 && end.uncertain[0] == old)
	r, found := receipt(initial, old.ticket)
	testing.expect(t, found && r.disposition == .Uncertain && r.attempt == old.attempt)
	j.records[2] = ambiguous.record
	j.n += 1
	check_prefix(t, &j, p, initial)
	late := Command{event = {op = .Complete, key = old, outcome = .Success}}
	testing.expect_value(t, prepare(initial, p, h.identity, 4, {}, late, reserved).status, Status.Frozen)
	testing.expect_value(t, prepare(initial, p, h.identity, 3, {}, late, reserved).status, Status.Rejected_Revision)
	testing.expect_value(t, prepare(initial, p, {}, 3, {}, late, reserved).status, Status.Rejected_Identity)

	// A joint observation records only the winning priority, never a
	// successful worker payload when the launch is still uncertain.
	times := [4]u64{1, 12, 50, max(u64)}
	for now in times {
		for cancel in 0..=1 {
			d := prepare(dispatched, p, h.identity, 3, {now, cancel == 1}, late, initial)
			testing.expect_value(t, d.status, Status.Prepared)
			want := Cause.Cancelled if cancel == 1 else (Cause.Stalled if now == 12 else Cause.Timeout)
			testing.expect_value(t, d.record.terminal.cause, want)
			testing.expect(t, d.record.terminal.uncertain[0] == old)
			testing.expect(t, d.record.event.key == Key{} && d.record.closed[0].output == Ref{})
			testing.expect(t, apply_record(dispatched, p, d.record, nil, reserved))
			testing.expect(t, reserved^ == initial^)
		}
	}
	// A nonterminal transition cannot consume the final journal slot.
	dispatched.revision = MAX_REVISION-1
	progress := Command{event = {op = .Progress, key = old}}
	full := prepare(dispatched, p, h.identity, dispatched.revision, {now_ms = 3}, progress, initial)
	testing.expect(t, full.record.terminal.cause == .Exhausted && full.record.terminal.uncertain[0] == old)
	testing.expect(t, apply_record(dispatched, p, full.record, nil, reserved))
	done := prepare(dispatched, p, h.identity, dispatched.revision, {now_ms = 3}, late, initial)
	testing.expect(t, done.record.terminal.cause == .Succeeded && done.record.revision == MAX_REVISION)
	testing.expect(t, apply_record(dispatched, p, done.record, nil, reserved))
}

@(test)
test_failure_receipts_are_serial_ordered :: proc(t: ^testing.T) {
	json :: `{"format":"noko-local-v1","id":"ordering","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
	p, code := fc.plan_compile(transmute([]u8)string(json), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	h := Header{identity = {run_id = 17, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
	s, scratch := new(Workspace), new(Workspace)
	defer free(s)
	defer free(scratch)
	testing.expect(t, create(s, p, h))
	for step in 0..<7 {
		c := Command{event = {op = .Reserve}}
		switch step {
		case 1, 4, 6: c = {event = {op = .Dispatch, key = s.active[s.active_n-1].key}}
		case 2: c = {event = {op = .Complete, key = s.active[0].key, outcome = .Success}}
		}
		d := prepare(s, p, h.identity, s.revision, {}, c, scratch)
		testing.expect_value(t, d.status, Status.Prepared)
		if d.status != .Prepared {return}
		s, scratch = scratch, s
	}
	fail := Command{event = {op = .Complete, key = s.active[1].key, outcome = .Failed}}
	d := prepare(s, p, h.identity, s.revision, {}, fail, scratch)
	testing.expect_value(t, d.status, Status.Prepared)
	if d.status != .Prepared {return}
	testing.expect_value(t, d.record.closed_count, u32(2))
	testing.expect(t, d.record.closed[0].ticket.serial < d.record.closed[1].ticket.serial)
}
