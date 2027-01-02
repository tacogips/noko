#+test
package workplan

import wb "../workboard"
import "core:strings"
import "core:testing"

topic :: proc(text: string) -> wb.Topic_ID {
	id, _ := wb.topic_make(text)
	return id
}

edit_cap :: proc(op: Operation, t: wb.Topic_ID, expected: u64) -> Capability {
	return Capability{store = true, profile = .Local, target = .Local, write = true, op_grant = .Named, op = op, topic = t, has_expected = true, expected = expected}
}

read_cap :: proc() -> Capability {
	return Capability{store = true}
}

@(test)
names_round_trip :: proc(t: ^testing.T) {
	for op in Operation {
		got, ok := op_parse(op_name(op))
		testing.expect(t, ok && got == op)
		id := strings.concatenate({OP_PREFIX, op_name(op)}, context.temp_allocator)
		id_op, id_ok := op_parse_id(id)
		testing.expect(t, id_ok && id_op == op)
	}
	for bad in ([]string{"", "Register", "register ", "noko", "list2"}) {
		_, ok := op_parse(bad)
		testing.expectf(t, !ok, "%q", bad)
	}
	for bad in ([]string{"", "noko.work.", "noko.work.nope", "noko.board.list", "register"}) {
		_, ok := op_parse_id(bad)
		testing.expectf(t, !ok, "%q", bad)
	}
}

@(test)
operation_follows_tag :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	cases := [?]struct {
		req: Request,
		op:  Operation,
	}{
		{Register_Req{tp}, .Register},
		{Create_Req{topic = tp}, .Create},
		{Retitle_Req{topic = tp}, .Retitle},
		{Move_Req{topic = tp}, .Move},
		{Locate_Req{topic = tp}, .Locate},
		{Unlocate_Req{topic = tp}, .Unlocate},
		{Status_Req{topic = tp}, .Status},
		{Link_Req{topic = tp}, .Link},
		{Comment_Req{topic = tp}, .Comment},
		{Promote_Req{topic = tp}, .Promote},
		{List_Req{tp}, .List},
		{Lanes_Req{tp}, .Lanes},
		{Show_Req{topic = tp}, .Show},
	}
	for c in cases {
		op, ok := operation_of(c.req)
		testing.expect(t, ok && op == c.op)
		testing.expect_value(t, is_edit(op), int(op) <= int(Operation.Promote))
	}
	_, ok := operation_of(nil)
	testing.expect(t, !ok)
}

@(test)
admission_checks_each_grant :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	req := Request(Retitle_Req{topic = tp, task = 2, title = "x"})
	good := edit_cap(.Retitle, tp, 3)
	testing.expect_value(t, admit(req, good), Refusal.None)
	c := good
	c.store = false
	testing.expect_value(t, admit(req, c), Refusal.Denied_Store)
	c = good
	c.profile = .Other
	testing.expect_value(t, admit(req, c), Refusal.Denied_Profile)
	c.profile = .Absent
	testing.expect_value(t, admit(req, c), Refusal.Denied_Profile)
	c = good
	c.target = .Other
	testing.expect_value(t, admit(req, c), Refusal.Denied_Target)
	c = good
	c.write = false
	testing.expect_value(t, admit(req, c), Refusal.Denied_Write)
	c = good
	c.op = .Move
	testing.expect_value(t, admit(req, c), Refusal.Denied_Operation)
	c = good
	c.op_grant = .Unknown
	testing.expect_value(t, admit(req, c), Refusal.Denied_Operation)
	c.op_grant = .Absent
	testing.expect_value(t, admit(req, c), Refusal.Denied_Operation)
	c = good
	c.topic = topic("topic:b")
	testing.expect_value(t, admit(req, c), Refusal.Denied_Topic)
	c = good
	c.has_expected = false
	testing.expect_value(t, admit(req, c), Refusal.Denied_Version)
}

