// Replays Quint traces of odin/retrieval/model.qnt through the production
// lifecycle procedures (Machine, publish_verdict, return_verdict,
// capture_verdict and visible_ids). The expected values come only from the
// trace; the implementation is driven from the action inputs alone and the
// status, live and shown task identifiers and the watermark are compared.
package main

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import rt ".."
import wb "../../workboard"

MGen :: struct {
	inc, ver, epoch, perm: u64,
}
Model :: struct {
	world:         MGen,
	attempt:       u64,
	intr, pub:     bool,
	mark:          MGen,
	live, shown:   [dynamic]u64,
}
Action :: struct {
	op:        string,
	slot, arg: u64,
}
Expected :: struct {
	cur:    Model,
	status: string,
}
Held :: struct {
	used, complete: bool,
	attempt:        u64,
	gen:            rt.Generation,
}
Replay_State :: struct {
	m:       rt.Machine,
	world:   MGen,
	held:    [2]Held,
	live:    [dynamic]u64,
	shown:   [dynamic]u64,
	board:   wb.State,
	task:    wb.Task_ID,
	status:  string,
	started: bool,
}

steps, runs: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "slot", "arg"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.slot = num(r, "slot") or_return
	v.arg = num(r, "arg") or_return
	if v.slot > 1 || v.arg > 2 {return {}, bad("input outside model")}
	return v, nil
}

decode_gen :: proc(r: q.Record, name: string) -> (g: MGen, err: q.Decode_Error) {
	x := q.expect_record(q.field_value(r, name)) or_return
	q.require_exact_fields(x, {"inc", "ver", "epoch", "perm"}) or_return
	g.inc = num(x, "inc") or_return
	g.ver = num(x, "ver") or_return
	g.epoch = num(x, "epoch") or_return
	g.perm = num(x, "perm") or_return
	return g, nil
}

decode_ids :: proc(r: q.Record, name: string, a: mem.Allocator) -> (out: [dynamic]u64, err: q.Decode_Error) {
	out = make([dynamic]u64, a)
	list := q.expect_list(q.field_value(r, name)) or_return
	for x in list {append(&out, q.expect_int(x, u64) or_return)}
	return out, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"world", "attempt", "intr", "pend", "pub", "mark", "live", "shown"}) or_return
	e.cur.world = decode_gen(r, "world") or_return
	e.cur.mark = decode_gen(r, "mark") or_return
	e.cur.attempt = num(r, "attempt") or_return
	e.cur.intr = q.expect_bool(q.field_value(r, "intr")) or_return
	e.cur.pub = q.expect_bool(q.field_value(r, "pub")) or_return
	e.cur.live = decode_ids(r, "live", a) or_return
	e.cur.shown = decode_ids(r, "shown", a) or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

// The production generation for a model world. Perm 0 is a revoked principal,
// 1 grants task 1 (the one real task on the board) and 2 grants nothing.
gen_of :: proc(s: ^Replay_State, w: MGen) -> rt.Generation {
	topics := make([]wb.Topic_ID, 1)
	topics[0], _ = wb.topic_make("topic:a")
	tasks := make([]wb.Task_ID, 1 if w.perm == 1 else 0)
	if w.perm == 1 {tasks[0] = s.task}
	g := rt.Grant{allocator = context.allocator, active = w.perm != 0, principal = 7, epoch = w.epoch, topics = topics, tasks = tasks}
	return rt.Generation{incarnation = w.inc, version = w.ver, grant = g, view = rt.View{kinds = {.Task}}}
}

perm_of :: proc(g: ^rt.Grant) -> u64 {
	if !g.active {return 0}
	return 1 if len(g.tasks) == 1 else 2
}

// Visible model identifiers for a grant over the one-task board: 1 when the
// production eligibility admits the real task.
visible_of :: proc(s: ^Replay_State, g: ^rt.Grant, out: ^[dynamic]u64) {
	clear(out)
	tasks, comments, _ := rt.visible_ids(g, rt.View{kinds = {.Task}}, &s.board, context.allocator)
	defer delete(tasks)
	defer delete(comments)
	for t in tasks {
		if t == s.task {append(out, 1)}
	}
}

