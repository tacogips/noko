package main

// ITF replay runner for odin/modelswitch/model.qnt. Every trace row decodes
// its operation and inputs once from `inp` and the expected observables once
// from `s`. Requests run through the production ms.propose (with the journal
// revision this runner tracks as the anchor), Dispatch choices through
// ms.choose, and the model's audit and history are compared with the
// production History. No expected field is copied into the runner state.
// Malformed rows, unknown operations, missing or surplus fields and values
// outside the model alphabet are decode faults with fixed text.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import ms ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"rev", "hist", "audit", "disp", "used", "done"}
INP_FIELDS := [?]string{"op", "ex", "steps", "tg", "sid"}
ROW_FIELDS := [?]string{"anchor", "steps", "target"}
DISP_FIELDS := [?]string{"step", "at", "chosen", "inclusive"}

MAX_DISP :: 8

Action :: struct {
	op:    string,
	ex:    i64,
	steps: ms.Mask,
	tg:    i64,
	sid:   i64,
}

Exp_Row :: struct {
	anchor: i64,
	mask:   ms.Mask,
	target: i64,
}

Exp_Disp :: struct {
	step, at, chosen: i64,
}

Expected :: struct {
	rev:       i64,
	done:      bool,
	hist:      [3]Exp_Row,
	hist_n:    int,
	audit:     [3]Exp_Row,
	audit_n:   int,
	disp:      [MAX_DISP]Exp_Disp,
	disp_n:    int,
	used:      [3]bool,
}

Disp :: struct {
	step, at, chosen: i64,
}

State :: struct {
	h:           ms.History,
	rev:         i64,
	done:        bool,
	disp:        [MAX_DISP]Disp,
	disp_n:      int,
	used:        [3]bool,
	audit:       [3]Exp_Row,
	audit_n:     int,
	initialized: bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {
		return 0, fault(detail)
	}
	return x, nil
}

// Model step ids 1 and 2 are production step indices 0 and 1.
step_set :: proc(v: q.Value) -> (m: ms.Mask, err: q.Decode_Error) {
	set := q.expect_set(v) or_return
	if len(set) > 2 {
		return m, fault("too many steps")
	}
	for item in set {
		id := ranged(item, 1, 2, "step outside the model alphabet") or_return
		ms.mask_set(&m, u32(id - 1))
	}
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp, e := q.expect_record(q.field_value(row, "inp"))
	if e != nil {
		return act, q.in_field(e, "inp")
	}
	if e2 := q.require_exact_fields(inp, INP_FIELDS[:]); e2 != nil {
		return act, q.in_field(e2, "inp")
	}
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.ex = ranged(q.field_value(inp, "ex"), 0, 9, "ex outside the model alphabet") or_return
	act.steps = step_set(q.field_value(inp, "steps")) or_return
	act.tg = ranged(q.field_value(inp, "tg"), 0, 1, "tg outside the model alphabet") or_return
	act.sid = ranged(q.field_value(inp, "sid"), 0, 2, "sid outside the model alphabet") or_return
	switch act.op {
	case "init", "poll", "reopen", "finish", "cancel":
	case "reserve", "start", "dispatch":
		if act.sid < 1 {
			return act, fault("step operation needs a step")
		}
	case "submit":
		if ms.mask_empty(act.steps) {
			return act, fault("submit needs steps")
		}
	case:
		return act, fault("unknown op")
	}
	return
}

