package main

// Replays plugin_step.qnt traces against production code: the compiled plan,
// rs.create, rs.prepare, rs.can_repeat, runhost.consume_start,
// runhost.matches_reply, stepgrant.seal and pluginrun.verdict. It
// owns no transition rule. It only plays the environment (the guard, the
// program, a dead owner, a changed store) and compares every state field after
// every step.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import runhost ".."
import sg "../../stepgrant"
import fpl "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import pr "../../pluginrun"
import rs "../../runstate"

RUN_ID :: u64(1)
PLUGIN_SERIAL :: u32(2)
ATTEMPTS :: 8

State_View :: struct {
	repeatable, told, drift: bool,
	rev, phase, attempt, high, cause, owner, right, reply, result, evidence, was, stopped, accepted, accepts, guard, program, ran: u64,
	starts: [ATTEMPTS]u64,
}

Action :: struct {op: string, ok, cancel, grant, repeatable: bool}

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
	sealed: [32]u8, // the grant fingerprint of the run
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
	q.require_exact_fields(r, {"op", "ok", "cancel", "grant", "repeatable"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.ok = flag(r, "ok") or_return
	v.cancel = flag(r, "cancel") or_return
	v.grant = flag(r, "grant") or_return
	v.repeatable = flag(r, "repeatable") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"repeatable", "rev", "phase", "attempt", "high", "cause", "owner", "right", "reply",
	                           "result", "evidence", "was", "stopped", "accepted", "accepts", "guard", "program",
	                           "told", "drift", "ran", "starts"}) or_return
	e.cur.repeatable = flag(r, "repeatable") or_return
	e.cur.told = flag(r, "told") or_return
	e.cur.drift = flag(r, "drift") or_return
	e.cur.rev = number(r, "rev") or_return
	e.cur.phase = number(r, "phase") or_return
	e.cur.attempt = number(r, "attempt") or_return
	e.cur.high = number(r, "high") or_return
	e.cur.cause = number(r, "cause") or_return
	e.cur.owner = number(r, "owner") or_return
	e.cur.right = number(r, "right") or_return
	e.cur.reply = number(r, "reply") or_return
	e.cur.result = number(r, "result") or_return
	e.cur.evidence = number(r, "evidence") or_return
	e.cur.was = number(r, "was") or_return
	e.cur.stopped = number(r, "stopped") or_return
	e.cur.accepted = number(r, "accepted") or_return
	e.cur.accepts = number(r, "accepts") or_return
	e.cur.guard = number(r, "guard") or_return
	e.cur.program = number(r, "program") or_return
	e.cur.ran = number(r, "ran") or_return
	starts := q.expect_list(q.field_value(r, "starts")) or_return
	if len(starts) != ATTEMPTS {return {}, bad("expected eight attempts")}
	for x, i in starts {e.cur.starts[i] = q.expect_int(x, u64) or_return}
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

source :: proc(repeatable: bool) -> string {
	return strings.concatenate({`{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"go"},`,
		`{"id":"p","kind":"plugin","plugin":{"id":"send","repeatable":`,
		"true" if repeatable else "false",
		`}}],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}}]}`}, context.temp_allocator)
}

