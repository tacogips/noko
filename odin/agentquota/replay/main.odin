package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import quota ".."

Action :: struct {op, route, body: string, arg, clock: u64}
Ticket :: struct {id, account: u64, route: string}
View :: struct {
	decision, phase, cause: string,
	current, visible, left, right: Ticket,
	serial, launches, commits: u64,
	claimed, settled: [4]bool,
}
State :: struct {probe: quota.Transition_Probe, decision: string}

text :: proc(r: q.Record, name: string) -> (string, q.Decode_Error) {
	return q.expect_string(q.field_value(r, name))
}
number :: proc(r: q.Record, name: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, name), u64)
}
ticket :: proc(r: q.Record, name: string) -> (v: Ticket, err: q.Decode_Error) {
	m := q.expect_record(q.field_value(r, name)) or_return
	q.require_exact_fields(m, {"id", "account", "route"}) or_return
	v.id = number(m, "id") or_return
	v.account = number(m, "account") or_return
	v.route = text(m, "route") or_return
	return
}
ids :: proc(r: q.Record, name: string) -> (v: [4]bool, err: q.Decode_Error) {
	items := q.expect_set(q.field_value(r, name)) or_return
	for item in items {
		id := q.expect_int(item, u64) or_return
		if id < 1 || id > 3 || v[id] {return {}, q.Decode_Fault{.Type_Mismatch, name, 0}}
		v[id] = true
	}
	return
}
decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"op","route","body","arg","clock","decision","s"}) or_return
	v.op = text(row, "op") or_return
	v.route = text(row, "route") or_return
	v.body = text(row, "body") or_return
	v.arg = number(row, "arg") or_return
	v.clock = number(row, "clock") or_return
	return
}
decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (v: View, err: q.Decode_Error) {
	v.decision = text(row, "decision") or_return
	r := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(r, {"phase","cause","current","visible","left","right","serial","launches","commits","claimed","settled"}) or_return
	v.phase = text(r, "phase") or_return
	v.cause = text(r, "cause") or_return
	v.current = ticket(r, "current") or_return
	v.visible = ticket(r, "visible") or_return
	v.left = ticket(r, "left") or_return
	v.right = ticket(r, "right") or_return
	v.serial = number(r, "serial") or_return
	v.launches = number(r, "launches") or_return
	v.commits = number(r, "commits") or_return
	v.claimed = ids(r, "claimed") or_return
	v.settled = ids(r, "settled") or_return
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a != (Action{op = "init"}) {return false}
	quota.probe_init(&s.probe)
	s.decision = "Ok"
	return true
}
apply_step :: proc(s: ^State, a: Action) -> bool {
	route: quota.Route
	switch a.route {
	case "Gemini": route = .Gemini
	case "Antigravity": route = .Antigravity
	case "":
	case: return false
	}
	code, flag, ok := quota.probe_step(&s.probe, a.op, a.arg, a.clock, route, a.body)
	s.decision = fmt.tprintf("%v", flag) if a.op == "cancel" || a.op == "revoke" else fmt.tprintf("%v", code)
	return ok
}

observe :: proc(t: quota.Ticket) -> Ticket {
	if t == {} {return {}}
	if t.serial <= max(u64)-3 || t.owner != 1 || t.grant_id != 1 || t.key.generation != 1 ||
	   t.key.source != .Status || t.key.transport != .Response {return {99, 0, "invalid"}}
	return {t.serial - (max(u64)-3), t.key.account, fmt.tprintf("%v", t.key.route)}
}

compare :: proc(s: ^State, expected: View, diffs: ^[dynamic]q.Field_Diff) -> bool {
	p := &s.probe
	r := &p.reader
	actual := View{
		decision = s.decision, phase = fmt.tprintf("%v", r.phase), cause = fmt.tprintf("%v", r.cause),
		current = observe(r.ticket), serial = r.serial - (max(u64)-3),
		launches = p.launches, commits = p.commits, claimed = p.claimed, settled = p.settled,
	}
	if r.slots[0].active {actual.left = observe(r.slots[0].ticket)}
	if r.slots[1].active {actual.right = observe(r.slots[1].ticket)}
	out := quota.read(r, r.ticket)
	if out.code == .Ok {
		actual.visible = observe(r.ticket)
		if out.snapshot.key != r.ticket.key || out.snapshot.window_count != 1 ||
		   out.snapshot.windows[0].used_percent != (quota.Optional_U64{true, 75_000_000}) {
			actual.visible.route = "invalid snapshot"
		}
	} else if out.snapshot != {} || r.outcome.snapshot != {} {
		actual.visible.route = "leaked snapshot"
	}
	ok := true
	ok = q.check_field(diffs, "decision", expected.decision, actual.decision) && ok
	ok = q.check_field(diffs, "phase", expected.phase, actual.phase) && ok
	ok = q.check_field(diffs, "cause", expected.cause, actual.cause) && ok
	ok = q.check_field(diffs, "current", expected.current, actual.current) && ok
	ok = q.check_field(diffs, "left", expected.left, actual.left) && ok
	ok = q.check_field(diffs, "right", expected.right, actual.right) && ok
	ok = q.check_field(diffs, "visible", expected.visible, actual.visible) && ok
	ok = q.check_field(diffs, "serial", expected.serial, actual.serial) && ok
	ok = q.check_field(diffs, "launches", expected.launches, actual.launches) && ok
	ok = q.check_field(diffs, "commits", expected.commits, actual.commits) && ok
	ok = q.check_field(diffs, "claimed", expected.claimed, actual.claimed) && ok
	ok = q.check_field(diffs, "settled", expected.settled, actual.settled) && ok
	return ok
}
action_name :: proc(a: Action) -> string {return a.op}
main :: proc() {
	driver := q.Driver(State, View, Action){
		name = "agentquota", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
}
