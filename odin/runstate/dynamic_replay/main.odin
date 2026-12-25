package main

// Replays dynamic_wave.qnt traces against production code: the compiled plan,
// rs.create and rs.prepare. It owns no transition rule. It only plays the
// environment (which reply arrives and a dead owner) and compares every state
// field after every step.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import fpl "../../flowplan"
import local "../../flowplan/local"
import fc "../../flowcore"
import rs ".."

RUN_ID :: u64(1)
SOURCE :: -1
JOIN :: -2
SLOTS :: 6 // tickets -2..3
MAX_ISSUED :: 8 // the model issues at most limit = 7 tickets

Ticket_View :: struct {present: bool, phase, attempt, serial: u64}

State_View :: struct {
	items, n: i64,
	conc, limit, used, next, high, rev, cause, joins, owner, stopped: u64,
	done: [SLOTS]bool,
	joinReady: bool,
	live: [SLOTS]Ticket_View,
	first: [MAX_ISSUED]i64,
	first_n: int,
}

Action :: struct {op: string, item, items: i64, cancel: bool, conc, limit: u64}

Expected :: struct {cur: State_View, status: string}

State :: struct {
	handle: fpl.Plan,
	owner_view: local.Owner,
	plan: ^fc.Plan,
	current, scratch: ^rs.Workspace,
	identity: rs.Identity,
	cur: State_View,
	status: string,
}

count, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

signed :: proc(r: q.Record, field: string) -> (i64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), i64)
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

slot_of :: proc(v: q.Value) -> (slot: int, err: q.Decode_Error) {
	item := q.expect_int(v, i64) or_return
	if item < JOIN || item >= SLOTS + JOIN {return 0, bad("ticket out of range")}
	return int(item) - JOIN, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "item", "cancel", "items", "conc", "limit"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.item = signed(r, "item") or_return
	v.cancel = flag(r, "cancel") or_return
	v.items = signed(r, "items") or_return
	v.conc = number(r, "conc") or_return
	v.limit = number(r, "limit") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"items", "conc", "limit", "n", "used", "next", "done", "live", "high", "rev", "cause",
	                           "joinReady", "joins", "first", "owner", "stopped"}) or_return
	c := &e.cur
	c.items = signed(r, "items") or_return
	c.n = signed(r, "n") or_return
	c.conc = number(r, "conc") or_return
	c.limit = number(r, "limit") or_return
	c.used = number(r, "used") or_return
	c.next = number(r, "next") or_return
	c.high = number(r, "high") or_return
	c.rev = number(r, "rev") or_return
	c.cause = number(r, "cause") or_return
	c.joins = number(r, "joins") or_return
	c.owner = number(r, "owner") or_return
	c.stopped = number(r, "stopped") or_return
	c.joinReady = flag(r, "joinReady") or_return
	done := q.expect_set(q.field_value(r, "done")) or_return
	for v in done {
		slot := slot_of(v) or_return
		c.done[slot] = true
	}
	live := q.expect_map(q.field_value(r, "live")) or_return
	for entry in live {
		slot := slot_of(entry.key) or_return
		t := q.expect_record(entry.value) or_return
		q.require_exact_fields(t, {"phase", "attempt", "serial"}) or_return
		c.live[slot].present = true
		c.live[slot].phase = number(t, "phase") or_return
		c.live[slot].attempt = number(t, "attempt") or_return
		c.live[slot].serial = number(t, "serial") or_return
	}
	first := q.expect_list(q.field_value(r, "first")) or_return
	if len(first) > MAX_ISSUED {return e, bad("too many issues")}
	for v, i in first {
		c.first[i] = q.expect_int(v, i64) or_return
	}
	c.first_n = len(first)
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

