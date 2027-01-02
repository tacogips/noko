#+test
package workplan

import wb "../workboard"
import "core:testing"

@(test)
external_link_is_a_distinct_edit_under_the_link_grant :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	req := External_Link_Req{tp, 2, .Note, "n"}
	op, ok := operation_of(req)
	testing.expect(t, ok && op == .Link)
	facts := Facts{version = 4, registered = true, a = .Local}
	d, is_dispatch := decide(req, edit_cap(.Link, tp, 4), facts).(Dispatch)
	testing.expect(t, is_dispatch)
	cmd, is_external := d.command.(wb.Add_External)
	testing.expect(t, is_external)
	testing.expect_value(t, cmd, wb.Add_External{tp, 2, .Note, "n"})
	testing.expect_value(t, d.expected, u64(4))

	refuse :: proc(t: ^testing.T, req: Request, cap: Capability, facts: Facts, why: Refusal) {
		r, ok := decide(req, cap, facts).(Reject)
		testing.expect(t, ok)
		testing.expect_value(t, r.why, why)
	}
	refuse(t, req, read_cap(), facts, .Denied_Profile)
	refuse(t, req, edit_cap(.Comment, tp, 4), facts, .Denied_Operation)
	refuse(t, req, edit_cap(.Link, topic("topic:b"), 4), facts, .Denied_Topic)
	missing := facts
	missing.a = .Absent
	refuse(t, req, edit_cap(.Link, tp, 3), missing, .Stale_Store)
	refuse(t, req, edit_cap(.Link, tp, 4), missing, .Missing_Task)
	elsewhere := facts
	elsewhere.a = .Foreign
	refuse(t, req, edit_cap(.Link, tp, 4), elsewhere, .Scope_Mismatch)
	unregistered := facts
	unregistered.registered = false
	refuse(t, req, edit_cap(.Link, tp, 4), unregistered, .Missing_Topic)
}

@(test)
filtered_lists_are_reads :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	req := Select_Req{topic = tp, parent = 3, status = wb.Status.Done}
	q, ok := decide(req, read_cap(), Facts{}).(Query)
	testing.expect(t, ok && q.op == .List && q.topic == tp)
	r, rejected := decide(req, edit_cap(.List, tp, 0), Facts{}).(Reject)
	testing.expect(t, rejected && r.why == .Write_On_Read)
}
