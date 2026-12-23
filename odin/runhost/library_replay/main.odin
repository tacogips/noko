package main

// Production decision replay for odin/runhost/library.qnt. Every call step
// builds a typed request and drives the public shape and route decisions of
// runhost. Head changes use the real runstate prepare on a real durable plan.
// The child, unsettled parent and existing run facts are harness facts.
// Persistence, memory and processes are covered by the native suite.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fr "../../flowrun"
import rs "../../runstate"
import runhost ".."

SOURCE :: `{"format":"noko-local-v1","id":"wait","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
"fanoutDecl":{"items":["left","right"],"concurrency":1,"question":{"item":1,"prompt":"Publish result?","response":"boolean"}}}}]}`

NOW :: 5

Action :: struct {op, ids, auth, fence: string}
Observed :: struct {
	created, opened:      bool,
	phase, cause:         string,
	rev, launches:        u64,
	child:                bool,
	route:                string,
}
Expected :: struct {st: Observed, acc: bool, reason: string}
State :: struct {
	o:                Observed,
	acc:              bool,
	reason:           string,
	plan:             ^fr.Plan,
	current, scratch: ^rs.Workspace,
	key:              rs.Key,
}
count, steps: int

text :: proc(r: q.Record, field: string) -> (string, q.Decode_Error) {
	return q.expect_string(q.field_value(r, field))
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

number :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"inp", "st", "acc", "reason"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "ids", "auth", "fence"}) or_return
	v.op = text(r, "op") or_return
	v.ids = text(r, "ids") or_return
	v.auth = text(r, "auth") or_return
	v.fence = text(r, "fence") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(r, {"created", "opened", "phase", "cause", "rev", "launches", "child", "route"}) or_return
	e.st.created = flag(r, "created") or_return
	e.st.opened = flag(r, "opened") or_return
	e.st.phase = text(r, "phase") or_return
	e.st.cause = text(r, "cause") or_return
	e.st.rev = number(r, "rev") or_return
	e.st.launches = number(r, "launches") or_return
	e.st.child = flag(r, "child") or_return
	e.st.route = text(r, "route") or_return
	e.acc = flag(row, "acc") or_return
	e.reason = text(row, "reason") or_return
	return e, nil
}

identity :: proc() -> rs.Identity {
	return {run_id = 1, definition = {0 = 9}, policy = {0 = 7}}
}

drive :: proc(s: ^State, c: rs.Command) -> (rs.Decision, bool) {
	d := rs.prepare(s.current, s.plan, identity(), s.current.revision, {now_ms = NOW}, c, s.scratch)
	if d.status != .Prepared {return d, false}
	s.current, s.scratch = s.scratch, s.current
	s.o.rev = s.current.revision
	return d, true
}

release :: proc(s: ^State) {
	if s.plan != nil {fr.plan_release(&s.plan)}
	if s.current != nil {free(s.current)}
	if s.scratch != nil {free(s.scratch)}
	s.current, s.scratch = nil, nil
}

reserve_and_start :: proc(s: ^State) -> (rs.Key, bool) {
	d, ok := drive(s, {event = {op = .Reserve}})
	if !ok {return {}, false}
	key := d.record.issued[0]
	_, ok = drive(s, {event = {op = .Dispatch, key = key}})
	return key, ok
}

complete :: proc(s: ^State, key: rs.Key, payload: string) -> bool {
	_, ok := drive(s, {event = {op = .Complete, key = key, outcome = .Success}, payload = transmute([]u8)payload})
	return ok
}

// Seed, accepted left item and the reservation of the questioned right item.
prefix :: proc(s: ^State) -> bool {
	code: fr.Code
	s.plan, code = fr.plan_compile_durable(transmute([]u8)string(SOURCE), context.allocator)
	if code != .None {return false}
	s.current, s.scratch = new(rs.Workspace), new(rs.Workspace)
	if !rs.create(s.current, s.plan, {identity = identity(), limit = 8, deadline_ms = 1000}) {return false}
	for payload in ([]string{"", "L"}) {
		key, ok := reserve_and_start(s)
		if !ok || !complete(s, key, payload) {return false}
	}
	d, ok := drive(s, {event = {op = .Reserve}})
	if !ok {return false}
	s.key = d.record.issued[0]
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || (count > 0 && steps == 0) {return false}
	count += 1
	steps = 0
	release(s)
	s^ = {}
	s.o = {phase = "none", cause = "none", route = "none"}
	s.acc = true
	return true
}

