package main

// Replays container_step.qnt traces against production code: the compiled plan,
// rs.create, rs.prepare, rs.can_repeat, rs.decide_priority,
// runhost.consume_start, runhost.matches_reply, containerrun.needs_removal and
// containerrun.settle. It owns no transition rule of its own. It only plays the
// environment (the engine, the worker thread, a dead owner and the grant) and
// compares every state field after every step.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import runhost ".."
import cr "../../commandrun"
import crun "../../containerrun"
import fpl "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import rs "../../runstate"

RUN_ID :: u64(1)
STEP_SERIAL :: u32(2)

State_View :: struct {
	repeatable, granted, leftover: bool,
	rev, phase, attempt, high, cause, owner, right, client, box, boxes, ending, reply, result, outcome, stopped, starts: u64,
}

Action :: struct {op: string, ok, cancel, grant, swept, confirmed, repeatable: bool}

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
	q.require_exact_fields(r, {"op", "ok", "cancel", "grant", "swept", "confirmed", "repeatable"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.ok = flag(r, "ok") or_return
	v.cancel = flag(r, "cancel") or_return
	v.grant = flag(r, "grant") or_return
	v.swept = flag(r, "swept") or_return
	v.confirmed = flag(r, "confirmed") or_return
	v.repeatable = flag(r, "repeatable") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"repeatable", "granted", "rev", "phase", "attempt", "high", "cause", "owner", "right", "client", "box", "boxes", "ending", "reply", "result", "outcome", "leftover", "stopped", "starts"}) or_return
	e.cur.repeatable = flag(r, "repeatable") or_return
	e.cur.granted = flag(r, "granted") or_return
	e.cur.rev = number(r, "rev") or_return
	e.cur.phase = number(r, "phase") or_return
	e.cur.attempt = number(r, "attempt") or_return
	e.cur.high = number(r, "high") or_return
	e.cur.cause = number(r, "cause") or_return
	e.cur.owner = number(r, "owner") or_return
	e.cur.right = number(r, "right") or_return
	e.cur.client = number(r, "client") or_return
	e.cur.box = number(r, "box") or_return
	e.cur.boxes = number(r, "boxes") or_return
	e.cur.ending = number(r, "ending") or_return
	e.cur.reply = number(r, "reply") or_return
	e.cur.result = number(r, "result") or_return
	e.cur.outcome = number(r, "outcome") or_return
	e.cur.leftover = flag(r, "leftover") or_return
	e.cur.stopped = number(r, "stopped") or_return
	e.cur.starts = number(r, "starts") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

