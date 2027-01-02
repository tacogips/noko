package main

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fc "../../flowcore"
import rs ".."

PLAN :: `{"format":"noko-local-v1","id":"runstate","entryStepId":"seed",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],
"steps":[{"id":"seed","nodeId":"seed"},{"id":"work","nodeId":"child"},{"id":"sink","nodeId":"join"}],
"transitions":[{"fromStepId":"seed","target":{"kind":"fanout","targetStepId":"work",
"joinStepId":"sink","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

Action :: struct {op: string, id, budget, rev, slot, attempt, now: u64, cancel: bool}
Snapshot :: struct {
	id, budget, rev, clock, high, used, terminal, decisive, joins: u64,
	phase, attempt, dispatched, progress, closed, result: [4]u64,
}
Expected :: struct {cur, prev: Snapshot, status: string}
State :: struct {
	plan: ^fc.Plan,
	current, scratch: ^rs.Workspace,
	prev, cur: Snapshot,
	status: string,
	keys: [4]rs.Key,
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
	q.require_exact_fields(r, {"op", "id", "budget", "rev", "slot", "attempt", "now", "cancel"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.id = number(r, "id") or_return
	v.budget = number(r, "budget") or_return
	v.rev = number(r, "rev") or_return
	v.slot = number(r, "slot") or_return
	v.attempt = number(r, "attempt") or_return
	v.now = number(r, "now") or_return
	v.cancel = q.expect_bool(q.field_value(r, "cancel")) or_return
	if v.id < 1 || v.id > 2 || v.budget < 2 || v.budget > 4 || v.slot > 3 ||
	   v.rev > rs.MAX_REVISION || v.attempt > 2*rs.MAX_REVISION || v.now > 45 {
		return {}, bad("input outside model")
	}
	return v, nil
}

four :: proc(r: q.Record, name: string) -> (v: [4]u64, err: q.Decode_Error) {
	list := q.expect_list(q.field_value(r, name)) or_return
	if len(list) != 4 {return {}, bad("expected four tickets")}
	for x, i in list {v[i] = q.expect_int(x, u64) or_return}
	return v, nil
}

snapshot :: proc(row: q.Record, name: string) -> (s: Snapshot, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"id","budget","rev","clock","high","used","terminal","decisive","joins",
	                           "phase","attempt","dispatched","progress","closed","result"}) or_return
	s.id = number(r, "id") or_return
	s.budget = number(r, "budget") or_return
	s.rev = number(r, "rev") or_return
	s.clock = number(r, "clock") or_return
	s.high = number(r, "high") or_return
	s.used = number(r, "used") or_return
	s.terminal = number(r, "terminal") or_return
	s.decisive = number(r, "decisive") or_return
	s.joins = number(r, "joins") or_return
	s.phase = four(r, "phase") or_return
	s.attempt = four(r, "attempt") or_return
	s.dispatched = four(r, "dispatched") or_return
	s.progress = four(r, "progress") or_return
	s.closed = four(r, "closed") or_return
	s.result = four(r, "result") or_return
	return s, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = snapshot(row, "cur") or_return
	e.prev = snapshot(row, "prev") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

identity :: proc(id: u64) -> rs.Identity {
	return {run_id = id, definition = {0 = u8(id)}, policy = {0 = 7}}
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.cancel || a.rev != 0 || a.slot != 0 || a.attempt != 0 || a.now != 0 ||
	   (count > 0 && steps == 0) {return false}
	count += 1
	steps = 0
	plan, code := fc.plan_compile(transmute([]u8)string(PLAN), context.allocator)
	if code != .None {return false}
	s.plan = plan
	s.current, s.scratch = new(rs.Workspace), new(rs.Workspace)
	h := rs.Header{identity = identity(a.id), limit = u32(a.budget), deadline_ms = 40, stall_ms = 5}
	if !rs.create(s.current, plan, h) {return false}
	s.status = "Created"
	s.cur = {id = a.id, budget = a.budget, rev = s.current.revision}
	return true
}

texts := [4]string{"go", "L", "R", `["L","R"]`}

observe :: proc(s: ^State) -> bool {
	w := s.current
	o := Snapshot{
		id = w.header.identity.run_id, budget = u64(w.header.limit), rev = w.revision,
		clock = w.last_ms, high = w.highest_attempt, used = u64(w.scheduler.used),
		terminal = u64(w.terminal.cause), decisive = u64(w.terminal.decisive.ticket.serial),
		joins = u64(w.scheduler.joins), dispatched = s.prev.dispatched,
	}
	for entry in w.active[:w.active_n] {
		if entry.key.ticket.serial == 0 || entry.key.ticket.serial > 4 {return false}
		i := entry.key.ticket.serial-1
		s.keys[i] = entry.key
		o.attempt[i] = entry.key.attempt
		o.phase[i] = 1 if entry.phase == .Reserved else 2
		o.progress[i] = entry.last_progress_ms
		if entry.phase == .Dispatched {o.dispatched[i] = entry.key.attempt}
	}
	uncertain := 0
	for key, i in s.keys {
		r, present := rs.receipt(w, key.ticket)
		if !present {continue}
		o.attempt[i], o.closed[i] = r.attempt, r.revision
		switch r.disposition {
		case .Success:
			o.phase[i] = 3
			ctx: sha2.Context_256
			sha2.init_256(&ctx)
			sha2.update(&ctx, transmute([]u8)texts[i])
			hash: [32]u8
			sha2.final(&ctx, hash[:])
			if hash == r.output.hash && int(r.output.size) == len(texts[i]) {o.result[i] = u64(i+1)}
		case .Failure: o.phase[i] = 4
		case .Unlaunched: o.phase[i] = 5
		case .Uncertain:
			o.phase[i] = 6
			if uncertain >= 2 || w.terminal.uncertain[uncertain] != key {return false}
			uncertain += 1
		case .Absent: return false
		}
	}
	if uncertain != int(w.terminal.uncertain_count) {return false}
	if w.terminal.cause == .Succeeded {
		_, text, ok := rs.terminal_result(w)
		if !ok {return false}
		if text != texts[3] {o.result[3] = 0}
	}
	s.cur = o
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.current == nil || a.budget != s.cur.budget {return false}
	s.prev = s.cur
	key := s.keys[a.slot]
	key.attempt = a.attempt
	c: rs.Command
	switch a.op {
	case "reserve": c.op = .Reserve
	case "dispatch": c.op, c.key = .Dispatch, key
	case "progress": c.op, c.key = .Progress, key
	case "success", "fail", "lost":
		c.op, c.key, c.outcome = .Complete, key, .Success
		if a.op == "fail" {c.outcome = .Failed}
		else if a.op == "lost" {c.outcome = .Lost}
		else if a.slot == 1 || a.slot == 2 {c.payload = transmute([]u8)texts[a.slot]}
	case "cancel": c.op, c.reason = .Stop, .Cancel
	case "recover": c.op = .Recover
	case "poll": c.op = .Poll
	case: return false
	}
	d := rs.prepare(s.current, s.plan, identity(a.id), a.rev, {now_ms = a.now, cancel = a.cancel}, c, s.scratch)
	switch d.status {
	case .Invalid: return false
	case .Prepared:
		s.current, s.scratch = s.scratch, s.current
		s.status = "Prepared"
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
		ok = q.check_field(diffs, fmt.tprintf("%s.id", label), w.id, g.id) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.budget", label), w.budget, g.budget) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.rev", label), w.rev, g.rev) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.clock", label), w.clock, g.clock) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.high", label), w.high, g.high) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.used", label), w.used, g.used) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.terminal", label), w.terminal, g.terminal) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.decisive", label), w.decisive, g.decisive) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.joins", label), w.joins, g.joins) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.phase", label), w.phase, g.phase) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.attempt", label), w.attempt, g.attempt) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.dispatched", label), w.dispatched, g.dispatched) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.progress", label), w.progress, g.progress) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.closed", label), w.closed, g.closed) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.result", label), w.result, g.result) && ok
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
		name = "runstate", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {os.exit(1)}
}
