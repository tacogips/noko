#+test
package topics

import "core:testing"

@(test)
permission_projection_requires_evidence_of_the_original_scope :: proc(t: ^testing.T) {
	s := fresh(t)
	defer state_free(s)
	mk(t, s, "topic:a", "A")
	mk(t, s, "topic:b", "B")
	a := T("topic:a")
	pin := Permission_Pin{
		scope = {device = 1, inode = 2, key = {BOT, a, 1}, generation = 1, run_id = 1, park = 6},
		version = 3, fence = 1, task_revision = 3,
	}
	pin.scope.task_n = u8(copy(pin.scope.task[:], "t-a"))
	for &c in pin.scope.question {c = '0'}
	pin.scope.question[len(pin.scope.question) - 15] = '6'
	for &c in pin.scope.digest {c = 'a'}
	copy(pin.packet.handover[:], "h-00000000000000000000000000000001")
	copy(pin.packet.request[:], "x-00000000000000000000000000000001")
	pin.packet.digest = pin.scope.digest
	pin.packet.instance[0], pin.packet.park_chain[0], pin.binding[0] = 1, 1, 1

	seq, fresh, why := permission_register(s, pin)
	testing.expect(t, seq == 2 && fresh && why == .None)
	crossed := pin.scope
	crossed.key.topic = T("topic:b")
	_, why = permission_lookup(s, crossed, true)
	testing.expect_value(t, why, Reason.Scope_Mismatch)
	_, _, why = permission_project(s, pin, {})
	testing.expect_value(t, why, Reason.Invalid)
	_, _, why = permission_project(s, pin, {7, false})
	testing.expect_value(t, why, Reason.None)
	_, _, why = permission_project(s, pin, {7, true})
	testing.expect_value(t, why, Reason.Conflict)
	page := history(s, a, {BOT, a, 1}, 1)
	testing.expect(t, page.events[0].kind == .Permission_Requested && page.permissions[0].answer == {})
	testing.expect(t, state_valid(s))
}