source :: proc(repeatable: bool) -> string {
	if repeatable {
		return `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"go"},{"id":"c","kind":"container","container":{"command":["cat"],"output":"stdout","repeatable":true}}],"steps":[{"id":"s","nodeId":"s"},{"id":"c","nodeId":"c"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`
	}
	return `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"go"},{"id":"c","kind":"container","container":{"command":["cat"],"output":"stdout"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"c","nodeId":"c"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`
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
	o.phase, o.attempt = 0, 0
	if entry, live := step_entry(s); live {
		o.phase = 1 if entry.phase == .Reserved else 2
		o.attempt = entry.key.attempt
	} else if r, present := rs.receipt(w, {run_id = RUN_ID, serial = STEP_SERIAL, step = 1}); present {
		o.phase = 3
		o.attempt = r.attempt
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
	text := source(a.repeatable)
	handle, d := fpl.compile(transmute([]u8)text, nil, context.allocator)
	if d.code != .None {return false}
	s.handle = handle
	owner_view, code := local.open_owner(&s.handle, {roles = {.Compute}, kinds = {.Container}}, context.allocator)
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
	s.cur = {repeatable = a.repeatable, granted = true, owner = 1}
	s.status = "Created"
	observe(s)
	return true
}

// The runner's answer that the model's reason for a removal stands for.
runner_answer :: proc(ending: u64) -> (cr.Run_Status, cr.End) {
	switch ending {
	case 1: return .Ended, {kind = .Exited, code = 125}
	case 2: return .Ended, {kind = .Timed_Out, timeout_ms = 5}
	}
	return .Cancelled, {}
}

// What a living client owes when a stop reaches the worker.
stop_client :: proc(o: ^State_View) {
	if o.client != 0 {o.client, o.ending = 0, 3}
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.current == nil {return false}
	steps += 1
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
			has_authority = o.granted, clock_ok = true, remaining_ok = true, terminal = term.cause != .None}
		if !runhost.consume_start(&s.right, observed) {
			s.status = "Refused"
		} else {
			attempt := s.right.key.attempt
			o.client, o.reply, o.result, o.outcome = attempt, attempt, 0, 0
			o.starts += 1
			s.slot = {generation = s.right.slot_generation, owner_token = 1, right = s.right, reply_outstanding = true, in_use = true}
			s.envelope = {slot_generation = s.right.slot_generation, owner_token = 1, key = s.right.key,
				dispatch_revision = s.right.dispatch_revision}
			s.status = "Env"
		}
	case "create":
		if o.box != 0 {
			s.status = "Refused"
		} else {
			o.box = o.client
			o.boxes = max(o.boxes, 1)
			s.status = "Env"
		}
	case "exit":
		end := cr.End{kind = .Exited, code = 0 if a.ok else 1}
		if crun.needs_removal(.Ended, end) {return false}
		o.box, o.client = 0, 0
		o.outcome = u64(crun.settle(.Ended, end, false)) + 1
		o.result = 1 if a.ok else 2
		s.status = "Env"
	case "clientDies":
		o.client, o.ending = 0, 1
		s.status = "Env"
	case "timeout":
		o.client, o.ending = 0, 2
		s.status = "Env"
	case "remove":
		status, end := runner_answer(o.ending)
		if !crun.needs_removal(status, end) {return false}
		settled := crun.settle(status, end, a.confirmed)
		if a.confirmed {o.box = 0} else {o.leftover = true}
		o.outcome = u64(settled) + 1
		switch settled {
		case .Stopped: o.result = 3
		case .Engine_Failed, .Timed_Out: o.result = 2
		case .Lost: o.result = 4
		case .Result, .Not_Launched: return false
		}
		o.ending = 0
		s.status = "Env"
	case "complete":
		if !runhost.matches_reply(s.slot, rs.active_view(s.current), s.envelope) {
			s.status = "Stale"
		} else {
			command := rs.Command{event = {op = .Complete, key = s.envelope.key, outcome = .Lost}}
			switch o.result {
			case 1:
				command.event.outcome = .Success
				command.payload = transmute([]u8)string("out")
			case 2:
				command.event.outcome = .Failed
				command.payload = transmute([]u8)string(crun.ENGINE_FAILED)
			}
			propose(s, command, sample(10))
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
			if propose(s, command, at) {
				o.stopped = s.current.highest_attempt
				stop_client(o)
			}
		}
	case "crash":
		term, _ := rs.terminal_view(s.current)
		if o.box != 0 && term.cause != .None {o.leftover = true}
		o.owner, o.reply, o.client, o.ending, o.result = 0, 0, 0, 0, 0
		s.right, s.slot = {}, {}
		s.status = "Env"
	case "boxEnds":
		o.box = 0
		s.status = "Env"
	case "recover":
		term, _ := rs.terminal_view(s.current)
		entry, live := step_entry(s)
		dispatched := live && entry.phase == .Dispatched
		// The gate of the reopen path: without the grant only a decision that
		// needs no launch may be committed (runhost.safety_only).
		safety := rs.decide_priority(s.current.header, s.current.last_ms, rs.active_view(s.current), sample(10, a.cancel),
			false, !rs.can_repeat(s.current, s.plan)).priority != .Proceed
		switch {
		case term.cause != .None:
			o.owner, o.result, o.granted = 1, 0, a.grant
			propose(s, {event = {op = .Recover}}, sample(10, a.cancel))
		case !a.grant && !safety:
			o.granted = false
			s.status = "Denied"
		case a.grant && dispatched && !a.swept:
			s.status = "Unswept"
		case:
			o.owner, o.result, o.granted = 1, 0, a.grant
			if a.grant && dispatched {o.box = 0}
			if propose(s, {event = {op = .Recover}}, sample(10, a.cancel)) {
				after, _ := rs.terminal_view(s.current)
				if after.cause == .Cancelled {o.stopped = s.current.highest_attempt}
			}
		}
	case:
		return false
	}
	observe(s)
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	w, g := e.cur, s.cur
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "repeatable", w.repeatable, g.repeatable) && ok
	ok = q.check_field(diffs, "granted", w.granted, g.granted) && ok
	ok = q.check_field(diffs, "rev", w.rev, g.rev) && ok
	ok = q.check_field(diffs, "phase", w.phase, g.phase) && ok
	ok = q.check_field(diffs, "attempt", w.attempt, g.attempt) && ok
	ok = q.check_field(diffs, "high", w.high, g.high) && ok
	ok = q.check_field(diffs, "cause", w.cause, g.cause) && ok
	ok = q.check_field(diffs, "owner", w.owner, g.owner) && ok
	ok = q.check_field(diffs, "right", w.right, g.right) && ok
	ok = q.check_field(diffs, "client", w.client, g.client) && ok
	ok = q.check_field(diffs, "box", w.box, g.box) && ok
	ok = q.check_field(diffs, "boxes", w.boxes, g.boxes) && ok
	ok = q.check_field(diffs, "ending", w.ending, g.ending) && ok
	ok = q.check_field(diffs, "reply", w.reply, g.reply) && ok
	ok = q.check_field(diffs, "result", w.result, g.result) && ok
	ok = q.check_field(diffs, "outcome", w.outcome, g.outcome) && ok
	ok = q.check_field(diffs, "leftover", w.leftover, g.leftover) && ok
	ok = q.check_field(diffs, "stopped", w.stopped, g.stopped) && ok
	ok = q.check_field(diffs, "starts", w.starts, g.starts) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {reset(s)}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "runhost-container-step", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {
		fmt.eprintln("no trace was replayed")
		os.exit(1)
	}
}
