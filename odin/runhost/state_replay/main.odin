package main

// Replays state_step.qnt traces against production code: the compiled records
// plans, rs.create, rs.prepare, rs.can_repeat, rs.decide_priority,
// runhost.consume_start and runhost.matches_reply. It owns no transition rule.
// It only plays the environment (the worker thread, the store, a dead owner and
// the grant) and compares every state field after every step.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import runhost ".."
import fpl "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import rs "../../runstate"

RUN_ID :: u64(1)
STEP_SERIAL :: u32(2)

State_View :: struct {
	cls: u64,
	granted: bool,
	rev, phase, attempt, high, cause, owner, right, running, reply, result: u64,
	committed: bool,
	effects: u64,
	receipt: bool,
	evidence, was, stopped, accepted, accepts: u64,
}

Action :: struct {op: string, cls: u64, cancel, grant, lost: bool}

Expected :: struct {cur: State_View, status: string}

State :: struct {
	handle: fpl.Plan,
	owner_view: local.Owner,
	plan: ^fr.Plan,
	current, scratch: ^rs.Workspace,
	identity: rs.Identity,
	cur: State_View,
	status: string,
	right: runhost.Right,
	slot: runhost.Slot,
	envelope: runhost.Envelope,
	generation: u64,
}

count, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "cls", "cancel", "grant", "lost"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.cls = number(r, "cls") or_return
	v.cancel = flag(r, "cancel") or_return
	v.grant = flag(r, "grant") or_return
	v.lost = flag(r, "lost") or_return
	return v, nil
}

NUMBERS :: [?]string{"cls", "rev", "phase", "attempt", "high", "cause", "owner", "right", "running", "reply", "result",
	"effects", "evidence", "was", "stopped", "accepted", "accepts"}
FLAGS :: [?]string{"granted", "committed", "receipt"}

// The fields in the order of NUMBERS and FLAGS.
numbers :: proc(v: ^State_View) -> [len(NUMBERS)]^u64 {
	return {&v.cls, &v.rev, &v.phase, &v.attempt, &v.high, &v.cause, &v.owner, &v.right, &v.running, &v.reply, &v.result,
		&v.effects, &v.evidence, &v.was, &v.stopped, &v.accepted, &v.accepts}
}

flags :: proc(v: ^State_View) -> [len(FLAGS)]^bool {
	return {&v.granted, &v.committed, &v.receipt}
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"cls", "granted", "rev", "phase", "attempt", "high", "cause", "owner", "right", "running",
	                           "reply", "result", "committed", "effects", "receipt", "evidence", "was", "stopped",
	                           "accepted", "accepts"}) or_return
	number_names, flag_names := NUMBERS, FLAGS
	for field, i in numbers(&e.cur) {field^ = number(r, number_names[i]) or_return}
	for field, i in flags(&e.cur) {field^ = flag(r, flag_names[i]) or_return}
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

// One plan per class: a read, a receipt, a write and a declared write.
source :: proc(cls: u64) -> string {
	step := `"op":"noko/kv-get","config":{"key":"k"}`
	switch cls {
	case 1: step = `"op":"noko/routine-complete","config":{"routineId":"r","conditionMet":true}`
	case 2: step = `"op":"noko/kv-set","config":{"key":"k","value":1}`
	case 3: step = `"op":"noko/kv-set","config":{"key":"k","value":1},"repeatable":true`
	}
	return strings.concatenate({`{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"go"},{"id":"c","kind":"records","records":{`,
		step,
		`}}],"steps":[{"id":"s","nodeId":"s"},{"id":"c","nodeId":"c"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`}, context.temp_allocator)
}

sample :: proc(now: u64, cancel := false) -> rs.Sample {
	return {now_ms = now, cancel = cancel}
}

// One production transition. Only a prepared record is applied.
propose :: proc(s: ^State, command: rs.Command, at: rs.Sample) -> bool {
	d := rs.prepare(s.current, s.plan, s.identity, s.current.revision, at, command, s.scratch)
	switch d.status {
	case .Prepared:
		s.current, s.scratch = s.scratch, s.current
		s.status = "Prepared"
		return true
	case .Frozen: s.status = "Frozen"
	case .Idle: s.status = "Idle"
	case .Stale: s.status = "Stale"
	case .Invalid: s.status = "Invalid"
	case .Rejected_Identity: s.status = "Rejected_Identity"
	case .Rejected_Revision: s.status = "Rejected_Revision"
	}
	return false
}