grant_of :: proc(auth: string) -> (has: bool, grant: fr.Grant, ok: bool) {
	valid := fr.Grant{executable = "/bin/false", working_dir = "/tmp", home = "/tmp", model = "m-1"}
	switch auth {
	case "absent": return false, {}, true
	case "valid": return true, valid, true
	case "invalid":
		valid.executable = "relative"
		return true, valid, true
	case "hidden": return false, valid, true
	}
	return false, {}, false
}

operation_of :: proc(name: string) -> (runhost.Library_Op, bool) {
	switch name {
	case "inspect": return .Inspect, true
	case "create": return .Run, true
	case "status": return .Status, true
	case "resume": return .Resume, true
	case "derive": return .Rerun, true
	}
	return .Inspect, false
}

fence_of :: proc(s: ^State, name: string) -> (Maybe(u64), bool) {
	switch name {
	case "none": return nil, true
	case "current": return s.o.rev, true
	case "stale": return s.o.rev + 1, true
	case "zero": return u64(0), true
	case "max": return max(u64), true
	}
	return nil, false
}

// The public production shape of one call. Ids name the harness operands.
shape_of :: proc(s: ^State, a: Action, op: runhost.Library_Op) -> (runhost.Library_Shape, bool) {
	has, grant, known := grant_of(a.auth)
	expected, fence_known := fence_of(s, a.fence)
	if !known || !fence_known {return {}, false}
	root, id := "/synthetic", u64(7)
	switch a.ids {
	case "ok", "same":
	case "zero": id = 0
	case "max": id = max(u64)
	case "badroot": root = "relative"
	case: return {}, false
	}
	shape: runhost.Library_Shape
	switch op {
	case .Inspect:
		shape = {well_formed = true, authority = runhost.library_authority(has, grant)}
	case .Run:
		shape = runhost.library_create_shape({root = root, run_id = id, file = "wf.json", max_steps = 8, deadline_ms = 1000, has_grant = has, grant = grant})
	case .Status, .Resume:
		shape = runhost.library_resume_shape({root = root, run_id = id, has_grant = has, grant = grant, expected_revision = expected})
	case .Rerun:
		child := id if a.ids == "same" else 8
		shape = runhost.library_derive_shape({root = root, parent = id, child = child, step_id = "end", has_grant = has, grant = grant}, expected)
	}
	shape.expected = expected
	return shape, true
}

route_name :: proc(r: runhost.Library_Route) -> string {
	switch r {
	case .Refuse: return "refuse"
	case .Inspect: return "inspect"
	case .Create: return "create"
	case .Status: return "status"
	case .Resume: return "resume"
	case .Derive: return "derive"
	}
	return "other"
}

serve :: proc(s: ^State, a: Action) -> bool {
	op, known := operation_of(a.op)
	if !known {return false}
	shape, ok := shape_of(s, a, op)
	if !ok {return false}
	route := runhost.library_route(op, shape)
	s.o.route = route_name(route)
	if route == .Refuse {
		s.reason = "usage"
		return true
	}
	if route == .Inspect {return true}
	if route == .Create {
		if s.o.created {
			s.reason = "exists"
		} else if shape.authority != .Valid {
			s.reason = "denied"
		} else {
			if !prefix(s) {return false}
			s.o.created, s.o.opened, s.o.phase, s.o.launches = true, true, "ready", 1
		}
		return true
	}
	if !s.o.created {
		s.reason = "missing"
		return true
	}
	// The owned fence repeats the decision with the observed head.
	shape.observed = s.current.revision
	if runhost.library_route(op, shape) == .Refuse {
		s.o.route, s.reason = "refuse", "stale_revision"
		return true
	}
	#partial switch route {
	case .Resume: return resume(s, shape.authority)
	case .Derive:
		if s.o.phase != "done" {
			s.reason = "unsettled"
		} else if s.current.terminal.cause == .Ambiguous {
			s.reason = "uncertain_work"
		} else if s.current.terminal.cause != .Succeeded {
			s.reason = "unreached"
		} else if s.o.child {
			s.reason = "exists"
		} else if shape.authority != .Valid {
			s.reason = "denied"
		} else {
			s.o.child = true
		}
	}
	return true
}

