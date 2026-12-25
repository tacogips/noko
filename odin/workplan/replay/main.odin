// Replays Quint traces of odin/workplan/model.qnt against the production
// decide. Inputs are decoded from the recorded trace only; the expected tag,
// payload, reason, expected version and cumulative dispatch count come from
// the model and are compared field by field with what decide returned.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import wb "../../workboard"
import wp ".."

Action :: struct {
	op:                                                   u64,
	store, write, has_exp, registered:                    bool,
	profile, target, grant, gop, gtopic, exp:             u64,
	topic, ver, ra, rb, rc, rr, t1, t2, rev, st, ext, tgt: u64,
}

Out :: struct {
	kind, why, cmd:                string,
	op, exp, tp, p1, p2, rev, st, xk, xt: u64,
}

Expected :: struct {
	out:        Out,
	dispatches: u64,
}

Replay_State :: struct {
	actual:     Out,
	dispatches: u64,
	started:    bool,
}

runs, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"inp", "out", "dispatches"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "store", "profile", "target", "write", "grant", "gop", "gtopic", "hasExp", "exp", "topic", "ver", "registered", "ra", "rb", "rc", "rr", "t1", "t2", "rev", "st", "ext", "tgt"}) or_return
	v.op = num(r, "op") or_return
	v.store = flag(r, "store") or_return
	v.profile = num(r, "profile") or_return
	v.target = num(r, "target") or_return
	v.write = flag(r, "write") or_return
	v.grant = num(r, "grant") or_return
	v.gop = num(r, "gop") or_return
	v.gtopic = num(r, "gtopic") or_return
	v.has_exp = flag(r, "hasExp") or_return
	v.exp = num(r, "exp") or_return
	v.topic = num(r, "topic") or_return
	v.ver = num(r, "ver") or_return
	v.registered = flag(r, "registered") or_return
	v.ra = num(r, "ra") or_return
	v.rb = num(r, "rb") or_return
	v.rc = num(r, "rc") or_return
	v.rr = num(r, "rr") or_return
	v.t1 = num(r, "t1") or_return
	v.t2 = num(r, "t2") or_return
	v.rev = num(r, "rev") or_return
	v.st = num(r, "st") or_return
	v.ext = num(r, "ext") or_return
	v.tgt = num(r, "tgt") or_return
	if !(v.op <= INIT_OP || (v.op >= u64(wp.Operation.Unlink) && v.op <= u64(wp.Operation.Unblock))) || v.profile > 2 || v.target > 2 || v.grant > 2 || !(v.gop <= u64(wp.Operation.Show) || (v.gop >= u64(wp.Operation.Unlink) && v.gop <= u64(wp.Operation.Unblock))) || v.gtopic > 3 || v.topic < 1 || v.topic > 2 {return {}, bad("input outside model")}
	if v.ra > 3 || v.rb > 3 || v.rc > 4 || v.rr > 4 || v.t1 > 3 || v.t2 > 3 || v.st > 10 {return {}, bad("reference outside model")}
	if v.ext > 2 || v.tgt > 2 || (v.ext != 0 && (wp.Operation(v.op) != .Link || v.tgt == 0)) {return {}, bad("external target outside model")}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	o := q.expect_record(q.field_value(row, "out")) or_return
	q.require_exact_fields(o, {"kind", "why", "op", "cmd", "exp", "tp", "p1", "p2", "rev", "st", "xk", "xt"}) or_return
	e.out.kind = q.expect_string(q.field_value(o, "kind")) or_return
	e.out.why = q.expect_string(q.field_value(o, "why")) or_return
	e.out.cmd = q.expect_string(q.field_value(o, "cmd")) or_return
	e.out.op = num(o, "op") or_return
	e.out.exp = num(o, "exp") or_return
	e.out.tp = num(o, "tp") or_return
	e.out.p1 = num(o, "p1") or_return
	e.out.p2 = num(o, "p2") or_return
	e.out.rev = num(o, "rev") or_return
	e.out.st = num(o, "st") or_return
	e.out.xk = num(o, "xk") or_return
	e.out.xt = num(o, "xt") or_return
	e.dispatches = num(row, "dispatches") or_return
	return e, nil
}

