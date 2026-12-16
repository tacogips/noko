package main

// ITF replay runner for odin/flowrun/flowrun.qnt (design.md, "Proof and model
// obligations").
//
// Each trace row is decoded twice: once into the operation and its inputs, and
// once into the expected observables. The operation runs through the
// production procedures (flowrun.plan_compile, sched_init, sched_issue,
// sched_settle_success, sched_settle_fail, sched_stop, plan_route) on a State
// that this runner owns. Actual observables are read only from that State; no
// expected field is ever copied into it. The initial row is compared like every
// other row. Malformed traces, unknown operations, missing or surplus fields,
// out-of-alphabet integers and empty traces are decode faults with fixed text,
// so no trace string reaches production code or a diagnostic.
//
// The symbolic outputs "green" and "red" become real texts that the compiled
// plan routes on. The plan is real JSON compiled by production code.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import flowrun ".."

STATE_VARS := [?]string{"inp", "st", "acc", "effHas", "effT", "hist", "fz"}
INP_FIELDS := [?]string{"op", "t", "out", "cause", "runId", "limit", "conc"}
TICKET_FIELDS := [?]string{"runId", "serial", "step", "wave", "item"}
ST_FIELDS := [?]string {
	"admitted", "runId", "limit", "used", "conc", "term", "cause", "hasReady", "ready", "hasWave",
	"waveId", "bs", "be", "bopen", "items", "live", "joins", "hasFinal",
}
FZ_FIELDS := [?]string{"set", "cause", "used", "hasFinal", "joins"}

// Real plans: s0 literal "ask" branches on "green" to s1, otherwise to s2;
// s2 fans out over three items to worker s3 and join s4. Only the width differs.
PLAN_C1 :: `{"format":"noko-local-v1","id":"replay","entryStepId":"s0",
"nodes":[{"id":"lit","kind":"literal","text":"ask"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"s0","nodeId":"lit"},{"id":"s1","nodeId":"cp"},{"id":"s2","nodeId":"cp"},{"id":"s3","nodeId":"cp"},{"id":"s4","nodeId":"cp"}],
"transitions":[
{"fromStepId":"s0","target":{"kind":"local","toStepId":"s1","equals":"green"}},
{"fromStepId":"s0","target":{"kind":"local","toStepId":"s2","otherwise":true}},
{"fromStepId":"s2","target":{"kind":"fanout","targetStepId":"s3","joinStepId":"s4","fanoutDecl":{"items":["a","b","c"],"concurrency":1}}}]}`
PLAN_C2 :: `{"format":"noko-local-v1","id":"replay","entryStepId":"s0",
"nodes":[{"id":"lit","kind":"literal","text":"ask"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"s0","nodeId":"lit"},{"id":"s1","nodeId":"cp"},{"id":"s2","nodeId":"cp"},{"id":"s3","nodeId":"cp"},{"id":"s4","nodeId":"cp"}],
"transitions":[
{"fromStepId":"s0","target":{"kind":"local","toStepId":"s1","equals":"green"}},
{"fromStepId":"s0","target":{"kind":"local","toStepId":"s2","otherwise":true}},
{"fromStepId":"s2","target":{"kind":"fanout","targetStepId":"s3","joinStepId":"s4","fanoutDecl":{"items":["a","b","c"],"concurrency":2}}}]}`

// A comparable ticket with fixed-width integers for diagnostics.
Tk :: struct {
	run, serial, step, wave, item: i64,
}

Action_Init :: struct {
	run_id, limit, conc: i64,
}
Action_Issue :: struct {}
Action_Success :: struct {
	t:   flowrun.Ticket,
	out: string, // "green" or "red"
}
Action_Fail :: struct {
	t:     flowrun.Ticket,
	cause: flowrun.Term,
}
Action_Stop :: struct {
	cause: flowrun.Term,
}

Action :: union {
	Action_Init,
	Action_Issue,
	Action_Success,
	Action_Fail,
	Action_Stop,
}

Expected :: struct {
	acc, eff_has:                                  bool,
	eff:                                           Tk,
	admitted, term, has_ready, has_wave, bopen:    bool,
	has_final:                                     bool,
	run_id, limit, used, conc, ready, wave_id:     i64,
	bs, be, joins:                                 i64,
	cause:                                         string,
	items:                                         [3]string,
	live:                                          []Tk,
}

