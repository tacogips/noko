package main

// Production decision replay for odin/runhost/plan_questions.qnt. Every step
// decodes the recorded input and drives the real admission, pin comparison,
// question ID check and runstate prepare. Persistence and memory are covered
// by the native process suite, not here.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fp "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import ph "../../planhost"
import rs "../../runstate"
import runhost "../../runhost"

HEAD :: `"id":"wait","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
"fanoutDecl":{"items":["left","right"],"concurrency":1,"question":`

TYPED :: `{"format":"noko-plan-1",` + HEAD + `{"id":"publish","item":1,"prompt":"Publish result?","response":"boolean","required":true}}}}]}`
WEAK :: `{"format":"noko-plan-1",` + HEAD + `{"id":"publish","item":1,"prompt":"Publish result?","response":"boolean","required":false}}}}]}`
OLD :: `{"format":"noko-local-v1",` + HEAD + `{"item":1,"prompt":"Publish result?","response":"boolean"}}}}]}`
LOOKALIKE :: `{"format":"noko-local-v1",` + HEAD + `{"id":"publish","item":1,"prompt":"Publish result?","response":"boolean"}}}}]}`
PLAIN :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"seed"}],"transitions":[]}`

NOW :: 5

Action :: struct {op, form, which, value: string, agent: bool}
Observed :: struct {
	created, opened: bool,
	ver, form: string,
	rev_ok, inst_ok: bool,
	phase, input: string,
	writes, launches, consumes: u64,
}
Expected :: struct {st: Observed, acc: bool, reason: string}
State :: struct {
	o: Observed,
	acc: bool,
	reason: string,
	revision, instance: [32]u8, // committed at create
	handle: fp.Plan,
	owner: local.Owner,
	old: ^fr.Plan,
	plan: ^fr.Plan,
	current, scratch: ^rs.Workspace,
	key: rs.Key,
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
	q.require_exact_fields(r, {"op", "form", "agent", "which", "value"}) or_return
	v.op = text(r, "op") or_return
	v.form = text(r, "form") or_return
	v.agent = flag(r, "agent") or_return
	v.which = text(r, "which") or_return
	v.value = text(r, "value") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(r, {"created", "opened", "ver", "form", "revOk", "instOk", "phase", "input", "writes", "launches", "consumes"}) or_return
	e.st.created = flag(r, "created") or_return
	e.st.opened = flag(r, "opened") or_return
	e.st.ver = text(r, "ver") or_return
	e.st.form = text(r, "form") or_return
	e.st.rev_ok = flag(r, "revOk") or_return
	e.st.inst_ok = flag(r, "instOk") or_return
	e.st.phase = text(r, "phase") or_return
	e.st.input = text(r, "input") or_return
	e.st.writes = number(r, "writes") or_return
	e.st.launches = number(r, "launches") or_return
	e.st.consumes = number(r, "consumes") or_return
	e.acc = flag(row, "acc") or_return
	e.reason = text(row, "reason") or_return
	return e, nil
}

// Harness names map to fixed sources. No trace text reaches production code.
source_of :: proc(form: string) -> (name, source: string, ok: bool) {
	switch form {
	case "typed": return "typed", TYPED, true
	case "weak": return "weak", WEAK, true
	case "old": return "old", OLD, true
	case "lookalike": return "lookalike", LOOKALIKE, true
	case "plain": return "plain", PLAIN, true
	}
	return "", "", false
}

identity :: proc() -> rs.Identity {
	return {run_id = 1, definition = {0 = 9}, policy = {0 = 7}}
}

drive :: proc(s: ^State, c: rs.Command) -> rs.Decision {
	d := rs.prepare(s.current, s.plan, identity(), s.current.revision, {now_ms = NOW}, c, s.scratch)
	if d.status == .Prepared {s.current, s.scratch = s.scratch, s.current}
	return d
}

release_plan :: proc(s: ^State) {
	local.release_owner(&s.owner)
	fp.release(&s.handle)
	if s.old != nil {fr.plan_release(&s.old)}
	s.plan = nil
}

// The scheduler view the host would build for the admitted source.
open_plan :: proc(s: ^State) -> bool {
	release_plan(s)
	_, source, ok := source_of(s.o.form)
	if !ok {return false}
	switch s.o.form {
	case "typed":
		d: fp.Diagnostic
		s.handle, d = ph.open(transmute([]u8)source, nil, ph.local_caps(true), context.allocator)
		if d.code != .None {return false}
		code: fp.Code
		s.owner, code = local.open_owner(&s.handle, ph.local_caps(true), context.allocator)
		if code != .None {return false}
		s.plan = local.owner_plan(&s.owner)
	case "old":
		code: fr.Code
		s.old, code = fr.plan_compile_durable(transmute([]u8)source, context.allocator)
		if code != .None {return false}
		s.plan = s.old
	}
	return true
}

// Seed, accepted sibling and the unissued reservation of the questioned item.
prefix :: proc(s: ^State) -> bool {
	s.current, s.scratch = new(rs.Workspace), new(rs.Workspace)
	if !rs.create(s.current, s.plan, {identity = identity(), limit = 8, deadline_ms = 1000}) {return false}
	for n in 0 ..< 2 {
		d := drive(s, {event = {op = .Reserve}})
		if d.status != .Prepared {return false}
		key := d.record.issued[0]
		if drive(s, {event = {op = .Dispatch, key = key}}).status != .Prepared {return false}
		done := rs.Command{event = {op = .Complete, key = key, outcome = .Success}}
		if n == 1 {done.payload = transmute([]u8)string("L")}
		if drive(s, done).status != .Prepared {return false}
	}
	d := drive(s, {event = {op = .Reserve}})
	if d.status != .Prepared {return false}
	s.key = d.record.issued[0]
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || (count > 0 && steps == 0) {return false}
	count += 1
	steps = 0
	s^ = {}
	s.o = {ver = "none", rev_ok = true, inst_ok = true, phase = "none"}
	s.acc = true
	return true
}

create :: proc(s: ^State, a: Action) -> bool {
	form, source, ok := source_of(a.form)
	if !ok {return false}
	if s.o.created {s.reason = "exists"; return true}
	d, code := runhost.response_decision(transmute([]u8)source, a.agent, .Invalid, context.allocator)
	if code != "" {s.reason = known(code); return true}
	s.o.created, s.o.opened, s.o.form = true, true, form
	s.o.ver = "legacy" if d.mode == .Old_Wait else "plan1"
	s.revision, s.instance = d.revision, d.instance
	s.o.writes += 1
	if !d.question {return true}
	s.o.phase = "ready"
	// A wrongly admitted source diverges on the decision. It has no view.
	if form != "typed" && form != "old" {return true}
	return open_plan(s) && prefix(s)
}

known :: proc(code: string) -> string {
	switch code {
	case "invalid_plan": return "invalid_plan"
	case "denied": return "denied"
	case "out_of_memory": return "out_of_memory"
	}
	return "other"
}

reopen :: proc(s: ^State) -> bool {
	s.o.opened = false
	if !s.o.created {s.reason = "missing"; return true}
	_, source, ok := source_of(s.o.form)
	if !ok {return false}
	version := runhost.Policy_Version.Plan_1 if s.o.ver == "plan1" else runhost.Policy_Version.Legacy
	d, code := runhost.response_decision(transmute([]u8)source, true, version, context.allocator)
	if code != "" {s.reason = known(code); return true}
	info := runhost.Binding_Info{version = version}
	info.header.identity.definition = s.revision
	if !s.o.rev_ok {info.header.identity.definition[0] ~= 1}
	pin := s.instance
	if !s.o.inst_ok {pin[0] ~= 1}
	if !runhost.plan_pin_matches(info, pin, d.revision, d.instance) {s.reason = "pin_mismatch"; return true}
	s.o.opened = true
	if s.current == nil {return true}
	return open_plan(s)
}

answer :: proc(s: ^State, a: Action) -> bool {
	s.reason = "stale_question"
	if !s.o.opened || s.current == nil {return true}
	id, revision, _ := runhost.pending_question_id(s.current, s.plan)
	switch a.which {
	case "current":
	case "stale_id": id[0] = '1' if id[0] == '0' else '0'
	case "stale_rev": revision += 1
	case: return false
	}
	if !runhost.answer_names_question(s.current, s.plan, string(id[:]), revision) {return true}
	view, waiting := rs.wait_view(s.current)
	if !waiting {return true}
	op := rs.Operation.Answer_True if a.value == "true" else rs.Operation.Answer_False
	if drive(s, {event = {op = op, key = view.park}}).status != .Prepared {return true}
	_, input, eligible := rs.reservation_input(s.current, s.plan, s.key)
	if !eligible {return false}
	switch input {
	case "true": s.o.input = "true"
	case "false": s.o.input = "false"
	case: s.o.input = "other"
	}
	s.reason, s.o.phase = "", "answered"
	s.o.consumes += 1
	s.o.writes += 1
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	steps += 1
	s.reason = ""
	switch a.op {
	case "create": if !create(s, a) {return false}
	case "reopen": if !reopen(s) {return false}
	case "restart":
		s.o.opened = false
		release_plan(s)
	case "substitute":
		if !s.o.created {
			s.reason = "missing"
		} else {
			s.o.opened = false
			if a.which == "rev" {s.o.rev_ok = false} else {s.o.inst_ok = false}
		}
	case "restore": s.o.rev_ok, s.o.inst_ok = true, true
	case "relabel":
		if s.o.form != "typed" {s.reason = "missing"} else {s.o.ver, s.o.opened = "legacy", false}
	case "park":
		if !s.o.opened || s.current == nil || drive(s, {event = {op = .Park, key = s.key}}).status != .Prepared {
			s.reason = "stale"
		} else {
			if !rs.wait_is_pending(s.current) {return false}
			s.o.phase = "pending"
			s.o.writes += 1
		}
	case "answer": if !answer(s, a) {return false}
	case "dispatch":
		if !s.o.opened || s.current == nil || drive(s, {event = {op = .Dispatch, key = s.key}}).status != .Prepared {
			s.reason = "stale"
		} else {
			s.o.phase = "dispatched"
			s.o.launches += 1
			s.o.writes += 1
		}
	case: return false
	}
	s.acc = s.reason == ""
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "acc", e.acc, s.acc)
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	ok = q.check_field(diffs, "created", e.st.created, s.o.created) && ok
	ok = q.check_field(diffs, "opened", e.st.opened, s.o.opened) && ok
	ok = q.check_field(diffs, "ver", e.st.ver, s.o.ver) && ok
	ok = q.check_field(diffs, "form", e.st.form, s.o.form) && ok
	ok = q.check_field(diffs, "revOk", e.st.rev_ok, s.o.rev_ok) && ok
	ok = q.check_field(diffs, "instOk", e.st.inst_ok, s.o.inst_ok) && ok
	ok = q.check_field(diffs, "phase", e.st.phase, s.o.phase) && ok
	ok = q.check_field(diffs, "input", e.st.input, s.o.input) && ok
	ok = q.check_field(diffs, "writes", e.st.writes, s.o.writes) && ok
	ok = q.check_field(diffs, "launches", e.st.launches, s.o.launches) && ok
	ok = q.check_field(diffs, "consumes", e.st.consumes, s.o.consumes) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {
	release_plan(s)
	if s.current != nil {free(s.current); s.current = nil}
	if s.scratch != nil {free(s.scratch); s.scratch = nil}
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "plan-questions", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {os.exit(1)}
}
