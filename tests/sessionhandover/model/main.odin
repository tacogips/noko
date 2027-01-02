#+build darwin
// Replays Quint traces of odin/workboard/session.qnt through the public session
// owner on fresh private stores. Expected values come only from the trace and
// observed values are read back from the committed files.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import fx "../fixture"
import sh "../../../odin/sessionhandover"
import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"
import wp "../../../odin/workplan"

Model :: struct {
	ver, att:          u64,
	active, cancelled: bool,
	bound, pend, why:  u64,
	nreq, nwd:         u64,
}
Action :: struct {
	op, flag: string,
	why, cut: u64,
}
Expected :: struct {
	cur, prev: Model,
	status:    string,
}
Replay_State :: struct {
	env:       fx.Env,
	base_ver:  u64,
	held:      wp.Session_Req,
	held_why:  u64,
	cancelled: bool,
	changed:   bool,
	cur, prev: Model,
	status:    string,
	started:   bool,
}

runs, steps: int

reasons := [3]string{"", "first reason", "second reason"}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) ->(v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "held", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "why", "flag", "cut"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.flag = q.expect_string(q.field_value(r, "flag")) or_return
	v.why = num(r, "why") or_return
	v.cut = num(r, "cut") or_return
	if v.why > 2 || v.cut > 7 {return v, q.Decode_Fault{.Type_Mismatch, "input outside model", 0}}
	return v, nil
}

