#+test
package runprogress

import "core:testing"

@(test)
attempt_watch_shared_debit_is_bounded_and_nonrefundable :: proc(t: ^testing.T) {
	budget := Watch_Budget{limit = 4, replacement_cap = 2}
	issued, status := watch_debit(budget, .Issue, 2)
	testing.expect(t, status == .Applied && issued.issued == 2)
	steered, status_nudge := watch_debit(issued, .Nudge, 1)
	testing.expect(t, status_nudge == .Applied && steered.nudges == 1)
	replacements := [?]Watch_Debit{.Rerun, .Handover}
	for first, i in replacements {
		second := replacements[1 - i]
		last, selected := watch_debit(steered, first, 1)
		testing.expect(t, selected == .Applied && last.replacements == 1)
		for denied in replacements {
			refused, reason := watch_debit(last, denied, 1)
			testing.expect(t, reason == .Root_Limit && refused == last)
		}
		refused, reason := watch_debit(last, .Issue, 1)
		testing.expect(t, reason == .Root_Limit && refused == last)

		capped := issued
		capped.replacement_cap = 1
		winner, claim := watch_debit(capped, first, 1)
		testing.expect(t, claim == .Applied)
		refused, reason = watch_debit(winner, second, 1)
		testing.expect(t, reason == .Restart_Cap && refused == winner)
	}
	corrupt := budget
	corrupt.issued, corrupt.nudges = max(u32), max(u32)
	same, reason := watch_debit(corrupt, .Issue, 1)
	testing.expect(t, reason == .Invalid && same == corrupt)
}

@(test)
attempt_watch_ingress_drops_cross_attempt_and_stale_stamps :: proc(t: ^testing.T) {
	slot := Watch_Bound{
		bound = bound_of(), stamp = {owner = 7, job_token = 8, dispatch_revision = 9},
		spent_start = true,
	}
	ev := Evidence{kind = .Output, generation = 3, key = key_of(1), seq = 5, text_len = 2}
	packet := Watch_Ingress{slot.stamp, ev}
	req, status := watch_admit(slot, packet, 12, 2)
	testing.expect(t, status == .Progress && req.seq == 2 && req.key == ev.key)
	packet.evidence.key.ticket.item = 1
	_, status = watch_admit(slot, packet, 12, 2)
	testing.expect(t, status == .Stale_Key)
	packet.evidence = ev
	packet.evidence.generation += 1
	_, status = watch_admit(slot, packet, 12, 2)
	testing.expect(t, status == .Stale_Generation)
	packet.evidence = ev
	packet.stamp.dispatch_revision -= 1
	_, status = watch_admit(slot, packet, 12, 2)
	testing.expect(t, status == .Inactive)
	packet.stamp = slot.stamp
	packet.evidence.kind = .Heartbeat
	req, status = watch_admit(slot, packet, 12, 2)
	testing.expect(t, status == .Liveness && req.seq == 2 && req.op == .Heartbeat)
	slot.fenced = true
	_, status = watch_admit(slot, packet, 12, 2)
	testing.expect(t, status == .Inactive)
}
