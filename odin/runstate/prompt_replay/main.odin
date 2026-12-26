package main

// Production decision replay for odin/runstate/prompt_park.qnt. Every step
// decodes the recorded input and drives the public runstate prepare. Status,
// keys, parked state, eligibility, counters and terminal are compared after
// every step. No store, host, process driver or UI is imported.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fc "../../flowcore"
import rs ".."

PLAN :: `{"format":"noko-local-v1","id":"repair","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`

NOW :: 5
DEADLINE :: 1000

Action :: struct {op: string, attempt, rev, mode: u64, cancel, late: bool}
Snapshot :: struct {
	mode, rev, high, slot, attempt, prompt, parent, successor, terminal, launches, eligible: u64,
}
Expected :: struct {cur, prev: Snapshot, status: string}
State :: struct {
	plan: ^fc.Plan,
	current, scratch: ^rs.Workspace,
	prev, cur: Snapshot,
	status: string,
	ticket: fc.Ticket,
	mode, launches: u64,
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
	q.require_exact_fields(r, {"op", "attempt", "rev", "cancel", "late", "mode"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.attempt = number(r, "attempt") or_return
	v.rev = number(r, "rev") or_return
	v.mode = number(r, "mode") or_return
	v.cancel = q.expect_bool(q.field_value(r, "cancel")) or_return
	v.late = q.expect_bool(q.field_value(r, "late")) or_return
	if v.rev > rs.MAX_REVISION || v.attempt > 2*rs.MAX_REVISION || v.mode > 1 {
		return {}, bad("input outside model")
	}
	return v, nil
}

snapshot :: proc(row: q.Record, name: string) -> (s: Snapshot, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"mode", "rev", "high", "slot", "attempt", "prompt", "parent",
	                           "successor", "terminal", "launches", "eligible"}) or_return
	s.mode = number(r, "mode") or_return
	s.rev = number(r, "rev") or_return
	s.high = number(r, "high") or_return
	s.slot = number(r, "slot") or_return
	s.attempt = number(r, "attempt") or_return
	s.prompt = number(r, "prompt") or_return
	s.parent = number(r, "parent") or_return
	s.successor = number(r, "successor") or_return
	s.terminal = number(r, "terminal") or_return
	s.launches = number(r, "launches") or_return
	s.eligible = number(r, "eligible") or_return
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

observe :: proc(s: ^State) -> bool {
	w := s.current
	o := Snapshot{
		mode = s.mode, rev = rs.head_revision(w), high = w.highest_attempt,
		launches = s.launches,
	}
	if end, done := rs.terminal_view(w); done {o.terminal = u64(end.cause)}
	active := rs.active_view(w)
	if len(active) > 1 {return false}
	for entry in active {
		s.ticket = entry.key.ticket
		o.attempt = entry.key.attempt
		switch entry.phase {
		case .Reserved: o.slot = 1
		case .Dispatched: o.slot = 2
		case .Rejected: o.slot = 3
		}
		if _, _, eligible := rs.reservation_input(w, s.plan, entry.key); eligible {o.eligible = 1}
	}
	if r, present := rs.receipt(w, s.ticket); present && len(active) == 0 {
		o.attempt = r.attempt
		switch r.disposition {
		case .Success: o.slot = 4
		case .Failure: o.slot = 5
		case .Unlaunched: o.slot = 6
		case .Uncertain: o.slot = 7
		case .Absent: return false
		}
	}
	if p, present := rs.prompt_view(w); present {
		o.prompt = u64(p.phase)
		o.parent = p.parent.attempt
		o.successor = p.successor.attempt
	}
	s.cur = o
	return true
}

release :: proc(s: ^State) {
	if s.plan != nil {fc.plan_release(&s.plan)}
	if s.current != nil {free(s.current); s.current = nil}
	if s.scratch != nil {free(s.scratch); s.scratch = nil}
}

// An agent cannot be the entry step. The model starts after the literal seed
// has settled: head 4, one attempt spent and no modeled launch.
settle_seed :: proc(s: ^State) -> bool {
	key: rs.Key
	for op in ([3]rs.Operation{.Reserve, .Dispatch, .Complete}) {
		c := rs.Command{event = {op = op, key = key}}
		if op == .Complete {c.event.outcome = .Success}
		d := rs.prepare(s.current, s.plan, identity(), rs.head_revision(s.current), {now_ms = NOW}, c, s.scratch)
		if d.status != .Prepared {return false}
		s.current, s.scratch = s.scratch, s.current
		if op == .Reserve {key = d.record.issued[0]}
	}
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.cancel || a.late || a.rev != 0 || a.attempt != 0 || (count > 0 && steps == 0) {return false}
	count += 1
	steps = 0
	release(s)
	plan, code := fc.plan_compile(transmute([]u8)string(PLAN), context.allocator)
	if code != .None {return false}
	s.plan = plan
	s.current, s.scratch = new(rs.Workspace), new(rs.Workspace)
	s.mode, s.launches, s.ticket = a.mode, 0, {}
	h := rs.Header{identity = identity(), limit = 4, deadline_ms = DEADLINE, stall_ms = 10,
		monitored = true, prompt_retry = a.mode == 1}
	if !rs.create(s.current, plan, h) || !settle_seed(s) {return false}
	s.status = "Created"
	if !observe(s) {return false}
	s.prev = s.cur
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.current == nil || a.mode != s.mode {return false}
	s.prev = s.cur
	key := rs.Key{identity = identity(), ticket = s.ticket, attempt = a.attempt}
	c: rs.Command
	switch a.op {
	case "reserve": c.op = .Reserve
	case "dispatch": c.op, c.key = .Dispatch, key
	case "reject": c.op, c.key = .Prompt_Reject, key
	case "retry": c.op, c.key = .Prompt_Retry, key
	case "replace": c.op, c.key = .Replace_Reserve, key
	case "succeed":
		c.op, c.key, c.outcome = .Complete, key, .Success
		c.payload = transmute([]u8)string("ok")
	case "fail": c.op, c.key, c.outcome = .Complete, key, .Failed
	case "recover": c.op = .Recover
	case "poll": c.op = .Poll
	case "cancel": c.op, c.reason = .Stop, .Cancel
	case "abort": c.op, c.reason = .Stop, .Internal
	case: return false
	}
	sample := rs.Sample{now_ms = DEADLINE if a.late else NOW, cancel = a.cancel}
	d := rs.prepare(s.current, s.plan, identity(), a.rev, sample, c, s.scratch)
	switch d.status {
	case .Prepared:
		s.current, s.scratch = s.scratch, s.current
		s.status = "Prepared"
		if d.record.event.op == .Dispatch {s.launches += 1}
	case .Invalid: s.status = "Invalid"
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
		ok = q.check_field(diffs, fmt.tprintf("%s.mode", label), w.mode, g.mode) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.rev", label), w.rev, g.rev) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.high", label), w.high, g.high) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.slot", label), w.slot, g.slot) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.attempt", label), w.attempt, g.attempt) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.prompt", label), w.prompt, g.prompt) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.parent", label), w.parent, g.parent) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.successor", label), w.successor, g.successor) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.terminal", label), w.terminal, g.terminal) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.launches", label), w.launches, g.launches) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.eligible", label), w.eligible, g.eligible) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "runstate-prompt-park", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = release,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {os.exit(1)}
}