// The literal holds the items as a JSON array, or an object for a bad source.
source_plan :: proc(items: i64, conc: u64) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"`)
	if items < 0 {
		strings.write_string(&b, "{}")
	} else {
		strings.write_byte(&b, '[')
		for i in 0 ..< items {
			if i > 0 {strings.write_byte(&b, ',')}
			fmt.sbprintf(&b, `\"i%d\"`, i)
		}
		strings.write_byte(&b, ']')
	}
	strings.write_string(&b, `"},{"id":"w","kind":"data","data":{"op":"noko/json-compose","config":{"payload":{"a":1}}}},{"id":"j","kind":"pass"}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"},{"id":"j","nodeId":"j"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"itemsFrom":"","concurrency":`)
	strings.write_u64(&b, conc)
	strings.write_string(&b, `}}}]}`)
	return strings.to_string(b)
}

sample :: proc(now: u64, cancel := false) -> rs.Sample {
	return {now_ms = now, cancel = cancel}
}

// One production transition. Only a prepared record is applied.
propose :: proc(s: ^State, command: rs.Command, at: rs.Sample) {
	d := rs.prepare(s.current, s.plan, s.identity, s.current.revision, at, command, s.scratch)
	switch d.status {
	case .Prepared:
		s.current, s.scratch = s.scratch, s.current
		s.status = "Prepared"
	case .Frozen: s.status = "Frozen"
	case .Idle: s.status = "Idle"
	case .Stale: s.status = "Stale"
	case .Invalid: s.status = "Invalid"
	case .Rejected_Identity: s.status = "Rejected_Identity"
	case .Rejected_Revision: s.status = "Rejected_Revision"
	}
}

// The model's name of a ticket. The plan's steps are source, worker, join.
item_of :: proc(t: fc.Ticket) -> int {
	if t.wave != 0 {return int(t.item)}
	return SOURCE if t.step == 0 else JOIN
}

entry_of :: proc(s: ^State, item: i64) -> (rs.Active, bool) {
	for e in rs.active_view(s.current) {
		if i64(item_of(e.key.ticket)) == item {return e, true}
	}
	return {}, false
}

// Reads every production field back into the model's vocabulary.
observe :: proc(s: ^State) {
	w := s.current
	o := &s.cur
	o.rev = w.revision
	o.high = w.highest_attempt
	term, _ := rs.terminal_view(w)
	o.cause = u64(term.cause)
	o.used = u64(w.scheduler.used)
	o.next = u64(w.scheduler.wave.next)
	o.joins = u64(w.scheduler.joins)
	o.joinReady = w.scheduler.has_ready && w.scheduler.ready == 2
	o.n = i64(w.scheduler.wave.n) if w.receipts[0].disposition == .Success else -1
	o.live, o.done, o.first, o.first_n = {}, {}, {}, 0
	for e in rs.active_view(w) {
		slot := item_of(e.key.ticket) - JOIN
		if slot < 0 || slot >= SLOTS {continue}
		o.live[slot] = {present = true, phase = 1 if e.phase == .Reserved else 2, attempt = e.key.attempt,
			serial = u64(e.key.ticket.serial)}
	}
	// Tickets in serial order: a closed one has a receipt, a live one is active.
	for serial in 1 ..= w.scheduler.used {
		receipt := w.receipts[serial - 1]
		t := receipt.ticket
		if receipt.disposition == .Absent {
			for e in rs.active_view(w) {
				if e.key.ticket.serial == serial {t = e.key.ticket}
			}
		}
		if t.wave == 0 {continue}
		if receipt.disposition == .Success && int(t.item) - JOIN < SLOTS {o.done[int(t.item) - JOIN] = true}
		if o.first_n < MAX_ISSUED {
			o.first[o.first_n] = i64(t.item)
			o.first_n += 1
		}
	}
}