TOPICS := [3]string{"", "topic:alpha", "topic:beta"}
// Inert external targets, indexed by the model value.
TARGETS := [3]string{"", "drone-7", "note 1"}
// The ordinal the model uses for its initial state. It is the signed Assign
// action, which this model does not dispatch.
INIT_OP :: 13
#assert(u64(wp.Operation.Assign) == INIT_OP && u64(wp.Operation.Unlink) == 23 && u64(wp.Operation.Unblock) == 26)

topic_of :: proc(index: u64) -> wb.Topic_ID {
	t, _ := wb.topic_make(TOPICS[index])
	return t
}

blank :: proc() -> Out {
	return Out{kind = "none", why = "None", cmd = "", op = INIT_OP}
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != INIT_OP {return false}
	runs += 1
	s^ = {}
	s.actual = blank()
	s.started = true
	return true
}

request_of :: proc(a: Action) -> (req: wp.Request, ok: bool) {
	topic := topic_of(a.topic)
	t1, t2 := wb.Task_ID(a.t1), wb.Task_ID(a.t2)
	#partial switch wp.Operation(a.op) {
	case .Register: req = wp.Register_Req{topic}
	case .Create: req = wp.Create_Req{topic, wb.Kind(a.t1), "t", t2}
	case .Retitle: req = wp.Retitle_Req{topic, t1, "t"}
	case .Move: req = wp.Move_Req{topic, t1, t2}
	case .Locate: req = wp.Locate_Req{topic, t1, t2}
	case .Unlocate: req = wp.Unlocate_Req{topic, t1, t2}
	case .Status: req = wp.Status_Req{topic, t1, wb.Status(a.st), a.rev}
	case .Link:
		req = wp.Link_Req{topic, t1, t2}
		if a.ext != 0 {req = wp.External_Link_Req{topic, t1, wb.Target_Kind(a.ext), TARGETS[a.tgt]}}
	case .Comment: req = wp.Comment_Req{topic, t1, "t", wb.Comment_ID(a.t2)}
	case .Promote: req = wp.Promote_Req{topic, t1, wb.Comment_ID(a.t2)}
	case .List: req = wp.List_Req{topic}
	case .Lanes: req = wp.Lanes_Req{topic}
	case .Show: req = wp.Show_Req{topic, t1}
	case .Unlink: req = wp.Unlink_Req{topic, t1, t2}
	case .Depend: req = wp.Depend_Req{topic, t1, t2}
	case .Undepend: req = wp.Undepend_Req{topic, t1, t2}
	case .Unblock: req = wp.Unblock_Req{topic, t1, a.rev}
	case: return nil, false
	}
	return req, true
}

capability_of :: proc(a: Action) -> wp.Capability {
	c := wp.Capability {
		store        = a.store,
		profile      = wp.Binding(a.profile),
		target       = wp.Binding(a.target),
		write        = a.write,
		topic        = topic_of(a.gtopic == 3 ? 0 : a.gtopic),
		has_expected = a.has_exp,
		expected     = a.exp,
	}
	switch a.grant {
	case 1: c.op_grant = .Unknown
	case 2: c.op_grant, c.op = .Named, wp.Operation(a.gop)
	}
	return c
}

facts_of :: proc(a: Action) -> wp.Facts {
	return wp.Facts{version = a.ver, registered = a.registered, a = wp.Ref(a.ra), b = wp.Ref(a.rb), comment = wp.Comment_Ref(a.rc), reply = wp.Comment_Ref(a.rr)}
}

