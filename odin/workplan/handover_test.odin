#+test
package workplan

import wb "../workboard"
import "core:testing"

@(private, rodata)
SIGNED_ACTIONS := [7]struct {
	action: wb.Action,
	op:     Operation,
} {
	{.Assign, .Assign},
	{.Deliver, .Deliver},
	{.Reject, .Reject},
	{.Retry, .Retry},
	{.Supersede, .Supersede},
	{.Accept, .Accept},
	{.Reopen, .Reopen},
}

@(private)
signed_req :: proc(a: wb.Action, tp: wb.Topic_ID, task: wb.Task_ID) -> Request {
	return Handover_Req{signed = wb.Request{action = a, topic = tp, task = task}}
}

@(test)
signed_actions_map_to_their_operations :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	for c in SIGNED_ACTIONS {
		op, ok := operation_of(signed_req(c.action, tp, 2))
		testing.expectf(t, ok && op == c.op, "%v", c.action)
		testing.expect_value(t, is_edit(op), true)
		testing.expect_value(t, operation_action(op), c.action)
		got, gok := action_operation(c.action)
		testing.expect(t, gok && got == c.op)
		topic_got, tok := topic_of(signed_req(c.action, tp, 2))
		testing.expect(t, tok && topic_got == tp)
	}
	_, ok := operation_of(signed_req(.None, tp, 2))
	testing.expect(t, !ok)
	_, ok = action_operation(.None)
	testing.expect(t, !ok)
	op, sok := operation_of(Handover_Show_Req{tp, 2})
	testing.expect(t, sok && op == .Handover_Show && !is_edit(op))
	testing.expect_value(t, operation_action(.Handover_Show), wb.Action.None)
	testing.expect_value(t, operation_action(.Promote), wb.Action.None)
	// Earlier ordinals keep their values.
	testing.expect_value(t, int(Operation.Show), 12)
	testing.expect_value(t, int(Operation.Assign), 13)
	testing.expect_value(t, int(Operation.Handover_Show), 20)
}

@(test)
signed_edit_admission_follows_the_signed_fields :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	for c in SIGNED_ACTIONS {
		req := signed_req(c.action, tp, 2)
		good := edit_cap(c.op, tp, 3)
		testing.expect_value(t, admit(req, good), Refusal.None)
		bad := good
		bad.op = c.op == .Assign ? Operation.Deliver : Operation.Assign
		testing.expect_value(t, admit(req, bad), Refusal.Denied_Operation)
		// A generic status or retitle grant never admits a signed edit.
		bad = good
		bad.op = .Status
		testing.expect_value(t, admit(req, bad), Refusal.Denied_Operation)
		bad = good
		bad.topic = topic("topic:b")
		testing.expect_value(t, admit(req, bad), Refusal.Denied_Topic)
		bad = good
		bad.write = false
		testing.expect_value(t, admit(req, bad), Refusal.Denied_Write)
		bad = good
		bad.has_expected = false
		testing.expect_value(t, admit(req, bad), Refusal.Denied_Version)
		bad = good
		bad.profile = .Other
		testing.expect_value(t, admit(req, bad), Refusal.Denied_Profile)
	}
	// A request with no action is never an operation.
	testing.expect_value(t, admit(signed_req(.None, tp, 2), edit_cap(.Assign, tp, 3)), Refusal.Denied_Operation)
}

