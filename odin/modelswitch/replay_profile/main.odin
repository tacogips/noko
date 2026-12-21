package main

// ITF replay runner for odin/modelswitch/profile.qnt. Each trace row decodes
// its operation and inputs once from `inp` and the expected observables once
// from `s`. Requests run through the production ms.propose_profile (anchored
// at the journal revision this runner tracks), Dispatch choices through
// ms.choose, retries and refusals through the same entry point with the
// exact outcome required, and the model's history and audit are compared with
// the production History after every action. No expected field is copied
// into the runner state. Malformed rows, unknown operations, missing or
// surplus fields and values outside the alphabet are decode faults.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import ms ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"rev", "hist", "audit", "disp", "used", "done"}
INP_FIELDS := [?]string{"op", "ex", "steps", "tg", "sid", "cl"}
ROW_FIELDS := [?]string{"anchor", "steps", "target"}
DISP_FIELDS := [?]string{"step", "at", "chosen", "inclusive", "partial"}

MAX_DISP :: 10
MAX_ROWS :: 3

Action :: struct {
	op:    string,
	ex:    i64,
	steps: ms.Mask,
	tg:    i64,
	sid:   i64,
	cl:    i64,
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
	rev:     i64,
	done:    bool,
	hist:    [MAX_ROWS]Exp_Row,
	hist_n:  int,
	audit:   [MAX_ROWS]Exp_Row,
	audit_n: int,
	disp:    [MAX_DISP]Exp_Disp,
	disp_n:  int,
	used:    [4]bool,
}

State :: struct {
	h:           ms.History,
	cat:         ms.Catalog,
	rev:         i64,
	done:        bool,
	disp:        [MAX_DISP]Exp_Disp,
	disp_n:      int,
	used:        [4]bool,
	audit:       [MAX_ROWS]Exp_Row,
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

// Model step ids 1..3 are production step indices 0..2; the plan is {0, 1}.
step_set :: proc(v: q.Value) -> (m: ms.Mask, err: q.Decode_Error) {
	set := q.expect_set(v) or_return
	if len(set) > 3 {
		return m, fault("too many steps")
	}
	for item in set {
		id := ranged(item, 1, 3, "step outside the model alphabet") or_return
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
	act.tg = ranged(q.field_value(inp, "tg"), 0, 2, "tg outside the model alphabet") or_return
	act.sid = ranged(q.field_value(inp, "sid"), 0, 2, "sid outside the model alphabet") or_return
	act.cl = ranged(q.field_value(inp, "cl"), 0, 1, "cl outside the model alphabet") or_return
	switch act.op {
	case "init", "poll", "reopen", "finish", "stop":
	case "reserve", "dispatch":
		if act.sid < 1 {
			return act, fault("step operation needs a step")
		}
	case "submit", "retry", "reject":
	case:
		return act, fault("unknown op")
	}
	return
}

decode_rows :: proc(v: q.Value, rows: ^[MAX_ROWS]Exp_Row, n: ^int) -> q.Decode_Error {
	list := q.expect_list(v) or_return
	if len(list) > MAX_ROWS {
		return fault("history too long")
	}
	for item, i in list {
		rec := q.expect_record(item) or_return
		q.require_exact_fields(rec, ROW_FIELDS[:]) or_return
		rows[i].anchor = ranged(q.field_value(rec, "anchor"), 0, 9, "anchor outside the model alphabet") or_return
		rows[i].mask = step_set(q.field_value(rec, "steps")) or_return
		rows[i].target = ranged(q.field_value(rec, "target"), 0, 2, "target outside the model alphabet") or_return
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
		e.disp[i].chosen = ranged(q.field_value(rec, "chosen"), 0, 3, "chosen outside the model alphabet") or_return
		_ = ranged(q.field_value(rec, "inclusive"), 0, 3, "inclusive outside the model alphabet") or_return
		_ = ranged(q.field_value(rec, "partial"), 0, 3, "partial outside the model alphabet") or_return
	}
	e.disp_n = len(disp)
	used := q.expect_set(q.field_value(st, "used")) or_return
	for item in used {
		v := ranged(item, 0, 3, "used outside the model alphabet") or_return
		e.used[v] = true
	}
	return
}

// Catalog slots 0, 1 and 2 are claude, codex and agy; the default is codex.
apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "init" {
		return false
	}
	cat, ok := ms.catalog_make({.Agy, .Claude, .Codex}, .Codex)
	if !ok {
		return false
	}
	h, hok := ms.profile_history(cat)
	if !hok {
		return false
	}
	s^ = State{h = h, cat = cat, rev = 1, initialized = true}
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
	case "poll", "reserve", "reopen":
		if s.done || s.rev >= 7 {
			return false
		}
		s.rev += 1
	case "finish", "stop":
		if s.done || s.rev >= 7 {
			return false
		}
		s.rev += 1
		s.done = true
	case "dispatch":
		if s.done || s.rev >= 7 || s.disp_n >= MAX_DISP {
			return false
		}
		s.rev += 1
		t := ms.choose(s.h, u32(act.sid - 1), u64(s.rev))
		if int(t) >= int(s.cat.count) {
			return false
		}
		s.disp[s.disp_n] = {act.sid, s.rev, i64(t)}
		s.disp_n += 1
		s.used[int(t)] = true
	case "submit", "retry", "reject":
		next, res := ms.propose_profile(
			s.h, s.cat, u32(act.ex), act.steps, ms.Target(act.tg), u64(s.rev), {}, plan_mask(), s.done,
		)
		switch act.op {
		case "submit":
			// The model only has a transition for an accepted, new request.
			if res.outcome != .Appended || s.audit_n >= MAX_ROWS {
				return false
			}
			s.h = next
			s.audit[s.audit_n] = {i64(s.rev), act.steps, act.tg}
			s.audit_n += 1
		case "retry":
			// Exact retry: the original result and no write.
			if res.outcome != .Duplicate || next != s.h {
				return false
			}
		case "reject":
			if res.outcome != .Refused || next != s.h {
				return false
			}
		}
	case:
		return false
	}
	return true
}

compare_rows :: proc(
	diffs: ^[dynamic]q.Field_Diff, name: string, exp: [MAX_ROWS]Exp_Row, exp_n: int, act: [MAX_ROWS]Exp_Row, act_n: int,
) -> bool {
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
	hist: [MAX_ROWS]Exp_Row
	for i in 0 ..< int(s.h.count) {
		if i >= MAX_ROWS {
			break
		}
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
	for i in 0 ..< 4 {
		ok = q.check_field(diffs, "used", e.used[i], s.used[i]) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "modelswitch-profile",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