// Name and payload of the command exactly as the board will receive it. The
// switch stays exhaustive: a new command must be named here before it builds.
describe :: proc(c: wb.Command, o: ^Out) {
	switch v in c {
	case wb.Register_Topic: o.cmd, o.tp = "Register_Topic", topic_index(v.topic)
	case wb.Create: o.cmd, o.tp, o.p1, o.p2 = "Create", topic_index(v.topic), u64(v.kind), u64(v.parent)
	case wb.Retitle: o.cmd, o.p1 = "Retitle", u64(v.id)
	case wb.Move: o.cmd, o.p1, o.p2 = "Move", u64(v.id), u64(v.parent)
	case wb.Locate: o.cmd, o.p1, o.p2 = "Locate", u64(v.id), u64(v.parent)
	case wb.Unlocate: o.cmd, o.p1, o.p2 = "Unlocate", u64(v.id), u64(v.parent)
	case wb.Set_Status: o.cmd, o.p1, o.rev, o.st = "Set_Status", u64(v.id), v.expected_revision, u64(v.status)
	case wb.Add_Link: o.cmd, o.tp, o.p1, o.p2 = "Add_Link", topic_index(v.topic), u64(v.from), u64(v.to)
	case wb.Add_Comment: o.cmd, o.p1, o.p2 = "Add_Comment", u64(v.task), u64(v.reply)
	case wb.Promote: o.cmd, o.tp, o.p1, o.p2 = "Promote", topic_index(v.topic), u64(v.task), u64(v.comment)
	case wb.Add_External: o.cmd, o.tp, o.p1, o.xk, o.xt = "Add_External", topic_index(v.topic), u64(v.task), u64(v.kind), target_index(v.target)
	case wb.Remove_Link: o.cmd, o.tp, o.p1, o.p2 = "Remove_Link", topic_index(v.topic), u64(v.from), u64(v.to)
	case wb.Add_Dependency: o.cmd, o.tp, o.p1, o.p2 = "Add_Dependency", topic_index(v.topic), u64(v.task), u64(v.required)
	case wb.Remove_Dependency: o.cmd, o.tp, o.p1, o.p2 = "Remove_Dependency", topic_index(v.topic), u64(v.task), u64(v.required)
	case wb.Unblock: o.cmd, o.p1, o.rev = "Unblock", u64(v.id), v.expected_revision
	case: o.cmd = "?"
	}
}

topic_index :: proc(t: wb.Topic_ID) -> u64 {
	for i in 1 ..= 2 {
		if topic_of(u64(i)) == t {return u64(i)}
	}
	return 0
}

// 99 is outside the model, so an altered target never compares equal.
target_index :: proc(target: string) -> u64 {
	for text, i in TARGETS {
		if i > 0 && text == target {return u64(i)}
	}
	return 99
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started || a.op == INIT_OP {return false}
	steps += 1
	req, ok := request_of(a)
	if !ok {return false}
	out := blank()
	d := wp.decide(req, capability_of(a), facts_of(a))
	// Signed handover dispatches are outside the replayed Quint model.
	#partial switch v in d {
	case wp.Reject:
		out.kind, out.why, out.op = "reject", fmt.tprintf("%v", v.why), u64(v.op)
	case wp.Query:
		out.kind, out.why, out.op, out.tp, out.p1 = "query", "None", u64(v.op), topic_index(v.topic), u64(v.task)
	case wp.Dispatch:
		out.kind, out.why, out.op, out.exp = "dispatch", "None", u64(v.op), v.expected
		describe(v.command, &out)
		s.dispatches += 1
	case: return false
	}
	s.actual = out
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "kind", e.out.kind, s.actual.kind)
	ok = q.check_field(diffs, "why", e.out.why, s.actual.why) && ok
	ok = q.check_field(diffs, "cmd", e.out.cmd, s.actual.cmd) && ok
	ok = q.check_field(diffs, "op", e.out.op, s.actual.op) && ok
	ok = q.check_field(diffs, "exp", e.out.exp, s.actual.exp) && ok
	ok = q.check_field(diffs, "tp", e.out.tp, s.actual.tp) && ok
	ok = q.check_field(diffs, "p1", e.out.p1, s.actual.p1) && ok
	ok = q.check_field(diffs, "p2", e.out.p2, s.actual.p2) && ok
	ok = q.check_field(diffs, "rev", e.out.rev, s.actual.rev) && ok
	ok = q.check_field(diffs, "st", e.out.st, s.actual.st) && ok
	ok = q.check_field(diffs, "xk", e.out.xk, s.actual.xk) && ok
	ok = q.check_field(diffs, "xt", e.out.xt, s.actual.xt) && ok
	ok = q.check_field(diffs, "dispatches", e.dispatches, s.dispatches) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	if a.op == INIT_OP {return "init"}
	return wp.op_name(wp.Operation(a.op))
}

cleanup :: proc(s: ^Replay_State) {
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "workplan", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	// A shrunk init-only prefix legitimately replays zero steps; an empty run is not a pass.
	if runs == 0 {os.exit(1)}
}
