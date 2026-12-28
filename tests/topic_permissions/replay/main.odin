// The model supplies commands and external journal operations. All topic
// observation and projection decisions run through the production package.
package main

import "core:os"
import q "../../../quint-odin"
import tc "../../../odin/topiccli"
import tp "../../../odin/topics"
import wb "../../../odin/workboard"

Replay :: struct {
	state: ^tp.State,
	pins: [2]tp.Permission_Pin,
	journal: [2]Journal,
	code: string,
}

Journal :: struct {
	answered, dispatched, value, cancelled, superseded: bool,
	cursor: tp.Sequence,
}

init :: proc(r: ^Replay, a: Action) -> bool {
	if _, ok := a.(Action_Init); !ok {return false}
	st, ok := tp.state_new()
	if !ok {return false}
	r.state, r.code = st, "Ok"
	names := [2]string{"topic:alpha", "topic:beta"}
	for name, i in names {
		id, valid := wb.topic_make(name)
		if !valid {return false}
		out := tp.apply(st, {bot = 42, target = id, key = {42, id, 0},
		                    order = tp.Order_Version(i), op = tp.Create{title = name}})
		if out.reason != .None {return false}
		p := &r.pins[i]
		p.scope.device, p.scope.inode, p.scope.key = 1, 2, {42, id, 1}
		p.scope.task_n = u8(copy(p.scope.task[:], "t-a"))
		p.scope.generation, p.scope.run_id, p.scope.park = 1, u64(i + 1), 6
		for &c in p.scope.question {c = '0'}
		p.scope.question[len(p.scope.question) - 15] = '6'
		for &c in p.scope.digest {c = 'a'}
		copy(p.packet.handover[:], "h-00000000000000000000000000000001")
		copy(p.packet.request[:], "x-00000000000000000000000000000001")
		p.packet.digest = p.scope.digest
		p.packet.instance[0], p.packet.park_chain[0], p.binding[0] = 1, 1, 1
		p.version, p.fence, p.task_revision = 3, 1, 3
		r.journal[i].cursor = 1
	}
	return true
}

step :: proc(r: ^Replay, a: Action) -> bool {
	act, ok := a.(Action_Apply)
	if !ok {return false}
	x := act.value
	if x.topic < 0 || x.topic > 1 || x.target < 0 || x.target > 1 {return false}
	p := r.pins[x.topic]
	p.scope.key.topic = r.pins[x.target].scope.key.topic
	j := &r.journal[x.topic]
	r.code = "Ok"
	switch x.op {
	case "evict":
		for _ in 0 ..< tp.MAX_HISTORY {
			key := r.pins[x.topic].scope.key
			ad := tp.admit(r.state, key.bot, key.topic, key, tp.Request_ID(r.state.n_receipts) + 1)
			if ad.reason != .None || !ad.fresh {return false}
		}
	case "disconnect":
		key := r.pins[x.topic].scope.key
		page := tp.history(r.state, key.topic, {key.bot, key.topic, j.cursor}, 1)
		if page.reason != .None && page.reason != .Cursor_Expired {return false}
	case "cut":
		// The caller loses the reply. Neither durable authority is reset.
	case "cancel":
		j.cancelled = true
	case "supersede":
		j.superseded = true
	case "publish", "project", "answer", "recover":
		r.code = operate(r, p, j, x)
	case:
		return false
	}
	return true
}

operate :: proc(r: ^Replay, pin: tp.Permission_Pin, j: ^Journal, x: Input) -> string {
	found, why := tp.permission_lookup(r.state, pin.scope, false)
	live := tc.Permission_Live{
		current = !j.superseded, stopped = j.cancelled, in_budget = true, same_source = true,
		pending = !j.answered, reserved = !j.dispatched, answers = int(j.answered),
		dispatches = int(j.dispatched),
	}
	if x.op == "publish" && why == .Missing {
		// A named run in the foreign topic has no matching sealed task.
		if x.topic != x.target {return "Scope"}
		code := tc.permission_live_code(live, false)
		if code != .Ok {return tc_name(code)}
		_, _, stored := tp.permission_register(r.state, pin)
		return topic_name(stored)
	}
	if why != .None {return topic_name(why)}
	if x.op == "project" || x.op == "publish" {
		if x.op == "publish" && !j.answered {return "Ok"}
		observed := tp.Permission_Answer{}
		if j.answered {observed = {7, j.value}}
		_, _, stored := tp.permission_project(r.state, pin, observed)
		return topic_name(stored)
	}
	if found.request == 0 {return "Missing"}
	code := tc.permission_live_code(live, x.op == "recover")
	if code == .Ok {
		if x.op == "answer" {j.answered, j.value = true, x.value}
		if x.op == "recover" {j.dispatched = true}
	}
	return tc_name(code)
}

topic_name :: proc(why: tp.Reason) -> string {
	#partial switch why {
	case .None: return "Ok"
	case .Missing: return "Missing"
	case .Scope_Mismatch: return "Scope"
	case .Invalid: return "Stale"
	}
	return "Unexpected"
}

tc_name :: proc(code: tc.Permission_Code) -> string {
	#partial switch code {
	case .Ok: return "Ok"
	case .Stale: return "Stale"
	case .Superseded: return "Superseded"
	case .Duplicate: return "Duplicate"
	case .Cancelled: return "Cancelled"
	}
	return "Unexpected"
}

compare :: proc(r: ^Replay, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	if len(expected.rows) != 2 {return false}
	ok := q.check_field(diffs, "code", expected.code, r.code)
	for e, i in expected.rows {
		pin := r.pins[i].scope
		p, why := tp.permission_lookup(r.state, pin, false)
		j := r.journal[i]
		page := tp.history(r.state, pin.key.topic, {pin.key.bot, pin.key.topic, j.cursor}, 1)
		ok = q.check_field(diffs, "requested", e.requested, why == .None && p.request != 0) && ok
		ok = q.check_field(diffs, "resolved", e.resolved, p.resolution != 0) && ok
		ok = q.check_field(diffs, "answered", e.answered, j.answered) && ok
		ok = q.check_field(diffs, "dispatched", e.dispatched, j.dispatched) && ok
		ok = q.check_field(diffs, "value", e.value, j.value) && ok
		ok = q.check_field(diffs, "cancelled", e.cancelled, j.cancelled) && ok
		ok = q.check_field(diffs, "current", e.current, !j.superseded) && ok
		ok = q.check_field(diffs, "latest", e.latest, i64(page.latest)) && ok
		ok = q.check_field(diffs, "cursor", e.cursor, i64(j.cursor)) && ok
		if p.resolution != 0 {
			ok = q.check_field(diffs, "projected value", j.value, p.answer.value) && ok
		}
	}
	return ok
}

cleanup :: proc(r: ^Replay) {tp.state_free(r.state)}

main :: proc() {
	driver := q.Driver(Replay, Expected, Action){
		name = "topic_permission", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = init, apply_step = step, compare = compare, cleanup = cleanup,
	}
	os.exit(q.run_cli(driver))
}
