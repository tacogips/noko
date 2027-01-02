package main

// Production decision replay for odin/runstate/wait.qnt. Every step decodes the
// recorded input and drives the real runstate prepare. Status, fence, answer,
// eligibility, typed input, counters and terminal are compared after every
// step. The package imports no store, host, process driver or UI.
//
// RUNSTATE_WAIT_MUTANT is not read here. Mutation controls rebuild this
// driver against a mutated copy of the production sources instead.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fc "../../flowcore"
import rs ".."

PLAN :: `{"format":"noko-local-v1","id":"wait","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
"fanoutDecl":{"items":["left","right"],"concurrency":1,
"question":{"item":1,"prompt":"Publish result?","response":"boolean"}}}}]}`

QUESTIONED_SERIAL :: 3

Action :: struct {op: string, attempt, rev: u64, cancel: bool}
Snapshot :: struct {
	rev, high, slot, attempt, phase, park_attempt, park_rev, answer: u64,
	consumes, dispatches, eligible, input, terminal: u64,
}
Expected :: struct {cur, prev: Snapshot, status: string}
State :: struct {
	plan: ^fc.Plan,
	current, scratch: ^rs.Workspace,
	prev, cur: Snapshot,
	status: string,
	key: rs.Key,
	consumes, dispatches: u64,
}
count, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "attempt", "rev", "cancel"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.attempt = number(r, "attempt") or_return
	v.rev = number(r, "rev") or_return
	v.cancel = q.expect_bool(q.field_value(r, "cancel")) or_return
	if v.rev > rs.MAX_REVISION || v.attempt > 2*rs.MAX_REVISION {
		return {}, bad("input outside model")
	}
	return v, nil
}

snapshot :: proc(row: q.Record, name: string) -> (s: Snapshot, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"rev", "high", "slot", "attempt", "phase", "parkAttempt", "parkRev",
	                           "answer", "consumes", "dispatches", "eligible", "input", "terminal"}) or_return
	s.rev = number(r, "rev") or_return
	s.high = number(r, "high") or_return
	s.slot = number(r, "slot") or_return
	s.attempt = number(r, "attempt") or_return
	s.phase = number(r, "phase") or_return
	s.park_attempt = number(r, "parkAttempt") or_return
	s.park_rev = number(r, "parkRev") or_return
	s.answer = number(r, "answer") or_return
	s.consumes = number(r, "consumes") or_return
	s.dispatches = number(r, "dispatches") or_return
	s.eligible = number(r, "eligible") or_return
	s.input = number(r, "input") or_return
	s.terminal = number(r, "terminal") or_return
	return s, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = snapshot(row, "cur") or_return
	e.prev = snapshot(row, "prev") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

identity :: proc() -> rs.Identity {
	return {run_id = 1, definition = {0 = 9}, policy = {0 = 7}}
}

NOW :: 5

// Advance the production workspace by one command. Used by the prefix and steps.
drive :: proc(s: ^State, c: rs.Command, cancel := false) -> rs.Decision {
	d := rs.prepare(s.current, s.plan, identity(), s.current.revision, {now_ms = NOW, cancel = cancel}, c, s.scratch)
	if d.status == .Prepared {s.current, s.scratch = s.scratch, s.current}
	return d
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.cancel || a.rev != 0 || a.attempt != 0 || (count > 0 && steps == 0) {return false}
	count += 1
	steps = 0
	plan, code := fc.plan_compile_durable(transmute([]u8)string(PLAN), context.allocator)
	if code != .None {return false}
	s.plan = plan
	s.current, s.scratch = new(rs.Workspace), new(rs.Workspace)
	s.consumes, s.dispatches = 0, 0
	h := rs.Header{identity = identity(), limit = 8, deadline_ms = 1000}
	if !rs.create(s.current, plan, h) {return false}
	// Production prefix: the seed literal and the accepted sibling (item 0).
	d := drive(s, {event = {op = .Reserve}})
	if d.status != .Prepared {return false}
	seed := d.record.issued[0]
	if drive(s, {event = {op = .Dispatch, key = seed}}).status != .Prepared {return false}
	if drive(s, {event = {op = .Complete, key = seed, outcome = .Success}}).status != .Prepared {return false}
	d = drive(s, {event = {op = .Reserve}})
	if d.status != .Prepared {return false}
	left := d.record.issued[0]
	if drive(s, {event = {op = .Dispatch, key = left}}).status != .Prepared {return false}
	done := rs.Command{event = {op = .Complete, key = left, outcome = .Success}, payload = transmute([]u8)string("L")}
	if drive(s, done).status != .Prepared {return false}
	s.key = {}
	s.status = "Created"
	// The model starts with prev equal to cur, so mirror that before step one.
	if !observe(s) {return false}
	s.prev = s.cur
	return true
}