resume :: proc(s: ^State, authority: runhost.Library_Authority) -> bool {
	if s.o.phase == "done" || rs.wait_is_pending(s.current) {
		s.o.opened = true
		return true
	}
	if authority != .Valid {
		s.reason = "denied"
		return true
	}
	d, ok := drive(s, {event = {op = .Recover}})
	if !ok {return false}
	s.o.opened = true
	if s.current.terminal.cause == .Ambiguous {
		s.o.phase, s.o.cause = "done", "ambiguous"
	} else {
		if d.record.issued_count != 1 {return false}
		s.key = d.record.issued[0]
	}
	return true
}

advance :: proc(s: ^State, a: Action) -> bool {
	s.o.route = "none"
	s.reason = "stale"
	switch a.op {
	case "crash":
		s.o.opened = false
		s.reason = ""
	case "park":
		if s.o.phase != "ready" {return true}
		if _, ok := drive(s, {event = {op = .Park, key = s.key}}); !ok {return false}
		s.o.phase, s.reason = "pending", ""
	case "answer":
		if s.o.phase != "pending" {return true}
		view, waiting := rs.wait_view(s.current)
		if !waiting {return false}
		if _, ok := drive(s, {event = {op = .Answer_True, key = view.park}}); !ok {return false}
		s.o.phase, s.reason = "answered", ""
	case "dispatch":
		if s.o.phase != "answered" {return true}
		if _, ok := drive(s, {event = {op = .Dispatch, key = s.key}}); !ok {return false}
		s.o.launches += 1
		s.o.phase, s.reason = "dispatched", ""
	case "finish":
		if s.o.phase != "dispatched" {return true}
		if !complete(s, s.key, "R") {return false}
		join, ok := reserve_and_start(s)
		if !ok || !complete(s, join, "") {return false}
		if s.current.terminal.cause != .Succeeded {return false}
		s.o.phase, s.o.cause, s.reason = "done", "succeeded", ""
	case "cancel":
		if s.o.phase != "ready" && s.o.phase != "pending" {return true}
		if _, ok := drive(s, {event = {op = .Stop, reason = .Cancel}}); !ok {return false}
		if s.current.terminal.cause != .Cancelled {return false}
		s.o.phase, s.o.cause, s.reason = "done", "cancelled", ""
	case: return false
	}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	steps += 1
	s.reason = ""
	switch a.op {
	case "inspect", "create", "status", "resume", "derive":
		if !serve(s, a) {return false}
	case:
		if !advance(s, a) {return false}
	}
	s.acc = s.reason == ""
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "acc", e.acc, s.acc)
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	ok = q.check_field(diffs, "route", e.st.route, s.o.route) && ok
	ok = q.check_field(diffs, "created", e.st.created, s.o.created) && ok
	ok = q.check_field(diffs, "opened", e.st.opened, s.o.opened) && ok
	ok = q.check_field(diffs, "phase", e.st.phase, s.o.phase) && ok
	ok = q.check_field(diffs, "cause", e.st.cause, s.o.cause) && ok
	ok = q.check_field(diffs, "rev", e.st.rev, s.o.rev) && ok
	ok = q.check_field(diffs, "launches", e.st.launches, s.o.launches) && ok
	ok = q.check_field(diffs, "child", e.st.child, s.o.child) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {
	release(s)
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "library", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {os.exit(1)}
}