reset :: proc(s: ^State) {
	if s.plan != nil {local.release_owner(&s.owner_view)}
	s.plan = nil
	fpl.release(&s.handle)
	if s.current != nil {free(s.current)}
	if s.scratch != nil {free(s.scratch)}
	s^ = {}
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || (count > 0 && steps == 0) {return false}
	reset(s)
	count += 1
	steps = 0
	text := source_plan(a.items, a.conc)
	handle, d := fpl.compile(transmute([]u8)text, nil, context.allocator)
	if d.code != .None {return false}
	s.handle = handle
	owner_view, code := local.open_owner(&s.handle, {roles = {.Compute}, kinds = {.Data}, dynamic_items = true}, context.allocator)
	if code != .None {return false}
	s.owner_view = owner_view
	s.plan = local.owner_plan(&s.owner_view)
	s.current, s.scratch = new(rs.Workspace), new(rs.Workspace)
	s.identity = {run_id = RUN_ID, definition = {0 = 1}, policy = {0 = 2}}
	header := rs.Header{identity = s.identity, limit = u32(a.limit), deadline_ms = 1000, commands = true, dynamic_items = true}
	if !rs.create(s.current, s.plan, header) {return false}
	propose(s, {event = {op = .Reserve}}, sample(10))
	if s.current.active_n != 1 {return false}
	propose(s, {event = {op = .Dispatch, key = s.current.active[0].key}}, sample(10))
	s.cur = {items = a.items, conc = a.conc, limit = a.limit, owner = 1}
	s.status = "Created"
	observe(s)
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.current == nil {return false}
	steps += 1
	o := &s.cur
	switch a.op {
	case "reserve":
		propose(s, {event = {op = .Reserve}}, sample(10))
	case "dispatch":
		entry, live := entry_of(s, a.item)
		if !live {return false}
		propose(s, {event = {op = .Dispatch, key = entry.key}}, sample(10))
	case "source", "complete", "finish", "fail":
		entry, live := entry_of(s, a.item)
		if !live {return false}
		command := rs.Command{event = {op = .Complete, key = entry.key, outcome = .Success}}
		if a.op == "fail" {command.event.outcome = .Failed}
		// Only the data workers record a result or keep a report.
		if a.item >= 0 {
			command.payload = transmute([]u8)string("{}")
			if a.op == "fail" {command.payload = transmute([]u8)string(`{"status":"failed","op":"noko/json-compose","reason":"input"}`)}
		}
		propose(s, command, sample(10))
	case "cancel", "deadline":
		if o.owner != 1 {
			s.status = "Down"
		} else if a.op == "cancel" {
			propose(s, {event = {op = .Stop, reason = .Cancel}}, sample(10, true))
		} else {
			propose(s, {event = {op = .Poll}}, sample(2000))
		}
	case "crash":
		o.owner = 0
		s.status = "Env"
	case "recover":
		o.owner = 1
		propose(s, {event = {op = .Recover}}, sample(10, a.cancel))
	case:
		return false
	}
	was := o.cause
	observe(s)
	if was == 0 && o.cause != 0 {o.stopped = o.high}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	w, g := e.cur, s.cur
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "items", w.items, g.items) && ok
	ok = q.check_field(diffs, "conc", w.conc, g.conc) && ok
	ok = q.check_field(diffs, "limit", w.limit, g.limit) && ok
	ok = q.check_field(diffs, "n", w.n, g.n) && ok
	ok = q.check_field(diffs, "used", w.used, g.used) && ok
	ok = q.check_field(diffs, "next", w.next, g.next) && ok
	ok = q.check_field(diffs, "done", w.done, g.done) && ok
	ok = q.check_field(diffs, "live", w.live, g.live) && ok
	ok = q.check_field(diffs, "high", w.high, g.high) && ok
	ok = q.check_field(diffs, "rev", w.rev, g.rev) && ok
	ok = q.check_field(diffs, "cause", w.cause, g.cause) && ok
	ok = q.check_field(diffs, "joinReady", w.joinReady, g.joinReady) && ok
	ok = q.check_field(diffs, "joins", w.joins, g.joins) && ok
	ok = q.check_field(diffs, "first", w.first, g.first) && ok
	ok = q.check_field(diffs, "first_n", w.first_n, g.first_n) && ok
	ok = q.check_field(diffs, "owner", w.owner, g.owner) && ok
	ok = q.check_field(diffs, "stopped", w.stopped, g.stopped) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {reset(s)}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "runstate-dynamic-wave", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {
		fmt.eprintln("no trace was replayed")
		os.exit(1)
	}
}