State :: struct {
	plan:    ^flowrun.Plan,
	sched:   flowrun.Sched,
	acc:     bool,
	eff_has: bool,
	eff:     flowrun.Ticket,
	live:    [flowrun.MAX_CONCURRENCY]Tk,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

// A model integer in lo..=hi.
ranged :: proc(v: q.Value, lo, hi: i64, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {
		return 0, fault(detail)
	}
	return x, nil
}

term_from_name :: proc(s: string) -> (t: flowrun.Term, ok: bool) {
	switch s {
	case "none":          return .None, true
	case "succeeded":     return .Succeeded, true
	case "failed":        return .Failed, true
	case "step_limit":    return .Step_Limit, true
	case "timeout":       return .Timeout, true
	case "cancelled":     return .Cancelled, true
	case "internal":      return .Internal, true
	case "out_of_memory": return .Out_Of_Memory, true
	}
	return .None, false
}

term_name :: proc(t: flowrun.Term) -> string {
	switch t {
	case .None:          return "none"
	case .Succeeded:     return "succeeded"
	case .Failed:        return "failed"
	case .Step_Limit:    return "step_limit"
	case .Timeout:       return "timeout"
	case .Cancelled:     return "cancelled"
	case .Internal:      return "internal"
	case .Out_Of_Memory: return "out_of_memory"
	}
	return "?"
}

item_name :: proc(i: flowrun.Item) -> string {
	switch i {
	case .Pending: return "Pending"
	case .Live:    return "Live"
	case .Done:    return "Done"
	}
	return "?"
}

decode_ticket :: proc(v: q.Value) -> (t: flowrun.Ticket, err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, TICKET_FIELDS[:]) or_return
	run := ranged(q.field_value(rec, "runId"), 0, 8, "ticket run outside the model alphabet") or_return
	serial := ranged(q.field_value(rec, "serial"), 0, 16, "ticket serial outside the model alphabet") or_return
	step := ranged(q.field_value(rec, "step"), 0, 16, "ticket step outside the model alphabet") or_return
	wave := ranged(q.field_value(rec, "wave"), 0, 16, "ticket wave outside the model alphabet") or_return
	item := ranged(q.field_value(rec, "item"), 0, 8, "ticket item outside the model alphabet") or_return
	return flowrun.Ticket{run_id = u64(run), serial = u32(serial), step = u32(step), wave = u32(wave), item = u32(item)}, nil
}

