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
MAX_ISSUED :: 8 // the model issues at most limit = 8 tickets

Ticket_View :: struct {present: bool, phase, attempt, serial: u64}

State_View :: struct {
	items, n: i64,
	conc, limit, used, next, high, rev, cause, joins, owner, stopped: u64,
	done: [SLOTS]bool,
	joinReady: bool,
	live: [SLOTS]Ticket_View,
	first: [MAX_ISSUED]i64,
	first_n: int,
	dep, graph: u64,
	retry: bool,
	retried, failed, skipped, cancelled: [4]bool,
	failure_tickets, uncertain: [MAX_ISSUED]bool,
	launches, deliveries: Mixed_Trace_Rows,
}

Action :: struct {op: string, item, items: i64, cancel, retry: bool, conc, limit, dep, graph: u64}

Expected :: struct {cur: State_View, status: string}

State :: struct {
	handle: fpl.Plan,
	owner_view: local.Owner,
	plan: ^fc.Plan,
	current, scratch: ^rs.Workspace,
	identity: rs.Identity,
	cur: State_View,
	status: string,
	history: [64]Replay_Record,
	record_count: int,
}

Replay_Record :: struct {
	record: rs.Record,
	payload: string, // the action uses only constant storage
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
	q.require_exact_fields(r, {"op", "item", "cancel", "items", "conc", "limit", "dep", "retry", "graph"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.item = signed(r, "item") or_return
	v.cancel = flag(r, "cancel") or_return
	v.items = signed(r, "items") or_return
	v.conc = number(r, "conc") or_return
	v.limit = number(r, "limit") or_return
	v.dep = number(r, "dep") or_return
	v.graph = number(r, "graph") or_return
	v.retry = flag(r, "retry") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	fields := [?]string{"items", "conc", "limit", "n", "used", "next", "done", "live", "high", "rev", "cause",
	                   "joinReady", "joins", "first", "owner", "stopped", "dep", "retry", "retried", "failed", "skipped",
	                   "cancelled", "failureTickets", "uncertain", "graph", "launches", "deliveries"}
	mode := number(r,"dep") or_return
	// The earlier readiness regression predates mixed mode and keeps its
	// original schema. Every mixed trace must model its launches and deliveries.
	if len(r) == len(fields)-2 && mode != 4 {
		q.require_exact_fields(r,fields[:len(fields)-2]) or_return
	} else {
		q.require_exact_fields(r,fields[:]) or_return
		e.cur.launches = decode_mixed_rows(r,"launches") or_return
		e.cur.deliveries = decode_mixed_rows(r,"deliveries") or_return
	}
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
	c.dep = number(r, "dep") or_return
	c.graph = number(r, "graph") or_return
	c.retry = flag(r, "retry") or_return
	for field, target in ([4]string{"retried", "failed", "skipped", "cancelled"}) {
		out := ([4]^[4]bool{&c.retried, &c.failed, &c.skipped, &c.cancelled})[target]
		decode_set(r, field, out[:], 0) or_return
	}
	decode_set(r, "failureTickets", c.failure_tickets[:], 1) or_return
	decode_set(r, "uncertain", c.uncertain[:], 1) or_return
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

decode_set :: proc(r: q.Record, field: string, out: []bool, base: int) -> q.Decode_Error {
	values := q.expect_set(q.field_value(r, field)) or_return
	for value in values {
		index := q.expect_int(value, int) or_return
		if index < base || index >= base + len(out) {return bad(field)}
		out[index-base] = true
	}
	return nil
}

dependency_source :: proc(a: Action) -> string {
	PREFIX :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"`
	LINEAR :: `[{\"id\":\"d\",\"deps\":[\"b\"]},{\"id\":\"b\",\"deps\":[\"a\"]},{\"id\":\"c\",\"deps\":[]},{\"id\":\"a\",\"deps\":[]}]`
	DIAMOND :: `[{\"id\":\"d\",\"deps\":[\"b\",\"c\"]},{\"id\":\"b\",\"deps\":[\"a\"]},{\"id\":\"c\",\"deps\":[\"a\"]},{\"id\":\"a\",\"deps\":[]}]`
	SUFFIX :: `"},{"id":"w","kind":"command","command":{"argv":["/usr/bin/true"],"output":"stdout","repeatable":true}},{"id":"j","kind":"pass"}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"},{"id":"j","nodeId":"j"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"itemsFrom":"","dependencies":{"branchIdFrom":"/id","dependsOnFrom":"/deps"},"writeOwnership":{"mode":"shared-workspace"}`
	policies := [3]string{"fail-fast", "collect-all", "collect-partial"}
	policy := policies[a.dep-1]
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, PREFIX)
	strings.write_string(&b, DIAMOND if a.graph == 1 else LINEAR)
	strings.write_string(&b, SUFFIX)
	strings.write_string(&b, `,"concurrency":`)
	strings.write_u64(&b, a.conc)
	strings.write_string(&b, `,"failurePolicy":"`)
	strings.write_string(&b, policy)
	strings.write_string(&b, `","retryFailed":`)
	strings.write_string(&b, "true" if a.retry else "false")
	strings.write_string(&b, `}}}]}`)
	return strings.to_string(b)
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
		if s.cur.dep > 0 && s.record_count < len(s.history) {
			s.history[s.record_count] = {d.record, string(command.payload)}
			s.record_count += 1
		}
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
item_of :: proc(t: fc.Ticket, mixed: bool) -> int {
	if t.wave != 0 {return int(t.item)}
	return SOURCE if t.step == (1 if mixed else 0) else JOIN
}

entry_of :: proc(s: ^State, item: i64) -> (rs.Active, bool) {
	for e in rs.active_view(s.current) {
		if i64(item_of(e.key.ticket, s.cur.dep == 4)) == item {return e, true}
	}
	return {}, false
}

// Reads every production field back into the model's vocabulary.
observe :: proc(s: ^State) {
	w := s.current
	o := &s.cur
	mixed := s.plan.n_steps == 5 && s.plan.steps[1].mixed.present
	o.dep = 4 if mixed else u64(s.plan.steps[0].failure_policy) + 1 if s.plan.steps[0].dependencies else 0
	o.retry = mixed || s.plan.steps[0].retry_failed
	o.rev = w.revision
	o.high = w.highest_attempt
	term, _ := rs.terminal_view(w)
	o.cause = u64(term.cause)
	o.used = u64(w.scheduler.used)
	o.next = u64(w.scheduler.wave.next)
	o.joins = u64(w.scheduler.joins)
	o.joinReady = w.scheduler.has_ready && w.scheduler.ready == (4 if mixed else 2)
	source := w.receipts[1 if mixed else 0]
	o.n = i64(w.scheduler.wave.n) if source.disposition == .Success else -1
	if o.dep > 0 {
		o.failed, o.skipped, o.cancelled, o.retried, o.failure_tickets, o.uncertain = {}, {}, {}, {}, {}, {}
		for i in 0 ..< 4 {
			if branch, found := rs.branch_outcome(w, source.ticket, u32(i)); found {
				o.failed[i] = branch.status == .Failed
				o.skipped[i] = branch.status == .Skipped
				o.cancelled[i] = branch.status == .Cancelled
				o.retried[i] = fc.dependency_rows(&w.scheduler, source.ticket.serial)[i].retried
			}
		}
		for key in term.uncertain[:term.uncertain_count] {o.uncertain[key.ticket.serial-1] = true}
	}
	o.live, o.done, o.first, o.first_n = {}, {}, {}, 0
	for e in rs.active_view(w) {
		slot := item_of(e.key.ticket, s.cur.dep == 4) - JOIN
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
		if o.dep > 0 && receipt.disposition == .Failure {o.failure_tickets[serial-1] = true}
		if receipt.disposition == .Success && int(t.item) - JOIN < SLOTS {o.done[int(t.item) - JOIN] = true}
		if o.first_n < MAX_ISSUED {
			o.first[o.first_n] = i64(t.item)
			o.first_n += 1
		}
	}
	if o.dep > 0 {o.next = u64(o.first_n)}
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
	if a.dep > 4 || a.graph > 1 {return false}
	s.cur = {items = a.items, conc = a.conc, limit = a.limit, owner = 1, dep = a.dep, retry = a.retry, graph = a.graph}
	text := mixed_source() if a.dep == 4 else dependency_source(a) if a.dep > 0 else source_plan(a.items, a.conc)
	handle, d := fpl.compile(transmute([]u8)text, nil, context.allocator)
	if d.code != .None {
		fmt.eprintf("replay plan compilation failed: %v at byte %d\n", d.code, d.at.offset)
		return false
	}
	s.handle = handle
	owner_view, code := local.open_owner(&s.handle, {roles = {.Compute}, kinds = {.Data, .Workflow} if a.dep == 4 else {.Data}, dynamic_items = true, command = a.dep > 0}, context.allocator)
	if code != .None {
		fmt.eprintf("replay plan admission failed: %v\n", code)
		return false
	}
	s.owner_view = owner_view
	s.plan = local.owner_plan(&s.owner_view)
	s.current, _ = new(rs.Workspace)
	if s.current == nil {return false}
	s.scratch, _ = new(rs.Workspace)
	if s.scratch == nil {return false}
	s.identity = {run_id = RUN_ID, definition = {0 = 1}, policy = {0 = 2}}
	header := rs.Header{identity = s.identity, limit = u32(a.limit), deadline_ms = 1000, commands = true, dynamic_items = true}
	if !rs.create(s.current, s.plan, header) {return false}
	propose(s, {event = {op = .Reserve}}, sample(10))
	if s.current.active_n != 1 {return false}
	propose(s, {event = {op = .Dispatch, key = s.current.active[0].key}}, sample(10))
	if a.dep == 4 {
		if !mixed_admission() {return false}
		key := s.current.active[0].key
		propose(s, {event = {op = .Complete, key = key, outcome = .Success}}, sample(10))
		propose(s, {event = {op = .Reserve}}, sample(10))
		if s.current.active_n != 1 {return false}
		propose(s, {event = {op = .Dispatch, key = s.current.active[0].key}}, sample(10))
	}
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
		if o.dep > 0 && o.dep != 4 && a.item >= 0 {
			ids := [4]string{"d", "b", "c", "a"}
			if a.item >= len(ids) {return false}
			command.payload = transmute([]u8)ids[a.item]
			if a.op == "fail" {command.payload = transmute([]u8)string(`{"status":"exited","code":7,"stdoutBytes":0,"stdoutTruncated":false,"stdoutReplaced":false,"stdout":""}`)}
		}
		if o.dep == 4 {
			if a.op == "source" {command.payload = transmute([]u8)string(MIXED_BATCH)}
			if a.op == "finish" {command.payload = transmute([]u8)string(MIXED_GATHER)}
			if a.item >= 0 {
				command.payload = transmute([]u8)mixed_output(a.item)
				if a.op == "fail" {command.payload = transmute([]u8)string(MIXED_FAIL)}
			}
		}
		propose(s, command, sample(10))
	case "grant":
		if o.dep != 4 || a.item < 0 || a.item > 4 {return false}
		s.status = mixed_grant_status(a.item)
	case "foreign", "lost":
		if o.dep != 4 || a.item < 0 || a.item >= 2 {return false}
		active, found := entry_of(s,a.item)
		if !found {return false}
		outcome := rs.Outcome.Lost if a.op == "lost" else .Success
		payload := transmute([]u8)mixed_output(1-a.item) if a.op == "foreign" else nil
		propose(s,{event = {op = .Complete,key = active.key,outcome = outcome},payload = payload},sample(10))
	case "duplicate", "swapped":
		if o.dep != 4 || a.item < 0 || a.item >= 2 {return false}
		key: rs.Key
		if a.op == "duplicate" {key = s.current.mixed.accepted[a.item].key}
		else {
			active, found := entry_of(s,a.item)
			if !found {return false}
			key = active.key
			key.ticket.step = 3 if a.item == 0 else 2
		}
		propose(s,{event = {op = .Complete,key = key,outcome = .Success},
			payload = transmute([]u8)mixed_output(a.item)},sample(10))
	case "stale", "orphan":
		key := rs.Key{s.identity, fc.Ticket{run_id = RUN_ID, serial = s.current.scheduler.used+1, step = 1, wave = 1}, s.current.highest_attempt+1}
		if a.op == "stale" {
			if a.item < 1 || a.item > MAX_ISSUED {return false}
			old := s.current.receipts[a.item-1]
			key = {s.identity, old.ticket, old.attempt}
		}
		propose(s, {event = {op = .Complete, key = key, outcome = .Success}, payload = transmute([]u8)string("late")}, sample(10))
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
		if o.dep > 0 {
			header := s.current.header
			if !rs.create(s.current, s.plan, header) {return false}
			for row in s.history[:s.record_count] {
				if !rs.apply_record(s.current, s.plan, row.record, transmute([]u8)row.payload, s.scratch) {return false}
				s.current, s.scratch = s.scratch, s.current
			}
		}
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

model_parent :: proc "contextless" (graph: u64, item, parent: int) -> bool {
	return (item == 0 && (parent == 1 || (graph == 1 && parent == 2))) ||
		((item == 1 || (graph == 1 && item == 2)) && parent == 3)
}

// Expected join bytes are derived from the model's accepted and lost indices.
expected_join :: proc(w: State_View) -> string {
	ids := [4]string{"d", "b", "c", "a"}
	losses := false
	for i in 0 ..< 4 {losses = losses || w.failed[i] || w.skipped[i]}
	b := strings.builder_make(context.temp_allocator)
	if losses {strings.write_string(&b, `{"branches":[`)}
	else {strings.write_byte(&b, '[')}
	comma := false
	for id, i in ids {
		if !w.done[i - JOIN] {continue}
		if comma {strings.write_byte(&b, ',')}
		comma = true
		if losses {
			strings.write_byte(&b, '{')
			fmt.sbprintf(&b, `"index":%d,"branchId":"%s","result":"%s"`, i, id, id)
			strings.write_byte(&b, '}')
		} else {
			fmt.sbprintf(&b, `"%s"`, id)
		}
	}
	strings.write_byte(&b, ']')
	if losses {
		strings.write_string(&b, `,"failedBranches":[`)
		comma = false
		for id, i in ids {
			if !w.failed[i] && !w.skipped[i] {continue}
			if comma {strings.write_byte(&b, ',')}
			comma = true
			status := "skipped" if w.skipped[i] else "failed"
			strings.write_byte(&b, '{')
			fmt.sbprintf(&b, `"index":%d,"branchId":"%s","status":"%s","blockedBy":[`, i, id, status)
			comma_parent := false
			for parent_id, j in ids {
				if !w.skipped[i] || !model_parent(w.graph, i, j) || !(w.failed[j] || w.skipped[j]) {continue}
				if comma_parent {strings.write_byte(&b, ',')}
				fmt.sbprintf(&b, `"%s"`, parent_id)
				comma_parent = true
			}
			strings.write_string(&b, "]}")
		}
		strings.write_string(&b, "]}")
	}
	return strings.to_string(b)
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
	ok = q.check_field(diffs, "dep", w.dep, g.dep) && ok
	ok = q.check_field(diffs, "graph", w.graph, g.graph) && ok
	if g.dep > 0 && g.n == 4 {
		rows := fc.dependency_rows(&s.current.scheduler, 1)
		ids := [4]string{"d", "b", "c", "a"}
		source := s.current.receipts[0].ticket
		ok = q.check_field(diffs, "dependency count", len(ids), len(rows)) && ok
		for &row, i in rows[:min(len(rows), len(ids))] {
			outcome, found := rs.branch_outcome(s.current, source, u32(i))
			ok = q.check_field(diffs, "branch ID", ids[i], outcome.branch_id) && found && ok
			blocked := 0
			for id, j in ids {
				parent := model_parent(w.graph, i, j)
				ok = q.check_field(diffs, "parent", parent, fc.branch_has(row.parents, u32(j))) && ok
				if w.skipped[i] && parent && (w.failed[j] || w.skipped[j]) {
					ok = q.check_field(diffs, "blockedBy", id, outcome.blocked_by[blocked]) && ok
					blocked += 1
				}
			}
			ok = q.check_field(diffs, "blockedBy count", blocked, outcome.blocked_count) && ok
		}
	}
	ok = q.check_field(diffs, "retry", w.retry, g.retry) && ok
	ok = q.check_field(diffs, "retried", w.retried, g.retried) && ok
	ok = q.check_field(diffs, "failed", w.failed, g.failed) && ok
	ok = q.check_field(diffs, "skipped", w.skipped, g.skipped) && ok
	ok = q.check_field(diffs, "cancelled", w.cancelled, g.cancelled) && ok
	ok = q.check_field(diffs, "failureTickets", w.failure_tickets, g.failure_tickets) && ok
	ok = q.check_field(diffs, "uncertain", w.uncertain, g.uncertain) && ok
	if w.dep == 4 {
		ok = compare_mixed(s,w,diffs) && ok
	} else if w.dep > 0 && w.joins == 1 && w.cause <= 1 {
		ok = q.check_field(diffs, "orderedJoin", expected_join(w), string(rs.input_view(s.current))) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {reset(s)}

replay_regression :: proc(driver: q.Driver(State, Expected, Action), name, source: string) -> bool {
	trace: q.Trace
	if error := q.parse_trace(&trace, transmute([]u8)source, context.allocator); error != nil {
		fmt.eprintln(q.error_string(error))
		return false
	}
	defer q.destroy_trace(&trace)
	failure: q.Failure
	defer q.destroy_failure(&failure)
	if !q.replay_trace(driver, &trace, name, &failure) {
		q.print_failure(failure, os.args[0])
		return false
	}
	return true
}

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
	if !replay_regression(driver,"tests/dynamic_fanout/dependency-ready.itf.json",
		#load("../../../tests/dynamic_fanout/dependency-ready.itf.json",string)) {os.exit(1)}
	if !replay_regression(driver,"tests/dynamic_fanout/mixed-route.itf.json",
		#load("../../../tests/dynamic_fanout/mixed-route.itf.json",string)) {os.exit(1)}
}