// The fingerprint over one target digest, which a changed store alters.
fingerprint :: proc(drift: bool) -> [32]u8 {
	target := [1][32]u8{{0 = 9}}
	if drift {target[0][1] = 1}
	grant := sg.Grant{given = {.Plugin}, plugin_dir = "/project", targets = target[:]}
	value, _ := sg.seal(&grant)
	return value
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

plugin_entry :: proc(s: ^State) -> (rs.Active, bool) {
	for e in rs.active_view(s.current) {
		if e.key.ticket.serial == PLUGIN_SERIAL {return e, true}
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
	if entry, live := plugin_entry(s); live {
		o.phase = 1 if entry.phase == .Reserved else 2
		o.attempt = entry.key.attempt
	} else if r, present := rs.receipt(w, {run_id = RUN_ID, serial = PLUGIN_SERIAL, step = 1}); present {
		o.phase = 3
		o.attempt = r.attempt
		o.evidence = 1 if r.disposition == .Failure && r.output.size > 0 else 0
	}
	o.right = s.right.key.attempt if s.right.present && !s.right.spent else 0
}

// What the owner concludes from what it saw, as the model's result number.
judged :: proc(seen: pr.Seen, ok: bool) -> u64 {
	switch pr.verdict(seen) {
	case .Ended: return 1 if ok else 2
	case .Lost: return 3
	case .Not_Started: return 4
	case .Cancelled: return 5
	case .Refused: return 2
	}
	return 0
}

seen_by_owner :: proc(s: ^State) -> pr.Seen {
	return {launched = true, sent = true, started = s.cur.told, eof = true, reaped = true, stop_asked = s.cur.cause != 0}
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
	owner_view, code := local.open_owner(&s.handle, {roles = {.Compute}, kinds = {.Plugin}}, context.allocator)
	if code != .None {return false}
	s.owner_view = owner_view
	s.plan = local.owner_plan(&s.owner_view)
	s.current, s.scratch = new(rs.Workspace), new(rs.Workspace)
	s.identity = {run_id = RUN_ID, definition = {0 = 1}, policy = {0 = 2}}
	header := rs.Header{identity = s.identity, limit = 8, deadline_ms = 1000, commands = true}
	if !rs.create(s.current, s.plan, header) {return false}
	// The literal step before the plugin.
	if !propose(s, {event = {op = .Reserve}}, sample(10)) {return false}
	key := rs.active_view(s.current)[0].key
	if !propose(s, {event = {op = .Dispatch, key = key}}, sample(10)) ||
	   !propose(s, {event = {op = .Complete, key = key, outcome = .Success}}, sample(10)) {return false}
	s.sealed = fingerprint(false)
	s.cur = {repeatable = a.repeatable, owner = 1}
	s.status = "Created"
	observe(s)
	return true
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
		entry, live := plugin_entry(s)
		if !live {return false}
		if propose(s, {event = {op = .Dispatch, key = entry.key}}, sample(10)) {
			now_entry, _ := plugin_entry(s)
			s.generation += 1
			s.right = {key = entry.key, owner_token = 1, slot_generation = s.generation,
				dispatch_revision = now_entry.dispatch_revision, present = true}
		}
	case "start":
		entry, live := plugin_entry(s)
		term, _ := rs.terminal_view(s.current)
		right := s.right
		observed := runhost.Start_Observation{live_key = entry.key if live else right.key, has_live = live || term.cause != .None,
			dispatch_revision = entry.dispatch_revision if live else right.dispatch_revision, owner_ok = true,
			has_authority = true, clock_ok = true, remaining_ok = true, terminal = term.cause != .None}
		if !runhost.consume_start(&s.right, observed) {
			s.status = "Refused"
		} else {
			attempt := s.right.key.attempt
			if attempt >= ATTEMPTS {return false}
			o.reply, o.told = attempt, false
			o.guard = 0 if o.drift else attempt
			o.result = 2 if o.drift else 0
			s.slot = {generation = s.right.slot_generation, owner_token = 1, right = s.right, reply_outstanding = true, in_use = true}
			s.envelope = {slot_generation = s.right.slot_generation, owner_token = 1, key = s.right.key,
				dispatch_revision = s.right.dispatch_revision}
			s.status = "Env"
		}
	case "greet":
		if o.guard == 0 || o.guard >= ATTEMPTS {return false}
		o.told, o.program, o.ran = true, o.guard, o.guard
		o.starts[o.guard] += 1
		s.status = "Env"
	case "finish":
		seen := seen_by_owner(s)
		seen.ended, seen.end = true, {kind = .Exited, code = 0 if a.ok else 1}
		o.result = judged(seen, a.ok) if o.owner == 1 else 0
		o.guard, o.program, o.told = 0, 0, false
		s.status = "Env"
	case "guard_dies":
		o.result = judged(seen_by_owner(s), false) if o.owner == 1 else 0
		o.guard, o.told = 0, false
		s.status = "Env"
	case "stop_program":
		seen := seen_by_owner(s)
		seen.ended, seen.end, seen.stop_asked = true, {kind = .Cancelled}, true
		o.result = judged(seen, false) if o.owner == 1 else 0
		o.guard, o.program, o.told = 0, 0, false
		s.status = "Env"
	case "complete":
		if !runhost.matches_reply(s.slot, rs.active_view(s.current), s.envelope) {
			s.status = "Stale"
		} else {
			command := rs.Command{event = {op = .Complete, key = s.envelope.key, outcome = .Lost}}
			switch o.result {
			case 1:
				command.event.outcome = .Success
				command.payload = transmute([]u8)string(`"out"`)
			case 2:
				command.event.outcome = .Failed
				command.payload = transmute([]u8)string(`{"status":"failed","plugin":"p/send","reason":"exit","exitCode":1}`)
			case 4:
				command.event.outcome = .Internal
			case 5:
				command.event.outcome = .Cancelled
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
		o.owner, o.reply, o.result = 0, 0, 0
		s.right, s.slot = {}, {}
		s.status = "Env"
	case "update":
		o.drift = true
		s.status = "Env"
	case "recover":
		if !a.grant || fingerprint(o.drift) != s.sealed {
			s.status = "Denied"
		} else {
			o.owner = 1
			// The one repeat rule of the store must be the node's own flag.
			if entry, live := plugin_entry(s); live && entry.phase == .Dispatched {
				if rs.can_repeat(s.current, s.plan) != o.repeatable {return false}
			}
			if propose(s, {event = {op = .Recover}}, sample(10, a.cancel)) {
				term, _ := rs.terminal_view(s.current)
				if term.cause == .Cancelled {o.stopped = s.current.highest_attempt}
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
	w, g := e.cur, s.cur
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "repeatable", w.repeatable, g.repeatable) && ok
	ok = q.check_field(diffs, "rev", w.rev, g.rev) && ok
	ok = q.check_field(diffs, "phase", w.phase, g.phase) && ok
	ok = q.check_field(diffs, "attempt", w.attempt, g.attempt) && ok
	ok = q.check_field(diffs, "high", w.high, g.high) && ok
	ok = q.check_field(diffs, "cause", w.cause, g.cause) && ok
	ok = q.check_field(diffs, "owner", w.owner, g.owner) && ok
	ok = q.check_field(diffs, "right", w.right, g.right) && ok
	ok = q.check_field(diffs, "reply", w.reply, g.reply) && ok
	ok = q.check_field(diffs, "result", w.result, g.result) && ok
	ok = q.check_field(diffs, "evidence", w.evidence, g.evidence) && ok
	ok = q.check_field(diffs, "was", w.was, g.was) && ok
	ok = q.check_field(diffs, "stopped", w.stopped, g.stopped) && ok
	ok = q.check_field(diffs, "accepted", w.accepted, g.accepted) && ok
	ok = q.check_field(diffs, "accepts", w.accepts, g.accepts) && ok
	ok = q.check_field(diffs, "guard", w.guard, g.guard) && ok
	ok = q.check_field(diffs, "program", w.program, g.program) && ok
	ok = q.check_field(diffs, "told", w.told, g.told) && ok
	ok = q.check_field(diffs, "drift", w.drift, g.drift) && ok
	ok = q.check_field(diffs, "ran", w.ran, g.ran) && ok
	ok = q.check_field(diffs, "starts", w.starts, g.starts) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {reset(s)}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "runhost-plugin-step", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {
		fmt.eprintln("no trace was replayed")
		os.exit(1)
	}
}