decode_rows :: proc(v: q.Value, rows: ^[3]Exp_Row, n: ^int) -> q.Decode_Error {
	list := q.expect_list(v) or_return
	if len(list) > 3 {
		return fault("history too long")
	}
	for item, i in list {
		rec := q.expect_record(item) or_return
		q.require_exact_fields(rec, ROW_FIELDS[:]) or_return
		rows[i].anchor = ranged(q.field_value(rec, "anchor"), 0, 9, "anchor outside the model alphabet") or_return
		rows[i].mask = step_set(q.field_value(rec, "steps")) or_return
		rows[i].target = ranged(q.field_value(rec, "target"), 0, 1, "target outside the model alphabet") or_return
	}
	n^ = len(list)
	return nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.rev = ranged(q.field_value(st, "rev"), 0, 9, "rev outside the model alphabet") or_return
	e.done = q.expect_bool(q.field_value(st, "done")) or_return
	decode_rows(q.field_value(st, "hist"), &e.hist, &e.hist_n) or_return
	decode_rows(q.field_value(st, "audit"), &e.audit, &e.audit_n) or_return
	disp := q.expect_list(q.field_value(st, "disp")) or_return
	if len(disp) > MAX_DISP {
		return e, fault("dispatch list too long")
	}
	for item, i in disp {
		rec := q.expect_record(item) or_return
		q.require_exact_fields(rec, DISP_FIELDS[:]) or_return
		e.disp[i].step = ranged(q.field_value(rec, "step"), 1, 2, "step outside the model alphabet") or_return
		e.disp[i].at = ranged(q.field_value(rec, "at"), 0, 9, "at outside the model alphabet") or_return
		e.disp[i].chosen = ranged(q.field_value(rec, "chosen"), 0, 2, "chosen outside the model alphabet") or_return
		_ = ranged(q.field_value(rec, "inclusive"), 0, 2, "inclusive outside the model alphabet") or_return
	}
	e.disp_n = len(disp)
	used := q.expect_set(q.field_value(st, "used")) or_return
	for item in used {
		v := ranged(item, 0, 2, "used outside the model alphabet") or_return
		e.used[v] = true
	}
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "init" {
		return false
	}
	s^ = State{rev = 1, initialized = true}
	return true
}

plan_mask :: proc() -> ms.Mask {
	m: ms.Mask
	ms.mask_set(&m, 0)
	ms.mask_set(&m, 1)
	return m
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {
		return false
	}
	switch act.op {
	case "init":
		return false
	case "poll", "reserve", "start", "reopen":
		if s.done || s.rev >= 6 {
			return false
		}
		s.rev += 1
	case "finish", "cancel":
		if s.done || s.rev >= 6 {
			return false
		}
		s.rev += 1
		s.done = true
	case "dispatch":
		if s.done || s.rev >= 6 || s.disp_n >= MAX_DISP {
			return false
		}
		s.rev += 1
		t := ms.choose(s.h, u32(act.sid - 1), u64(s.rev))
		s.disp[s.disp_n] = {act.sid, s.rev, i64(t)}
		s.disp_n += 1
		s.used[int(t)] = true
	case "submit":
		next, res := ms.propose(
			s.h, u32(act.ex), act.steps, ms.Target(act.tg), u64(s.rev), {}, plan_mask(), s.done,
		)
		// The model only has a transition for an accepted, new request.
		if res.outcome != .Appended {
			return false
		}
		s.h = next
		if s.audit_n < 3 {
			s.audit[s.audit_n] = {i64(s.rev), act.steps, act.tg}
			s.audit_n += 1
		}
	case:
		return false
	}
	return true
}

compare_rows :: proc(diffs: ^[dynamic]q.Field_Diff, name: string, exp: [3]Exp_Row, exp_n: int, act: [3]Exp_Row, act_n: int) -> bool {
	ok := q.check_field(diffs, name, exp_n, act_n)
	if exp_n != act_n {
		return false
	}
	for i in 0 ..< exp_n {
		ok = q.check_field(diffs, name, exp[i].anchor, act[i].anchor) && ok
		ok = q.check_field(diffs, name, exp[i].mask, act[i].mask) && ok
		ok = q.check_field(diffs, name, exp[i].target, act[i].target) && ok
	}
	return ok
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "rev", e.rev, s.rev)
	ok = q.check_field(diffs, "done", e.done, s.done) && ok
	hist: [3]Exp_Row
	for i in 0 ..< int(s.h.count) {
		r := s.h.rows[i]
		hist[i] = {i64(r.anchor_revision), r.mask, i64(r.target)}
	}
	ok = compare_rows(diffs, "hist", e.hist, e.hist_n, hist, int(s.h.count)) && ok
	ok = compare_rows(diffs, "audit", e.audit, e.audit_n, s.audit, s.audit_n) && ok
	ok = q.check_field(diffs, "disp.count", e.disp_n, s.disp_n) && ok
	if e.disp_n == s.disp_n {
		for i in 0 ..< s.disp_n {
			ok = q.check_field(diffs, "disp.step", e.disp[i].step, s.disp[i].step) && ok
			ok = q.check_field(diffs, "disp.at", e.disp[i].at, s.disp[i].at) && ok
			ok = q.check_field(diffs, "disp.chosen", e.disp[i].chosen, s.disp[i].chosen) && ok
		}
	}
	for i in 0 ..< 3 {
		ok = q.check_field(diffs, "used", e.used[i], s.used[i]) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "modelswitch",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