release_all :: proc(s: ^Replay_State) {
	for &h in s.held {
		if h.used {rt.generation_release(&h.gen)}
	}
	s.held = {}
	rt.machine_release(&s.m)
	delete(s.live)
	delete(s.shown)
	wb.state_release(&s.board)
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	if s.started {release_all(s)}
	s^ = {}
	s.board = wb.state_init()
	topic, _ := wb.topic_make("topic:a")
	r := wb.apply(&s.board, 0, wb.Create{topic = topic, kind = .Task, title = "task"})
	if r.reason != .None {return false}
	s.task = r.task
	s.world = MGen{1, 0, 1, 1}
	s.status = "Ok"
	s.started = true
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	clear(&s.shown)
	s.status = "Ok"
	switch a.op {
	case "commit": s.world.ver += 1
	case "regrant":
		s.world.epoch += 1
		s.world.perm = a.arg
	case "authority": s.world.inc = a.arg
	case "interrupt": rt.machine_interrupt(&s.m)
	case "begin":
		attempt, ok := rt.machine_begin(&s.m)
		if !ok {return false}
		built := gen_of(s, s.world)
		if v := rt.capture_verdict(&built.grant); v != .None {
			rt.generation_release(&built)
			s.status = "Denied"
			return true
		}
		if s.held[a.slot].used {rt.generation_release(&s.held[a.slot].gen)}
		s.held[a.slot] = Held{used = true, attempt = attempt, gen = built}
	case "finish":
		if !s.held[a.slot].used {return false}
		s.held[a.slot].complete = true
	case "publish":
		if !s.held[a.slot].used {return false}
		h := &s.held[a.slot]
		fresh := gen_of(s, s.world)
		defer rt.generation_release(&fresh)
		verdict := rt.capture_verdict(&fresh.grant)
		if verdict == .None {
			verdict = rt.publish_verdict(&s.m, h.attempt, h.complete, &h.gen, &fresh, false)
		}
		if verdict == .None {
			rt.machine_commit(&s.m, &h.gen)
			visible_of(s, &s.m.mark.grant, &s.live)
		} else {
			rt.generation_release(&h.gen)
		}
		s.held[a.slot] = {}
		s.status = status_name(verdict)
	case "search":
		fresh := gen_of(s, s.world)
		defer rt.generation_release(&fresh)
		verdict := rt.Failure.None
		if !s.m.published {
			verdict = .Unavailable
		} else if v := rt.capture_verdict(&fresh.grant); v != .None {
			verdict = v
		} else {
			verdict = rt.return_verdict(&s.m, &fresh)
		}
		if verdict == .None {visible_of(s, &s.m.mark.grant, &s.shown)}
		s.status = status_name(verdict)
	case: return false
	}
	return true
}

status_name :: proc(f: rt.Failure) -> string {
	#partial switch f {
	case .None: return "Ok"
	case .Stale: return "Stale"
	case .Interrupted: return "Interrupted"
	case .Denied: return "Denied"
	case .Unavailable: return "Unavailable"
	}
	return "Other"
}

mgen_of :: proc(s: ^Replay_State) -> MGen {
	if !s.m.published {return MGen{1, 0, 1, 1}} // the model's untouched mark
	g := &s.m.mark
	return MGen{g.incarnation, g.version, g.grant.epoch, perm_of(&g.grant)}
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "pub", e.cur.pub, s.m.published) && ok
	ok = q.check_field(diffs, "attempt", e.cur.attempt, s.m.attempt) && ok
	ok = q.check_field(diffs, "intr", e.cur.intr, s.m.interrupted) && ok
	if e.cur.pub {
		m := mgen_of(s)
		ok = q.check_field(diffs, "mark.inc", e.cur.mark.inc, m.inc) && ok
		ok = q.check_field(diffs, "mark.ver", e.cur.mark.ver, m.ver) && ok
		ok = q.check_field(diffs, "mark.epoch", e.cur.mark.epoch, m.epoch) && ok
		ok = q.check_field(diffs, "mark.perm", e.cur.mark.perm, m.perm) && ok
	}
	ok = q.check_list(diffs, "live", e.cur.live[:], s.live[:]) && ok
	ok = q.check_list(diffs, "shown", e.cur.shown[:], s.shown[:]) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	if s.started {release_all(s)}
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "retrieval", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {os.exit(1)}
}
