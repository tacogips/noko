package main

// External production decision replay for tests/answer_cross/answer_cross.qnt.
// Every step decodes the recorded input and drives the public runstate
// decisions. No store, host or channel code is imported. Transport and grants
// are checked by the real processes in check.py.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fr "../../../odin/flowrun"
import rs "../../../odin/runstate"

PLAN :: `{"format":"noko-local-v1","id":"cross","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
"fanoutDecl":{"items":["left","right"],"concurrency":1,
"question":{"item":1,"prompt":"Publish result?","response":"boolean"}}}}]}`

QUESTIONED_SERIAL :: 3
JOIN_SERIAL :: 4
NOW :: 5

Action :: struct {op, who: string, attempt, rev, value: u64}

// Field order matches the model State record.
FIELDS :: [20]string{
	"rev", "high", "slot", "stage", "attempt", "phase", "parkRev", "answer", "consumed", "consumes",
	"claims", "completions", "input", "sibling", "joined", "terminal", "cliRev", "cliAttempt",
	"svcRev", "svcAttempt",
}
Snapshot :: [20]u64

Expected :: struct {cur, prev: Snapshot, status: string}

State :: struct {
	plan: ^fr.Plan,
	current, scratch: ^rs.Workspace,
	prev, cur: Snapshot,
	status: string,
	left: fr.Ticket,
	left_receipt: rs.Receipt,
	// The last key seen for the questioned and join reservations.
	key: rs.Key,
	consumed, consumes, claims, completions: u64,
	cli_rev, cli_attempt, svc_rev, svc_attempt: u64,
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
	q.require_exact_fields(r, {"op", "who", "attempt", "rev", "value"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.who = q.expect_string(q.field_value(r, "who")) or_return
	v.attempt = number(r, "attempt") or_return
	v.rev = number(r, "rev") or_return
	v.value = number(r, "value") or_return
	if v.rev > rs.MAX_REVISION || v.attempt > 2*rs.MAX_REVISION || v.value > 2 {
		return {}, bad("input outside model")
	}
	return v, nil
}

snapshot :: proc(row: q.Record, name: string) -> (s: Snapshot, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	fields := FIELDS
	q.require_exact_fields(r, {
		"rev", "high", "slot", "stage", "attempt", "phase", "parkRev", "answer", "consumed", "consumes",
		"claims", "completions", "input", "sibling", "joined", "terminal", "cliRev", "cliAttempt",
		"svcRev", "svcAttempt",
	}) or_return
	for field, i in fields {
		s[i] = number(r, field) or_return
	}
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

drive :: proc(s: ^State, c: rs.Command) -> (rs.Decision, bool) {
	d := rs.prepare(s.current, s.plan, identity(), s.current.revision, {now_ms = NOW}, c, s.scratch)
	if d.status != .Prepared {return d, false}
	s.current, s.scratch = s.scratch, s.current
	return d, true
}

run_one :: proc(s: ^State, payload: string) -> (key: rs.Key, ok: bool) {
	d := drive(s, {event = {op = .Reserve}}) or_return
	key = d.record.issued[0]
	_ = drive(s, {event = {op = .Dispatch, key = key}}) or_return
	c := rs.Command{event = {op = .Complete, key = key, outcome = .Success}}
	if fr.plan_node_kind(s.plan, key.ticket.step) == .Agent {c.payload = transmute([]u8)payload}
	_ = drive(s, c) or_return
	return key, true
}

// Releases everything a session holds. Safe on a partially built one.
cleanup :: proc(s: ^State) {
	if s.plan != nil {fr.plan_release(&s.plan)}
	if s.current != nil {free(s.current)}
	if s.scratch != nil {free(s.scratch)}
	s.current, s.scratch = nil, nil
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.rev != 0 || a.attempt != 0 || a.value != 0 || (count > 0 && steps == 0) {return false}
	cleanup(s)
	s^ = {}
	count += 1
	steps = 0
	plan, code := fr.plan_compile_durable(transmute([]u8)string(PLAN), context.allocator)
	if code != .None {return false}
	s.plan = plan
	current, current_err := new(rs.Workspace)
	s.current = current
	scratch, scratch_err := new(rs.Workspace)
	s.scratch = scratch
	if current_err != nil || scratch_err != nil {return false}
	h := rs.Header{identity = identity(), limit = 8, deadline_ms = 1000}
	if !rs.create(s.current, plan, h) {return false}
	// Production prefix: the seed literal and the accepted left sibling.
	_ = run_one(s, "") or_return
	left := run_one(s, "L-out") or_return
	s.left = left.ticket
	s.left_receipt = rs.receipt(s.current, s.left) or_return
	s.status = "Created"
	if !observe(s) {return false}
	s.prev = s.cur
	return true
}

code_of :: proc(text: string) -> u64 {
	switch text {
	case "true": return 1
	case "false": return 2
	}
	return 3
}

observe :: proc(s: ^State) -> bool {
	w := s.current
	o: Snapshot
	o[0], o[1] = w.revision, w.highest_attempt
	for entry in rs.active_view(w) {
		serial := entry.key.ticket.serial
		phase := u64(1) if entry.phase == .Reserved else u64(2)
		s.key = entry.key
		o[4] = entry.key.attempt
		switch serial {
		case QUESTIONED_SERIAL:
			o[2] = phase
			if entry.phase == .Reserved {
				if _, input, eligible := rs.reservation_input(w, s.plan, entry.key); eligible {
					o[12] = code_of(input)
				}
			}
		case JOIN_SERIAL: o[3] = phase
		case: return false
		}
	}
	questioned := s.left
	questioned.serial, questioned.item = QUESTIONED_SERIAL, 1
	if r, present := rs.receipt(w, questioned); present {
		#partial switch r.disposition {
		case .Success: o[2] = 3
		case .Unlaunched: o[2] = 4
		case .Uncertain: o[2] = 5
		case: return false
		}
	}
	// A closed join ticket has a receipt under its own step and wave.
	for i in 0 ..< int(w.scheduler.used) {
		r := w.receipts[i]
		if r.ticket.serial == JOIN_SERIAL && r.disposition != .Absent {o[3] = 3}
	}
	if view, waiting := rs.wait_view(w); waiting {
		o[5], o[6] = u64(view.phase), view.revision
		if view.phase == .Answered {o[7] = 1 if view.answer else 2}
	}
	o[8], o[9], o[10], o[11] = s.consumed, s.consumes, s.claims, s.completions
	left, kept := rs.receipt(w, s.left)
	o[13] = 1 if kept && left == s.left_receipt else 0
	// The joined bytes, read back from production. A terminal stop clears them.
	if s.completions == 1 && (w.terminal.cause == .None || w.terminal.cause == .Succeeded) {
		switch string(rs.input_view(w)) {
		case `["L-out","true-out"]`: o[14] = 1
		case `["L-out","false-out"]`: o[14] = 2
		case: o[14] = 3
		}
	}
	#partial switch w.terminal.cause {
	case .None: o[15] = 0
	case .Succeeded: o[15] = 1
	case .Cancelled: o[15] = 5
	case .Ambiguous: o[15] = 7
	case: return false
	}
	o[16], o[17], o[18], o[19] = s.cli_rev, s.cli_attempt, s.svc_rev, s.svc_attempt
	s.cur = o
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.current == nil {return false}
	s.prev = s.cur
	steps += 1
	if a.op == "observe" {
		question := rs.pending_question(s.current, s.plan) or_return
		switch a.who {
		case "cli": s.cli_rev, s.cli_attempt = question.revision, question.key.attempt
		case "svc": s.svc_rev, s.svc_attempt = question.revision, question.key.attempt
		case: return false
		}
		s.status = "Observed"
		return observe(s)
	}
	key := s.key
	key.attempt = a.attempt
	c: rs.Command
	switch a.op {
	case "reserve": c.op = .Reserve
	case "park": c.op, c.key = .Park, key
	case "answer":
		switch a.value {
		case 1: c.op = .Answer_True
		case 2: c.op = .Answer_False
		case: return false
		}
		c.key = key
	case "dispatch": c.op, c.key = .Dispatch, key
	case "success":
		c.op, c.key, c.outcome = .Complete, key, .Success
		if key.ticket.serial == QUESTIONED_SERIAL {
			// The worker echoes the input production committed for it.
			answer, known := rs.answer_for(s.current, key.ticket)
			c.payload = transmute([]u8)string("true-out" if known && answer else "false-out")
		}
	case "cancel": c.op, c.reason = .Stop, .Cancel
	case "recover": c.op = .Recover
	case "poll": c.op = .Poll
	case: return false
	}
	d := rs.prepare(s.current, s.plan, identity(), a.rev, {now_ms = NOW}, c, s.scratch)
	switch d.status {
	case .Invalid: return false
	case .Prepared:
		s.current, s.scratch = s.scratch, s.current
		s.status = "Prepared"
		#partial switch d.record.event.op {
		case .Answer_True, .Answer_False:
			s.consumes += 1
			s.consumed = 1 if d.record.event.op == .Answer_True else 2
		case .Dispatch:
			if d.record.event.key.ticket.serial == QUESTIONED_SERIAL {s.claims += 1}
		case .Complete:
			if d.record.event.key.ticket.serial == QUESTIONED_SERIAL {s.completions += 1}
		}
	case .Rejected_Identity: s.status = "Rejected_Identity"
	case .Rejected_Revision: s.status = "Rejected_Revision"
	case .Frozen: s.status = "Frozen"
	case .Stale: s.status = "Stale"
	case .Idle: s.status = "Idle"
	}
	return observe(s)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	fields := FIELDS
	for field, i in fields {
		ok = q.check_field(diffs, fmt.tprintf("cur.%s", field), e.cur[i], s.cur[i]) && ok
		ok = q.check_field(diffs, fmt.tprintf("prev.%s", field), e.prev[i], s.prev[i]) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "answer-cross", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {os.exit(1)}
}