@(test)
reads_reject_write_flags :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	for req in ([]Request{List_Req{tp}, Lanes_Req{tp}, Show_Req{tp, 1}}) {
		testing.expect_value(t, admit(req, read_cap()), Refusal.None)
		c := read_cap()
		c.write = true
		testing.expect_value(t, admit(req, c), Refusal.Write_On_Read)
		c = read_cap()
		c.profile = .Local
		testing.expect_value(t, admit(req, c), Refusal.Write_On_Read)
		c = read_cap()
		c.has_expected = true
		testing.expect_value(t, admit(req, c), Refusal.Write_On_Read)
		c = read_cap()
		c.store = false
		testing.expect_value(t, admit(req, c), Refusal.Denied_Store)
		_, is_query := decide(req, read_cap(), Facts{}).(Query)
		testing.expect(t, is_query)
	}
}

@(test)
edit_dispatch_carries_matching_command_and_version :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	facts := Facts{version = 4, registered = true, lookup = .Anchored, a = .Local, b = .Local, comment = .Open}
	req := Request(Status_Req{topic = tp, task = 2, status = .Todo, revision = 1})
	disp, ok := decide(req, edit_cap(.Status, tp, 4), facts).(Dispatch)
	testing.expect(t, ok)
	testing.expect_value(t, disp.expected, u64(4))
	testing.expect_value(t, disp.op, Operation.Status)
	cmd, cok := disp.command.(wb.Set_Status)
	testing.expect(t, cok && cmd.id == 2 && cmd.status == .Todo && cmd.expected_revision == 1)
	// A grant naming a different edit never dispatches.
	r, rok := decide(req, edit_cap(.Move, tp, 4), facts).(Reject)
	testing.expect(t, rok && r.why == .Denied_Operation)
}

@(test)
every_edit_dispatches_its_own_command :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	facts := Facts{version = 2, registered = true, lookup = .Anchored, a = .Local, b = .Local, comment = .Open, reply = .Open}
	reqs := []Request{
		Register_Req{tp},
		Create_Req{topic = tp, kind = .Task, title = "x", parent = 0},
		Retitle_Req{topic = tp, task = 2, title = "x"},
		Move_Req{topic = tp, task = 2, parent = 3},
		Locate_Req{topic = tp, task = 2, parent = 3},
		Unlocate_Req{topic = tp, task = 2, parent = 3},
		Status_Req{topic = tp, task = 2, status = .Todo, revision = 0},
		Link_Req{tp, 2, 3},
		Comment_Req{topic = tp, task = 2, body = "b", reply = 1},
		Promote_Req{tp, 2, 1},
		External_Link_Req{tp, 2, .Note, "n"},
		Unlink_Req{tp, 2, 3},
		Depend_Req{tp, 2, 3},
		Undepend_Req{tp, 2, 3},
		Unblock_Req{topic = tp, task = 2, revision = 0},
	}
	for req in reqs {
		op, _ := operation_of(req)
		disp, ok := decide(req, edit_cap(op, tp, 2), facts).(Dispatch)
		testing.expectf(t, ok && disp.op == op && disp.expected == 2, "%v", op)
		matches := false
		switch c in disp.command {
		case wb.Register_Topic: matches = op == .Register
		case wb.Create: matches = op == .Create
		case wb.Retitle: matches = op == .Retitle && c.id == 2
		case wb.Move: matches = op == .Move && c.id == 2 && c.parent == 3
		case wb.Locate: matches = op == .Locate
		case wb.Unlocate: matches = op == .Unlocate
		case wb.Set_Status: matches = op == .Status
		case wb.Add_Link: matches = op == .Link
		case wb.Add_Comment: matches = op == .Comment
		case wb.Promote: matches = op == .Promote
		case wb.Add_External: matches = op == .Link && c.task == 2 && c.kind == .Note && c.target == "n"
		case wb.Remove_Link: matches = op == .Unlink && c.from == 2 && c.to == 3
		case wb.Add_Dependency: matches = op == .Depend && c.task == 2 && c.required == 3
		case wb.Remove_Dependency: matches = op == .Undepend && c.task == 2 && c.required == 3
		case wb.Unblock: matches = op == .Unblock && c.id == 2
		}
		testing.expectf(t, matches, "wrong command for %v", op)
	}
}