decode_tk :: proc(v: q.Value) -> (t: Tk, err: q.Decode_Error) {
	ft := decode_ticket(v) or_return
	return Tk{i64(ft.run_id), i64(ft.serial), i64(ft.step), i64(ft.wave), i64(ft.item)}, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil {
		return nil, e
	}
	inp, e_inp := q.expect_record(q.field_value(row, "inp"))
	if e_inp != nil {
		return nil, q.in_field(e_inp, "inp")
	}
	if e := q.require_exact_fields(inp, INP_FIELDS[:]); e != nil {
		return nil, q.in_field(e, "inp")
	}
	op, e_op := q.expect_string(q.field_value(inp, "op"))
	if e_op != nil {
		return nil, q.in_field(e_op, "op")
	}
	t, e_t := decode_ticket(q.field_value(inp, "t"))
	if e_t != nil {
		return nil, q.in_field(e_t, "t")
	}
	out, e_out := q.expect_string(q.field_value(inp, "out"))
	if e_out != nil {
		return nil, q.in_field(e_out, "out")
	}
	cause_name, e_c := q.expect_string(q.field_value(inp, "cause"))
	if e_c != nil {
		return nil, q.in_field(e_c, "cause")
	}
	run_id, e_r := ranged(q.field_value(inp, "runId"), 0, 8, "run ID outside the model alphabet")
	if e_r != nil {
		return nil, q.in_field(e_r, "runId")
	}
	limit, e_l := ranged(q.field_value(inp, "limit"), 0, 8, "limit outside the model alphabet")
	if e_l != nil {
		return nil, q.in_field(e_l, "limit")
	}
	conc, e_cc := ranged(q.field_value(inp, "conc"), 0, 2, "concurrency outside the model alphabet")
	if e_cc != nil {
		return nil, q.in_field(e_cc, "conc")
	}
	cause, cause_ok := term_from_name(cause_name)
	if !cause_ok && cause_name != "" {
		return nil, fault("unknown cause")
	}
	switch op {
	case "init":
		if run_id < 1 || limit < 1 || conc < 1 { return nil, fault("init needs its inputs") }
		return Action_Init{run_id, limit, conc}, nil
	case "issue":
		return Action_Issue{}, nil
	case "success":
		switch out {
		case "green", "red", "x", "a", "b", "c", "j":
		case: return nil, fault("unknown output")
		}
		return Action_Success{t = t, out = out}, nil
	case "fail":
		if !cause_ok { return nil, fault("fail needs a cause") }
		return Action_Fail{t = t, cause = cause}, nil
	case "stop":
		if !cause_ok { return nil, fault("stop needs a cause") }
		return Action_Stop{cause = cause}, nil
	}
	return nil, fault("unknown op")
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.acc = q.expect_bool(q.field_value(row, "acc")) or_return
	e.eff_has = q.expect_bool(q.field_value(row, "effHas")) or_return
	e.eff = decode_tk(q.field_value(row, "effT")) or_return

	// The history and frozen-state witnesses are model-only, but their shape
	// is still checked so a truncated trace cannot pass.
	hist := q.expect_list(q.field_value(row, "hist")) or_return
	for entry in hist {
		_ = decode_tk(entry) or_return
	}
	fz := q.expect_record(q.field_value(row, "fz")) or_return
	q.require_exact_fields(fz, FZ_FIELDS[:]) or_return

	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	e.admitted = q.expect_bool(q.field_value(st, "admitted")) or_return
	e.run_id = ranged(q.field_value(st, "runId"), 0, 8, "run ID outside the model alphabet") or_return
	e.limit = ranged(q.field_value(st, "limit"), 0, 8, "limit outside the model alphabet") or_return
	e.used = ranged(q.field_value(st, "used"), 0, 16, "used outside the model alphabet") or_return
	e.conc = ranged(q.field_value(st, "conc"), 0, 2, "concurrency outside the model alphabet") or_return
	e.term = q.expect_bool(q.field_value(st, "term")) or_return
	e.cause = q.expect_string(q.field_value(st, "cause")) or_return
	if _, ok := term_from_name(e.cause); !ok {
		return e, fault("unknown cause")
	}
	e.has_ready = q.expect_bool(q.field_value(st, "hasReady")) or_return
	e.ready = ranged(q.field_value(st, "ready"), 0, 8, "ready step outside the model alphabet") or_return
	e.has_wave = q.expect_bool(q.field_value(st, "hasWave")) or_return
	e.wave_id = ranged(q.field_value(st, "waveId"), 0, 16, "wave ID outside the model alphabet") or_return
	e.bs = ranged(q.field_value(st, "bs"), 0, 3, "batch start outside the model alphabet") or_return
	e.be = ranged(q.field_value(st, "be"), 0, 3, "batch end outside the model alphabet") or_return
	e.bopen = q.expect_bool(q.field_value(st, "bopen")) or_return
	e.joins = ranged(q.field_value(st, "joins"), 0, 4, "joins outside the model alphabet") or_return
	e.has_final = q.expect_bool(q.field_value(st, "hasFinal")) or_return

	items := q.expect_list(q.field_value(st, "items")) or_return
	if len(items) != 3 {
		return e, fault("items must have three entries")
	}
	for entry, i in items {
		e.items[i] = q.expect_string(entry) or_return
		if e.items[i] != "Pending" && e.items[i] != "Live" && e.items[i] != "Done" {
			return e, fault("unknown item status")
		}
	}
	live := q.expect_list(q.field_value(st, "live")) or_return
	if len(live) > flowrun.MAX_CONCURRENCY {
		return e, fault("too many live tickets")
	}
	e.live = q.alloc_slice(Tk, len(live), a) or_return
	for entry, i in live {
		e.live[i] = decode_tk(entry) or_return
	}
	return
}