step_entry :: proc(s: ^State) -> (rs.Active, bool) {
	for e in rs.active_view(s.current) {
		if e.key.ticket.serial == STEP_SERIAL {return e, true}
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
	o.phase, o.attempt, o.evidence = 0, 0, 0
	if entry, live := step_entry(s); live {
		o.phase = 1 if entry.phase == .Reserved else 2
		o.attempt = entry.key.attempt
	} else if r, present := rs.receipt(w, {run_id = RUN_ID, serial = STEP_SERIAL, step = 1}); present {
		o.phase = 3
		o.attempt = r.attempt
		o.evidence = 1 if r.disposition == .Failure && r.output.size > 0 else 0
	}
	o.right = s.right.key.attempt if s.right.present && !s.right.spent else 0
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
	text := source(a.cls)
	handle, d := fpl.compile(transmute([]u8)text, nil, context.allocator)
	if d.code != .None {return false}
	s.handle = handle
	owner_view, code := local.open_owner(&s.handle, {roles = {.Compute}, kinds = {.Records}}, context.allocator)
	if code != .None {return false}
	s.owner_view = owner_view
	s.plan = local.owner_plan(&s.owner_view)
	s.current, s.scratch = new(rs.Workspace), new(rs.Workspace)
	s.identity = {run_id = RUN_ID, definition = {0 = 1}, policy = {0 = 2}}
	header := rs.Header{identity = s.identity, limit = 8, deadline_ms = 1000, commands = true}
	if !rs.create(s.current, s.plan, header) {return false}
	// The literal step before.
	if !propose(s, {event = {op = .Reserve}}, sample(10)) {return false}
	key := rs.active_view(s.current)[0].key
	if !propose(s, {event = {op = .Dispatch, key = key}}, sample(10)) ||
	   !propose(s, {event = {op = .Complete, key = key, outcome = .Success}}, sample(10)) {return false}
	s.cur = {cls = a.cls, granted = true, owner = 1}
	s.status = "Created"
	observe(s)
	return true
}

// The worker returns with its report.
ended :: proc(s: ^State, result: u64) {
	s.cur.running, s.cur.result, s.cur.committed = 0, result, false
	s.status = "Env"
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.current == nil {return false}
	steps += 1
	was := s.cur.phase
	o := &s.cur
	switch a.op {
	case "reserve":
		propose(s, {event = {op = .Reserve}}, sample(10))
	case "dispatch":
		entry, live := step_entry(s)
		if !live {return false}
		if propose(s, {event = {op = .Dispatch, key = entry.key}}, sample(10)) {
			now_entry, _ := step_entry(s)
			s.generation += 1
			s.right = {key = entry.key, owner_token = 1, slot_generation = s.generation,
				dispatch_revision = now_entry.dispatch_revision, present = true}
		}
	case "start":
		entry, live := step_entry(s)
		term, _ := rs.terminal_view(s.current)
		right := s.right
		observed := runhost.Start_Observation{live_key = entry.key if live else right.key, has_live = live || term.cause != .None,
			dispatch_revision = entry.dispatch_revision if live else right.dispatch_revision, owner_ok = true,
			has_authority = true, clock_ok = true, remaining_ok = true, terminal = term.cause != .None}
		if !runhost.consume_start(&s.right, observed) {
			s.status = "Refused"
		} else {
			attempt := s.right.key.attempt
			o.running, o.reply, o.result, o.committed = attempt, attempt, 0, false
			s.slot = {generation = s.right.slot_generation, owner_token = 1, right = s.right, reply_outstanding = true, in_use = true}
			s.envelope = {slot_generation = s.right.slot_generation, owner_token = 1, key = s.right.key,
				dispatch_revision = s.right.dispatch_revision}
			s.status = "Env"
		}
	case "commit":
		if o.cls >= 2 || (o.cls == 1 && !o.receipt) {o.effects += 1}
		if o.cls == 1 {o.receipt = true}
		o.committed = true
		s.status = "Env"
	case "refuse":
		ended(s, 2)
	case "lose":
		ended(s, 4)
	case "finish":
		ended(s, 1 if o.committed else 3)
	case "complete":
		if !runhost.matches_reply(s.slot, rs.active_view(s.current), s.envelope) {
			s.status = "Stale"
		} else {
			command := rs.Command{event = {op = .Complete, key = s.envelope.key, outcome = .Success}}
			switch o.result {
			case 2:
				command.event.outcome = .Failed
				command.payload = transmute([]u8)string(`{"status":"failed","op":"noko/kv-set","reason":"conflict"}`)
			case 4:
				command.event.outcome = .Lost
			case:
				command.payload = transmute([]u8)string("{}")
			}
			if propose(s, command, sample(10)) {
				o.accepted = s.envelope.key.attempt
				o.accepts += 1
			}
		}
		s.slot = {}
		o.reply, o.result = 0, 0
	case "cancel", "deadline":
		if o.owner != 1 {
			s.status = "Down"
		} else {
			command := rs.Command{event = {op = .Stop, reason = .Cancel}}
			at := sample(10, true)
			if a.op == "deadline" {
				command = {event = {op = .Poll}}
				at = sample(2000)
			}
			if propose(s, command, at) {o.stopped = s.current.highest_attempt}
		}
	case "crash":
		o.owner, o.reply, o.running, o.result, o.committed = 0, 0, 0, 0, false
		s.right, s.slot = {}, {}
		s.status = "Env"
	case "recover":
		term, _ := rs.terminal_view(s.current)
		// The grant gate of the reopen path: without the grant only a decision
		// that needs no launch may be committed (runhost.safety_only).
		safety := rs.decide_priority(s.current.header, s.current.last_ms, rs.active_view(s.current), sample(10, a.cancel),
			false, !rs.can_repeat(s.current, s.plan)).priority != .Proceed
		if term.cause == .None && !a.grant && !safety {
			o.granted = false
			s.status = "Denied"
		} else {
			o.owner, o.result, o.granted = 1, 0, a.grant
			if propose(s, {event = {op = .Recover}}, sample(10, a.cancel)) {
				after, _ := rs.terminal_view(s.current)
				if after.cause == .Cancelled {o.stopped = s.current.highest_attempt}
			}
		}
	case:
		return false
	}
	observe(s)
	o.was = was
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	want, got := e.cur, s.cur
	ok := q.check_field(diffs, "status", e.status, s.status)
	number_names, flag_names := NUMBERS, FLAGS
	w, g := numbers(&want), numbers(&got)
	for name, i in number_names {ok = q.check_field(diffs, name, w[i]^, g[i]^) && ok}
	wf, gf := flags(&want), flags(&got)
	for name, i in flag_names {ok = q.check_field(diffs, name, wf[i]^, gf[i]^) && ok}
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {reset(s)}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "runhost-state-step", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {
		fmt.eprintln("no trace was replayed")
		os.exit(1)
	}
}
