#+build darwin
package instancehost

import rq "../appscreens/operations/request"
import x "../instanceexecution"
import ins "../instances"
import rh "../runhost"

Events_Status :: enum u8 { Unavailable, Pending, Ready, Stale }

@(private)
History_Call :: struct {
	proposal: Proposal,
	record: x.Record,
}

@(private)
visit_history :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^History_Call)(ctx)
	c, retired := decision_context(p, call.proposal.record.session)
	if !retired && subject_matches(call.proposal.subject, p) && rq.matches(call.proposal.record, c.target) {
		call.record = c.target
	}
	return {}
}

@(private)
history :: proc(root: string, call: ^History_Call, guard: Guard) -> bool {
	call.record = {}
	pin := call.proposal.subject.root
	if pin.inode == 0 || !guard_ok(guard, call.proposal.subject.profile) {return false}
	subject := &call.proposal.subject
	target := scope_target(root, subject)
	why := ins.execution_transact(target, ins.text_string(&subject.identity), false, &pin, call, visit_history)
	return why == .None && call.record.session != 0 && root_matches(root, pin) && guard_ok(guard, subject.profile)
}

// An empty cursor starts at zero. Every later call takes the exact terminal
// stamp from this receipt. Both image reads must authorize the addressed row.
read_events :: proc(root: string, proposal: Proposal, cursor: rq.Cursor, limit: u64, guard: Guard, index: ^rh.Instance_Page_Index = nil) ->
	(page: rh.Event_Page, head: rq.Cursor, status: Events_Status) {
	if index != nil {index^ = {}}
	if !rh.events_args_ok(proposal.record.session, cursor.after, limit) {return {}, {}, .Stale}
	if cursor != {} && (cursor.session != proposal.record.session || cursor.head == 0 || cursor.after > cursor.head) {
		return {}, {}, .Stale
	}
	call := History_Call{proposal = proposal}
	if !history(root, &call, guard) {return {}, {}, .Stale}
	buf: [PATH_CAP]u8
	path := session_path(buf[:], root, proposal.record.session)
	if path == "" {return {}, {}, .Unavailable}
	selected := call.record.selected
	was_active := x.active(call.record.phase)
	observed: rh.Instance_Page_Index
	candidate, terminal, why := rh.pinned_events(path, call.record.session, {selected.revision, selected.instance}, cursor.after, limit, &observed)
	if !history(root, &call, guard) {return {}, {}, .Stale}
	if why != .None {
		if (why == .Incomplete || why == .Missing) && was_active && x.active(call.record.phase) && cursor == {} {return {}, {}, .Pending}
		return {}, {}, .Unavailable
	}
	phase, confirmed := end_phase(terminal.end)
	if !confirmed || (!x.active(call.record.phase) && call.record.phase != phase) {return {}, {}, .Unavailable}
	stamp := rq.Cursor{session = candidate.session_id, head = terminal.revision, after = cursor.after, chain = terminal.chain}
	if cursor != {} && !rq.page_matches(cursor, stamp) {return {}, {}, .Stale}
	if index != nil {index^ = observed}
	return candidate, stamp, .Ready
}