release_plan :: proc(s: ^State) {
	flowrun.plan_release(&s.plan)
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	act, ok := action.(Action_Init)
	if !ok {
		return false
	}
	release_plan(s)
	source := PLAN_C1 if act.conc == 1 else PLAN_C2
	plan, code := flowrun.plan_compile(transmute([]u8)source, context.allocator)
	if code != .None {
		return false
	}
	s.plan = plan
	sched, admitted := flowrun.sched_init(plan, u64(act.run_id), u32(act.limit))
	if !admitted {
		return false
	}
	s.sched = sched
	s.acc, s.eff_has, s.eff = true, false, flowrun.Ticket{}
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	if s.plan == nil {
		return false // init is only valid as the first state
	}
	switch act in action {
	case Action_Init:
		return false
	case Action_Issue:
		t, issued := flowrun.sched_issue(&s.sched)
		s.acc, s.eff_has, s.eff = issued, issued, t
	case Action_Success:
		route: flowrun.Route
		if act.t.wave == 0 && int(act.t.step) < s.plan.n_steps {
			route = flowrun.plan_route(s.plan, act.t.step, transmute([]u8)act.out)
		}
		s.acc = flowrun.sched_settle_success(&s.sched, act.t, route)
		s.eff_has, s.eff = false, flowrun.Ticket{}
	case Action_Fail:
		s.acc = flowrun.sched_settle_fail(&s.sched, act.t, act.cause)
		s.eff_has, s.eff = false, flowrun.Ticket{}
	case Action_Stop:
		running := s.sched.phase == .Running
		flowrun.sched_stop(&s.sched, act.cause)
		s.acc = running && flowrun.sched_terminal(&s.sched)
		s.eff_has, s.eff = false, flowrun.Ticket{}
	}
	return true
}

to_tk :: proc(t: flowrun.Ticket) -> Tk {
	return Tk{i64(t.run_id), i64(t.serial), i64(t.step), i64(t.wave), i64(t.item)}
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	m := &s.sched
	ok := q.check_field(diffs, "acc", expected.acc, s.acc)
	ok = q.check_field(diffs, "effHas", expected.eff_has, s.eff_has) && ok
	ok = q.check_field(diffs, "effT", expected.eff, to_tk(s.eff)) && ok
	ok = q.check_field(diffs, "admitted", expected.admitted, m.admitted) && ok
	ok = q.check_field(diffs, "runId", expected.run_id, i64(m.run_id)) && ok
	ok = q.check_field(diffs, "limit", expected.limit, i64(m.limit)) && ok
	ok = q.check_field(diffs, "used", expected.used, i64(m.used)) && ok
	ok = q.check_field(diffs, "term", expected.term, flowrun.sched_terminal(m)) && ok
	ok = q.check_field(diffs, "cause", expected.cause, term_name(m.cause)) && ok
	ok = q.check_field(diffs, "hasReady", expected.has_ready, m.has_ready) && ok
	if expected.has_ready && m.has_ready {
		ok = q.check_field(diffs, "ready", expected.ready, i64(m.ready)) && ok
	}
	ok = q.check_field(diffs, "hasWave", expected.has_wave, m.has_wave) && ok
	if expected.has_wave && m.has_wave {
		w := &m.wave
		ok = q.check_field(diffs, "waveId", expected.wave_id, i64(w.id)) && ok
		ok = q.check_field(diffs, "conc", expected.conc, i64(w.c)) && ok
		ok = q.check_field(diffs, "bs", expected.bs, i64(w.batch_start)) && ok
		ok = q.check_field(diffs, "be", expected.be, i64(w.batch_end)) && ok
		ok = q.check_field(diffs, "bopen", expected.bopen, w.batch_open) && ok
		for i in 0 ..< 3 {
			name := "items"
			ok = q.check_field(diffs, name, expected.items[i], item_name(w.status[i])) && ok
		}
	}
	ok = q.check_field(diffs, "joins", expected.joins, i64(m.joins)) && ok
	ok = q.check_field(diffs, "hasFinal", expected.has_final, m.has_final) && ok
	for k in 0 ..< int(m.live_n) {
		s.live[k] = to_tk(m.live[k])
	}
	ok = q.check_set(diffs, "live", expected.live, s.live[:m.live_n]) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch _ in action {
	case Action_Init:    return "init"
	case Action_Issue:   return "issue"
	case Action_Success: return "success"
	case Action_Fail:    return "fail"
	case Action_Stop:    return "stop"
	}
	return "?"
}

cleanup :: proc(s: ^State) {
	release_plan(s)
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "flowrun",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