@(test)
stale_version_precedes_object_lookup :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	// The object is also absent and the topic missing; stale still wins.
	facts := Facts{version = 5, a = .Absent}
	for req in ([]Request{
			Retitle_Req{topic = tp, task = 9, title = "x"},
			Register_Req{tp},
			Link_Req{tp, 1, 2},
			Promote_Req{tp, 9, 9},
		}) {
		op, _ := operation_of(req)
		r, ok := decide(req, edit_cap(op, tp, 4), facts).(Reject)
		testing.expectf(t, ok && r.why == .Stale_Store, "%v", op)
	}
}

expect_why :: proc(t: ^testing.T, req: Request, tp: wb.Topic_ID, f: Facts, want: Refusal) {
	op, _ := operation_of(req)
	r, ok := decide(req, edit_cap(op, tp, 1), f).(Reject)
	testing.expectf(t, ok && r.why == want, "%v want %v got %v", op, want, r.why)
}

@(test)
scope_and_duplicate_refusals :: proc(t: ^testing.T) {
	tp := topic("topic:a")
	base := Facts{version = 1, registered = true, lookup = .Anchored, a = .Local, b = .Local}
	f := base
	f.registered = false
	expect_why(t, Retitle_Req{topic = tp, task = 2, title = "x"}, tp, f, .Missing_Topic)
	// Registering and creating are allowed on an unregistered topic.
	_, ok := decide(Register_Req{tp}, edit_cap(.Register, tp, 1), f).(Dispatch)
	testing.expect(t, ok)
	_, ok = decide(Create_Req{topic = tp, kind = .Task, title = "x"}, edit_cap(.Create, tp, 1), f).(Dispatch)
	testing.expect(t, ok)
	f = base
	f.a = .Absent
	expect_why(t, Move_Req{topic = tp, task = 2, parent = 3}, tp, f, .Missing_Task)
	f = base
	f.b = .Foreign
	expect_why(t, Locate_Req{topic = tp, task = 2, parent = 3}, tp, f, .Scope_Mismatch)
	f = base
	f.a = .Foreign
	expect_why(t, Link_Req{tp, 2, 3}, tp, f, .Scope_Mismatch)
	f = base
	f.comment = .Promoted
	expect_why(t, Promote_Req{tp, 2, 1}, tp, f, .Already_Promoted)
	f.comment = .Foreign
	expect_why(t, Promote_Req{tp, 2, 1}, tp, f, .Scope_Mismatch)
	f.comment = .Absent
	expect_why(t, Promote_Req{tp, 2, 1}, tp, f, .Missing_Comment)
	f = base
	f.reply = .Foreign
	expect_why(t, Comment_Req{topic = tp, task = 2, body = "b", reply = 1}, tp, f, .Scope_Mismatch)
	f.reply = .Absent
	expect_why(t, Comment_Req{topic = tp, task = 2, body = "b", reply = 1}, tp, f, .Missing_Comment)
}

@(test)
facts_follow_the_image :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	a, b := topic("topic:a"), topic("topic:b")
	r := wb.apply(&s, 0, wb.Create{topic = a, kind = .Task, title = "one"})
	testing.expect_value(t, r.reason, wb.Reason.None)
	r = wb.apply(&s, 1, wb.Create{topic = b, kind = .Task, title = "two"})
	testing.expect_value(t, r.reason, wb.Reason.None)
	// Anchors are 1 and 3; tasks 2 and 4.
	f := facts_of(&s, Retitle_Req{topic = a, task = r.task - 2, title = "x"})
	testing.expect(t, f.version == 2 && f.registered && f.a == .Local)
	f = facts_of(&s, Retitle_Req{topic = a, task = r.task, title = "x"})
	testing.expect_value(t, f.a, Ref.Foreign)
	f = facts_of(&s, Retitle_Req{topic = a, task = 99, title = "x"})
	testing.expect_value(t, f.a, Ref.Absent)
	f = facts_of(&s, Move_Req{topic = a, task = r.task - 2, parent = 0})
	testing.expect(t, f.a == .Local && f.b == .None)
	f = facts_of(&s, Register_Req{topic("topic:c")})
	testing.expect(t, !f.registered && f.lookup == .Missing_Topic)
	// Facts are read-only.
	testing.expect_value(t, s.version, u64(2))
}