observe :: proc(s: ^State) -> bool {
	w := s.current
	o := Snapshot{
		rev = w.revision, high = w.highest_attempt, consumes = s.consumes, dispatches = s.dispatches,
		terminal = u64(w.terminal.cause),
	}
	switch w.terminal.cause {
	case .None: o.terminal = 0
	case .Cancelled: o.terminal = 5
	case .Ambiguous: o.terminal = 7
	case .Succeeded, .Failed, .Step_Limit, .Timeout, .Stalled, .Exhausted, .Internal, .Out_Of_Memory:
		return false
	}
	for entry in w.active[:w.active_n] {
		if entry.key.ticket.serial != QUESTIONED_SERIAL {return false}
		s.key = entry.key
		o.attempt = entry.key.attempt
		o.slot = 1 if entry.phase == .Reserved else 2
		if entry.phase == .Reserved {
			_, input, eligible := rs.reservation_input(w, s.plan, entry.key)
			if eligible {
				o.eligible = 1
				if input == "true" {o.input = 1}
				else if input == "false" {o.input = 2}
				else {return false}
			}
		}
	}
	if r, present := rs.receipt(w, s.key.ticket); present && w.active_n == 0 {
		o.attempt = r.attempt
		switch r.disposition {
		case .Success: o.slot = 3
		case .Unlaunched: o.slot = 4
		case .Uncertain: o.slot = 5
		case .Failure, .Absent: return false
		}
	}
	if view, waiting := rs.wait_view(w); waiting {
		o.phase = u64(view.phase)
		o.park_attempt = view.park.attempt
		o.park_rev = view.revision
		if view.phase == .Answered {o.answer = 1 if view.answer else 2}
	}
	s.cur = o
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.current == nil {return false}
	s.prev = s.cur
	key := s.key
	key.attempt = a.attempt
	c: rs.Command
	switch a.op {
	case "reserve": c.op = .Reserve
	case "park": c.op, c.key = .Park, key
	case "answer_true": c.op, c.key = .Answer_True, key
	case "answer_false": c.op, c.key = .Answer_False, key
	case "dispatch": c.op, c.key = .Dispatch, key
	case "success":
		c.op, c.key, c.outcome = .Complete, key, .Success
		c.payload = transmute([]u8)string("ok")
	case "cancel": c.op, c.reason = .Stop, .Cancel
	case "recover": c.op = .Recover
	case "poll": c.op = .Poll
	case: return false
	}
	d := rs.prepare(s.current, s.plan, identity(), a.rev, {now_ms = NOW, cancel = a.cancel}, c, s.scratch)
	switch d.status {
	case .Invalid: return false
	case .Prepared:
		s.current, s.scratch = s.scratch, s.current
		s.status = "Prepared"
		if d.record.event.op == .Answer_True || d.record.event.op == .Answer_False {s.consumes += 1}
		if d.record.event.op == .Dispatch && d.record.event.key.ticket.serial == QUESTIONED_SERIAL {s.dispatches += 1}
	case .Rejected_Identity: s.status = "Rejected_Identity"
	case .Rejected_Revision: s.status = "Rejected_Revision"
	case .Frozen: s.status = "Frozen"
	case .Stale: s.status = "Stale"
	case .Idle: s.status = "Idle"
	}
	steps += 1
	return observe(s)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	labels := [2]string{"cur", "prev"}
	for label in labels {
		w := e.cur if label == "cur" else e.prev
		g := s.cur if label == "cur" else s.prev
		ok = q.check_field(diffs, fmt.tprintf("%s.rev", label), w.rev, g.rev) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.high", label), w.high, g.high) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.slot", label), w.slot, g.slot) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.attempt", label), w.attempt, g.attempt) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.phase", label), w.phase, g.phase) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.parkAttempt", label), w.park_attempt, g.park_attempt) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.parkRev", label), w.park_rev, g.park_rev) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.answer", label), w.answer, g.answer) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.consumes", label), w.consumes, g.consumes) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.dispatches", label), w.dispatches, g.dispatches) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.eligible", label), w.eligible, g.eligible) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.input", label), w.input, g.input) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.terminal", label), w.terminal, g.terminal) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {
	if s.plan != nil {fc.plan_release(&s.plan)}
	if s.current != nil {free(s.current)}
	if s.scratch != nil {free(s.scratch)}
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "runstate-wait", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {os.exit(1)}
}