@(test)
signed_edit_dispatches_the_exact_request_and_version :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	facts := Facts{version = 3, registered = true, lookup = .Anchored, a = .Local}
	for c in SIGNED_ACTIONS {
		signed := wb.Request {
			action  = c.action,
			topic   = tp,
			task    = 2,
			version = 3,
			finding = "found",
		}
		sig: wb.Signature
		sig[0], sig[1], sig[2] = 1, 2, 3
		d, ok := decide(Handover_Req{signed, sig}, edit_cap(c.op, tp, 3), facts).(Signed_Dispatch)
		testing.expectf(t, ok, "%v", c.op)
		testing.expect_value(t, d.op, c.op)
		testing.expect_value(t, d.expected, u64(3))
		testing.expect(t, d.req.action == c.action && d.req.task == 2 && d.req.version == 3 && d.req.finding == "found")
		testing.expect_value(t, d.sig, sig)
		// The version check precedes every object lookup.
		stale := facts
		stale.version = 4
		stale.a = .Absent
		r, rok := decide(Handover_Req{signed, sig}, edit_cap(c.op, tp, 3), stale).(Reject)
		testing.expect(t, rok && r.why == .Stale_Store)
		missing := facts
		missing.registered = false
		r, rok = decide(Handover_Req{signed, sig}, edit_cap(c.op, tp, 3), missing).(Reject)
		testing.expect(t, rok && r.why == .Missing_Topic)
		missing = facts
		missing.a = .Absent
		r, rok = decide(Handover_Req{signed, sig}, edit_cap(c.op, tp, 3), missing).(Reject)
		testing.expect(t, rok && r.why == .Missing_Task)
		missing.a = .Foreign
		r, rok = decide(Handover_Req{signed, sig}, edit_cap(c.op, tp, 3), missing).(Reject)
		testing.expect(t, rok && r.why == .Scope_Mismatch)
	}
}

@(test)
handover_show_is_a_read_with_scope_checks :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	req := Request(Handover_Show_Req{tp, 2})
	testing.expect_value(t, admit(req, read_cap()), Refusal.None)
	for mutate in 0 ..< 5 {
		c := read_cap()
		switch mutate {
		case 0: c.write = true
		case 1: c.profile = .Local
		case 2: c.has_expected = true
		case 3: c.op_grant, c.op = .Named, .Handover_Show
		case 4: c.target = .Local
		}
		testing.expect_value(t, admit(req, c), Refusal.Write_On_Read)
	}
	facts := Facts{version = 3, registered = true, lookup = .Anchored, a = .Local}
	q, ok := decide(req, read_cap(), facts).(Query)
	testing.expect(t, ok && q.op == .Handover_Show && q.task == 2 && q.topic == tp)
	f := facts
	f.registered = false
	r, rok := decide(req, read_cap(), f).(Reject)
	testing.expect(t, rok && r.why == .Missing_Topic)
	f = facts
	f.a = .Absent
	r, rok = decide(req, read_cap(), f).(Reject)
	testing.expect(t, rok && r.why == .Missing_Task)
	f.a = .Foreign
	r, rok = decide(req, read_cap(), f).(Reject)
	testing.expect(t, rok && r.why == .Scope_Mismatch)
	// A read never admits as an edit and an edit grant never reads.
	_, eok := decide(req, edit_cap(.Handover_Show, tp, 3), facts).(Query)
	testing.expect(t, !eok)
}

@(test)
facts_name_the_signed_task :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	a, b := topic("topic:a"), topic("topic:b")
	r := wb.apply(&s, 0, wb.Create{topic = a, kind = .Task, title = "one"})
	testing.expect_value(t, r.reason, wb.Reason.None)
	r = wb.apply(&s, 1, wb.Create{topic = b, kind = .Task, title = "two"})
	testing.expect_value(t, r.reason, wb.Reason.None)
	f := facts_of(&s, signed_req(.Assign, a, r.task - 2))
	testing.expect(t, f.registered && f.a == .Local)
	f = facts_of(&s, signed_req(.Assign, a, r.task))
	testing.expect_value(t, f.a, Ref.Foreign)
	f = facts_of(&s, signed_req(.Assign, a, 99))
	testing.expect_value(t, f.a, Ref.Absent)
	f = facts_of(&s, Handover_Show_Req{a, r.task})
	testing.expect_value(t, f.a, Ref.Foreign)
	testing.expect_value(t, s.version, u64(2))
}