decode_model :: proc(row: q.Record, name: string) -> (m: Model, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"ver", "att", "active", "cancelled", "bound", "pend", "why", "nreq", "nwd"}) or_return
	m.ver = num(r, "ver") or_return
	m.att = num(r, "att") or_return
	m.active = q.expect_bool(q.field_value(r, "active")) or_return
	m.cancelled = q.expect_bool(q.field_value(r, "cancelled")) or_return
	m.bound = num(r, "bound") or_return
	m.pend = num(r, "pend") or_return
	m.why = num(r, "why") or_return
	m.nreq = num(r, "nreq") or_return
	m.nwd = num(r, "nwd") or_return
	return m, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) ->(e: Expected, err: q.Decode_Error) {
	e.cur = decode_model(row, "cur") or_return
	e.prev = decode_model(row, "prev") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

image_of :: proc(e: ^fx.Env) -> string {
	data, err := os.read_entire_file(fmt.tprintf("%s/board.img", e.board), context.temp_allocator)
	if err != nil {return ""}
	return string(data)
}

// Build the observed model from committed files through fresh handles.
observe :: proc(s: ^Replay_State) -> bool {
	handle, ok := fx.open_board(s.env.board)
	if !ok {return false}
	state, why := store.snapshot(handle)
	store.close(handle)
	if why != .None {return false}
	defer wb.state_release(&state)
	mi := wb.managed_index(&state.handover, s.env.task_a)
	if mi < 0 {return false}
	managed := state.handover.tasks[mi]
	m := Model{ver = state.version - s.base_ver, att = 1, active = managed.phase == .Active, cancelled = s.cancelled}
	for &entry in state.handover.log {
		if entry.req.task == s.env.task_a && entry.req.action == .Supersede {m.att += 1}
	}
	ids: [dynamic]wb.Request_ID
	defer delete(ids)
	for &entry in state.handover.sessions {
		switch entry.intent.action {
		case .None: return false
		case .Bind:
			m.bound = 1
			for &x in state.handover.log {
				if x.req.task == s.env.task_a && x.req.action == .Supersede && x.req.version < entry.intent.version {m.bound += 1}
			}
		case .Request:
			m.nreq += 1
			append(&ids, wb.session_request_id(&entry.intent, entry.sig))
		case .Withdraw: m.nwd += 1
		}
	}
	reply, o := sh.pending(fx.paths(&s.env), fx.RUN_A)
	defer sh.reply_release(&reply)
	if !sh.succeeded(o) && o.why != .Unbound {return false}
	if reply.found {
		for id, i in ids {
			if id == reply.receipt.request {m.pend = u64(i + 1)}
		}
		for text, i in reasons {
			if i > 0 && text == reply.receipt.reason {m.why = u64(i)}
		}
	}
	s.cur = m
	return true
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	cleanup(s)
	runs += 1
	base := replay_base()
	if base == nil {return false}
	path := fmt.aprintf("%s/sh-replay.%d.%d", string(base), posix.getpid(), runs)
	defer delete(path)
	env, ok := fx.make_env(path, false)
	if !ok {return false}
	s.env = env
	s.started = true
	s.status = strings.clone("Ok")
	handle, opened := fx.open_board(env.board)
	if !opened {return false}
	state, why := store.snapshot(handle)
	store.close(handle)
	if why != .None {return false}
	s.base_ver = state.version
	wb.state_release(&state)
	if !observe(s) {return false}
	s.prev = s.cur
	return true
}

slug :: proc(o: sh.Outcome, reply: ^sh.Reply) -> string {
	if o.store != .None {return fmt.aprintf("%v", o.store)}
	if o.fault != .None {return fmt.aprintf("%v", o.fault)}
	if o.why != .None {return fmt.aprintf("%v", o.why)}
	if reply.replayed {return strings.clone("Replayed")}
	if reply.changed {return strings.clone("Ok")}
	return strings.clone("Existing")
}

set_status :: proc(s: ^Replay_State, text: string) {
	delete(s.status)
	s.status = strings.clone(text)
}

sinks_of :: proc(why: u64) -> wb.Sinks {
	return why == 1 ? wb.Sinks{.File} : wb.Sinks{.Store}
}

send :: proc(s: ^Replay_State, request: wp.Session_Req) {
	reply, o := sh.submit(fx.paths(&s.env), request)
	defer sh.reply_release(&reply)
	delete(s.status)
	s.status = slug(o, &reply)
}

request :: proc(s: ^Replay_State, a: Action) -> bool {
	intent, o := sh.session_inputs(fx.paths(&s.env), .Request, fx.RUN_A, s.env.owner.key, reasons[a.why], sinks_of(a.why))
	if !sh.succeeded(o) {
		set_status(s, fmt.tprintf("%v", o.why))
		return true
	}
	signer := &s.env.owner
	if a.flag == "stranger" {
		intent.actor = s.env.other.key
		signer = &s.env.other
	}
	if a.flag == "run" {intent.definition[1] ~= 1}
	built := fx.signed(signer, intent)
	if a.flag == "forged" {built.sig = fx.signed(&s.env.other, intent).sig}
	if a.flag == "task" {built.task = s.env.task_b}
	send(s, built)
	return true
}

// A publication cut through the real store path of the owner's decision.
cut :: proc(s: ^Replay_State, a: Action) -> bool {
	intent, o := sh.session_inputs(fx.paths(&s.env), .Request, fx.RUN_A, s.env.owner.key, reasons[a.why], sinks_of(a.why))
	if !sh.succeeded(o) {return false}
	built := fx.signed(&s.env.owner, intent)
	run := wb.Run_Facts {
		device = intent.run_device, inode = intent.run_inode, run_id = intent.run_id,
		definition = intent.definition, policy = intent.policy,
		revision = intent.run_revision, digest = intent.run_digest,
	}
	handle, ok := fx.open_board(s.env.board)
	if !ok {return false}
	defer store.close(handle)
	state, why := store.snapshot(handle)
	if why != .None {return false}
	_, index := wb.session_binding(&state.handover, fx.RUN_A)
	pinned := state.handover.sessions[index].id
	wb.state_release(&state)
	handle.cut = int(a.cut)
	reply := store.session_apply(handle, intent.version, intent, built.sig, run, pinned, 1000)
	defer store.session_reply_release(&reply)
	set_status(s, fmt.tprintf("%v", reply.store))
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	s.prev = s.cur
	before := strings.clone(image_of(&s.env))
	defer delete(before)
	switch a.op {
	case "bind":
		o := fx.bind(&s.env, s.env.task_a, fx.RUN_A)
		set_status(s, sh.succeeded(o) ? "Ok" : fmt.tprintf("%v", o.why))
	case "request":
		if !request(s, a) {return false}
	case "hold":
		intent, o := sh.session_inputs(fx.paths(&s.env), .Request, fx.RUN_A, s.env.owner.key, reasons[a.why], sinks_of(a.why))
		if !sh.succeeded(o) {return false}
		s.held = fx.signed(&s.env.owner, intent)
		s.held_why = a.why
		s.held.signed.reason = reasons[a.why]
		set_status(s, "Ok")
	case "send": send(s, s.held)
	case "withdraw":
		intent, o := sh.session_inputs(fx.paths(&s.env), .Withdraw, fx.RUN_A, s.env.owner.key)
		if !sh.succeeded(o) {
			set_status(s, fmt.tprintf("%v", o.why))
		} else {
			send(s, fx.signed(&s.env.owner, intent))
		}
	case "cut":
		if !cut(s, a) {return false}
	case "cancel":
		if !fx.mark_cancel(s.env.runs, fx.RUN_A) {return false}
		s.cancelled = true
		set_status(s, "Ok")
	case "supersede":
		if !fx.handover(&s.env, &s.env.owner, .Supersede, s.env.task_a) {return false}
		set_status(s, "Ok")
	case "deliver":
		if !fx.handover(&s.env, &s.env.worker, .Deliver, s.env.task_a) {return false}
		set_status(s, "Ok")
	case: return false
	}
	s.changed = before != image_of(&s.env)
	steps += 1
	if !observe(s) {set_status(s, "Unobservable")}
	return true
}

compare_model :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Model) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.ver", label), want.ver, got.ver)
	ok = q.check_field(diffs, fmt.tprintf("%s.att", label), want.att, got.att) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.active", label), want.active, got.active) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.cancelled", label), want.cancelled, got.cancelled) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.bound", label), want.bound, got.bound) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.pend", label), want.pend, got.pend) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.why", label), want.why, got.why) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.nreq", label), want.nreq, got.nreq) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.nwd", label), want.nwd, got.nwd) && ok
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = compare_model(diffs, "cur", e.cur, s.cur) && ok
	ok = compare_model(diffs, "prev", e.prev, s.prev) && ok
	// The image bytes change exactly when a board edit committed.
	ok = q.check_field(diffs, "image.changed", e.cur.ver != e.prev.ver, s.changed) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	if s.started {
		fx.env_release(&s.env)
		delete(s.status)
	}
	s^ = {}
}

main :: proc() {
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "session-handover", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if runs == 0 || steps == 0 {return 1}
	return 0
}
