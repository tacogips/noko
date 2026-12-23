// Replays Quint traces of odin/instruction/model.qnt through the public
// production decision. Inputs alone drive it. Every state, count and reason is
// compared with the trace.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import instruction ".."

Model_Row :: struct {
	state:              string,
	owner, fence, last: u64,
}

Action :: struct {
	op:                                        string,
	owner, fence, now, deadline:               u64,
	same, delivered:                           bool,
	consent, policy, cancelled, binding, order: bool,
}

Expected :: struct {
	row, prev: Model_Row,
	status:    string,
	starts:    u64,
}

Replay_State :: struct {
	row, prev: instruction.Row,
	status:    string,
	starts:    u64,
	started:   bool,
}

runs, steps: int

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"row", "prevRow", "status", "starts", "inp"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "owner", "fence", "same", "delivered", "consent", "policy", "cancelled", "binding", "order", "now", "deadline"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.owner = num(r, "owner") or_return
	v.fence = num(r, "fence") or_return
	v.now = num(r, "now") or_return
	v.deadline = num(r, "deadline") or_return
	v.same = flag(r, "same") or_return
	v.delivered = flag(r, "delivered") or_return
	v.consent = flag(r, "consent") or_return
	v.policy = flag(r, "policy") or_return
	v.cancelled = flag(r, "cancelled") or_return
	v.binding = flag(r, "binding") or_return
	v.order = flag(r, "order") or_return
	return v, nil
}

decode_row :: proc(record: q.Record, name: string) -> (m: Model_Row, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(record, name)) or_return
	q.require_exact_fields(r, {"state", "owner", "fence", "last"}) or_return
	m.state = q.expect_string(q.field_value(r, "state")) or_return
	m.owner = num(r, "owner") or_return
	m.fence = num(r, "fence") or_return
	m.last = num(r, "last") or_return
	return m, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.row = decode_row(row, "row") or_return
	e.prev = decode_row(row, "prevRow") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	e.starts = num(row, "starts") or_return
	return e, nil
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	s^ = {status = "None", started = true}
	runs += 1
	return true
}

op_of :: proc(name: string) -> (instruction.Op, bool) {
	switch name {
	case "intake": return .Intake, true
	case "claim": return .Claim, true
	case "start": return .Start, true
	case "release": return .Release, true
	case "complete": return .Complete, true
	case "deny": return .Deny, true
	case "fail": return .Fail, true
	case "cancel": return .Cancel, true
	case "reconcile": return .Reconcile, true
	}
	return .Intake, false
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	op, known := op_of(a.op)
	if !known {return false}
	event := instruction.Event{
		op = op, owner = a.owner, fence = a.fence, same = a.same, delivered = a.delivered,
		facts = {consent = a.consent, policy = a.policy, cancelled = a.cancelled, binding = a.binding, order = a.order, now = a.now, deadline = a.deadline},
	}
	after, why := instruction.step(s.row, event)
	s.prev, s.row = s.row, after
	s.status = fmt.tprintf("%v", why)
	if op == .Start && why == .None {s.starts += 1}
	steps += 1
	return true
}

observed :: proc(r: instruction.Row) -> Model_Row {
	return Model_Row{fmt.tprintf("%v", r.state), r.owner, r.fence, r.last_time}
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	got, before := observed(s.row), observed(s.prev)
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "starts", e.starts, s.starts) && ok
	ok = q.check_field(diffs, "row.state", e.row.state, got.state) && ok
	ok = q.check_field(diffs, "row.owner", e.row.owner, got.owner) && ok
	ok = q.check_field(diffs, "row.fence", e.row.fence, got.fence) && ok
	ok = q.check_field(diffs, "row.last", e.row.last, got.last) && ok
	ok = q.check_field(diffs, "prev.state", e.prev.state, before.state) && ok
	ok = q.check_field(diffs, "prev.fence", e.prev.fence, before.fence) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {s^ = {}}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "instruction", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {os.exit(1)}
}
