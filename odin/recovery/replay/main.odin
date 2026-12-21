package main

// ITF replay runner for odin/recovery/model.qnt. Every row decodes its
// operation and inputs once from `inp` and the expected observables once
// from `s`. Operations run through the production recovery.prepare with a
// synthetic scheduler view and committed candidates, exactly as a host would
// adopt them. Time is the model tick scaled to 1000 ms. No expected field is
// copied into the runner state; compare reads the engine through inspect and
// its attempt rows. Malformed rows, unknown operations, missing or surplus
// fields and values outside the model alphabet are decode faults.

import "core:mem"
import "core:os"
import fr "../../flowrun"
import rs "../../runstate"
import q "../../../vendor/raven/quint-odin"
import rec ".."

STATE_VARS := [?]string{"s", "inp"}
INP_FIELDS := [?]string{"op", "bytes", "rev", "sess"}
S_FIELDS := [?]string{
	"now", "phase", "cause", "next", "used", "attempts", "launches", "local_n", "prov_n",
	"nudges", "nst", "lp", "nclaim", "ndel", "late", "pend", "zero", "unrep", "stopr", "plan",
	"last_res", "last_bytes", "last_in", "cur_usage", "st_launched",
}

TICK :: 1000
START :: 1000

// Bounds of odin/recovery/model.qnt; the replay alphabet derives from them.
MODEL_LIMIT :: 10
MODEL_DEADLINE :: 8
MODEL_NCAP :: 1
MODEL_RCAP :: 1
MODEL_MAX_ATTEMPTS :: 5

Action :: struct {
	op: string,
	bytes, rev, sess: i64,
}

Expected :: struct {
	now, used, attempts, launches, local_n, prov_n, nudges, late, pend, zero, unrep: i64,
	phase, cause, next, nst: string,
}

Rig :: struct {
	e, s: ^rec.Engine,
	sched: fr.Sched,
	active: [1]rs.Active,
	head, now, rid, ref, attempt: u64,
	session: rec.Session,
	teardown: rec.Teardown,
}

State :: struct {
	rig: ^Rig,
	inited: bool,
}

identity :: proc() -> rs.Identity {
	return rs.Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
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
	act.bytes = ranged(q.field_value(inp, "bytes"), 0, MODEL_LIMIT + 1, "bytes outside the model alphabet") or_return
	act.rev = ranged(q.field_value(inp, "rev"), 0, 3, "rev outside the model alphabet") or_return
	act.sess = ranged(q.field_value(inp, "sess"), 0, 1, "sess outside the model alphabet") or_return
	switch act.op {
	case "init", "adv", "start", "start_late", "beat", "work", "tick", "delivered", "failed_n",
	     "unknown_n", "expire", "cancel", "complete_ok", "complete_fail", "complete_refused",
	     "complete_abort", "late", "fence_ok", "fence_bad", "usage_zero", "usage_none":
	case "claim", "retry":
		if act.bytes < 1 || act.rev < 1 {
			return act, fault("launch needs bytes and revision")
		}
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.now = ranged(q.field_value(st, "now"), 0, MODEL_DEADLINE, "now outside the model alphabet") or_return
	e.used = ranged(q.field_value(st, "used"), 0, MODEL_RCAP, "used outside the model alphabet") or_return
	e.attempts = ranged(q.field_value(st, "attempts"), 0, MODEL_MAX_ATTEMPTS, "attempts outside the model alphabet") or_return
	e.launches = ranged(q.field_value(st, "launches"), 0, MODEL_MAX_ATTEMPTS, "launches outside the model alphabet") or_return
	e.local_n = ranged(q.field_value(st, "local_n"), 0, MODEL_MAX_ATTEMPTS, "local_n outside the model alphabet") or_return
	e.prov_n = ranged(q.field_value(st, "prov_n"), 0, MODEL_MAX_ATTEMPTS, "prov_n outside the model alphabet") or_return
	e.nudges = ranged(q.field_value(st, "nudges"), 0, MODEL_NCAP, "nudges outside the model alphabet") or_return
	e.late = ranged(q.field_value(st, "late"), 0, 99, "late outside the model alphabet") or_return
	e.pend = ranged(q.field_value(st, "pend"), 0, MODEL_MAX_ATTEMPTS, "pend outside the model alphabet") or_return
	e.zero = ranged(q.field_value(st, "zero"), 0, MODEL_MAX_ATTEMPTS, "zero outside the model alphabet") or_return
	e.unrep = ranged(q.field_value(st, "unrep"), 0, MODEL_MAX_ATTEMPTS, "unrep outside the model alphabet") or_return
	e.phase = q.expect_string(q.field_value(st, "phase")) or_return
	e.cause = q.expect_string(q.field_value(st, "cause")) or_return
	e.next = q.expect_string(q.field_value(st, "next")) or_return
	e.nst = q.expect_string(q.field_value(st, "nst")) or_return
	return
}

rig_reserve :: proc(r: ^Rig) -> rs.Key {
	r.attempt += 1
	r.sched.used += 1
	t := fr.Ticket{run_id = 7, serial = r.sched.used}
	key := rs.Key{identity = identity(), ticket = t, attempt = r.attempt}
	r.sched.live[0], r.sched.live_n = t, 1
	r.active[0] = rs.Active{key = key, phase = .Reserved, reservation_revision = 2}
	return key
}

rig_make :: proc() -> ^Rig {
	r := new(Rig)
	r.e, r.s = new(rec.Engine), new(rec.Engine)
	layers: [4]rec.Layer
	layers[0].check_s = {true, 1}
	layers[0].stall_s = {true, 2}
	layers[0].grace_s = {true, 1}
	layers[0].max_nudges = {true, MODEL_NCAP}
	layers[0].max_replacements = {true, MODEL_RCAP}
	layers[0].final_limit = {true, MODEL_LIMIT}
	p, st := rec.resolve_policy(layers)
	if st != .Ok {return nil}
	h := rs.Header{identity = identity(), limit = 200, start_ms = START, deadline_ms = MODEL_DEADLINE * TICK}
	r.now, r.head, r.rid, r.ref = START, 10, 100, 1000
	r.sched = fr.Sched{admitted = true, run_id = 7, limit = 200, phase = .Running}
	r.session = rec.Session{.Live_Conversational, 9}
	first := rig_reserve(r)
	if rec.init(r.e, h, p, first, r.head, r.now) != .Ok {return nil}
	return r
}

rig_free :: proc(r: ^Rig) {
	if r == nil {return}
	free(r.e)
	free(r.s)
	free(r)
}

apply :: proc(r: ^Rig, req: rec.Request, cancel := false) -> bool {
	v := rec.View{
		identity = identity(), head_revision = r.head, route = 5, sched = &r.sched,
		active = r.active[:], session = r.session, teardown = r.teardown,
	}
	res := rec.prepare(r.e, r.s, r.e.revision, &v, rs.Sample{now_ms = r.now, cancel = cancel}, req)
	if !res.committed {return false}
	r.e^ = r.s^
	r.head += 1
	return true
}

next_id :: proc(r: ^Rig) -> u64 {
	r.rid += 1
	return r.rid
}

auth_for :: proc(r: ^Rig, id: u64, key: rs.Key, input: u64) -> rec.Auth {
	r.ref += 2
	return rec.Auth{request = id, key = key, input_rev = input, route = 5, revision = r.head, grant_ref = r.ref, charge_ref = r.ref + 1, units = 10, limit = 200}
}

last_key :: proc(r: ^Rig) -> (rs.Key, int) {
	if r.e.attempt_n == 0 {return {}, -1}
	i := int(r.e.attempt_n) - 1
	return r.e.attempts[i].key, i
}

launched_key :: proc(r: ^Rig) -> (rs.Key, bool) {
	for i := int(r.e.attempt_n) - 1; i >= 0; i -= 1 {
		if r.e.attempts[i].launches > 0 {return r.e.attempts[i].key, true}
	}
	return {}, false
}

step_req :: proc(r: ^Rig, op: rec.Op) -> (req: rec.Request, ok: bool) {
	key, i := last_key(r)
	if i < 0 {return {}, false}
	return rec.Request{id = next_id(r), op = op, key = key, seq = r.e.attempts[i].last_seq + 1}, true
}

apply_init :: proc(s: ^State, act: Action) -> bool {
	if act.op != "init" {return false}
	s.rig = rig_make()
	s.inited = s.rig != nil
	return s.inited
}

cleanup :: proc(s: ^State) {
	rig_free(s.rig)
	s.rig = nil
}

launch_op :: proc(r: ^Rig, act: Action, op: rec.Op) -> bool {
	key: rs.Key
	req := rec.Request{id = next_id(r), op = op, input_rev = u64(act.rev), final_bytes = u64(act.bytes)}
	if op == .Claim && r.e.attempt_n == 0 {
		key = r.e.first
	} else {
		key = rig_reserve(r)
		if op == .Retry {
			prior, i := last_key(r)
			if i < 0 {return false}
			req.parent = prior
		}
	}
	req.key = key
	req.auth = auth_for(r, req.id, key, req.input_rev)
	if !apply(r, req) {return false}
	// A launch that went out is dispatched by the host before it observes it.
	if r.e.attempt_n > 0 {
		last := r.e.attempts[r.e.attempt_n - 1]
		if last.key == key && last.phase == .Claimed {r.active[0].phase = .Dispatched}
	}
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.inited {return false}
	r := s.rig
	switch act.op {
	case "init": return false
	case "adv":
		r.now += TICK
		return true
	case "claim": return launch_op(r, act, .Claim)
	case "retry": return launch_op(r, act, .Retry)
	case "start", "start_late":
		req, ok := step_req(r, .Start)
		return ok && apply(r, req)
	case "beat":
		req, ok := step_req(r, .Heartbeat)
		return ok && apply(r, req)
	case "work":
		req, ok := step_req(r, .Progress)
		req.progress = .Tool
		return ok && apply(r, req)
	case "tick":
		key, i := last_key(r)
		if i < 0 {return false}
		r.session = rec.Session{.Absent, 0}
		if act.sess == 1 {r.session = rec.Session{.Live_Conversational, 9}}
		id := next_id(r)
		req := rec.Request{id = id, op = .Tick}
		req.auth = auth_for(r, id, key, r.e.attempts[i].input_rev)
		return apply(r, req)
	case "expire", "cancel":
		req := rec.Request{id = next_id(r), op = .Tick}
		return apply(r, req, cancel = act.op == "cancel")
	case "delivered", "failed_n", "unknown_n":
		key, i := last_key(r)
		if i < 0 {return false}
		n := rec.Nudge_Result.Delivered
		if act.op == "failed_n" {n = .Failed}
		if act.op == "unknown_n" {n = .Unknown}
		req := rec.Request{id = next_id(r), op = .Nudge_Result, key = key, ordinal = r.e.attempts[i].nudges, nudge = n}
		return apply(r, req)
	case "complete_ok", "complete_fail", "complete_refused", "complete_abort", "late":
		req, ok := step_req(r, .Complete)
		if !ok {return false}
		switch act.op {
		case "complete_ok", "late": req.outcome = .Success
		case "complete_fail": req.outcome = .Failed
		case "complete_refused": req.outcome = .Refused
		case: req.outcome = .Cancelled
		}
		return apply(r, req)
	case "fence_ok", "fence_bad":
		key, i := last_key(r)
		if i < 0 {return false}
		r.teardown = rec.Teardown{key = key, exited = true, joined = true, retired = true, effects = .None_Outstanding}
		if act.op == "fence_bad" {r.teardown.effects = .Unknown}
		return apply(r, rec.Request{id = next_id(r), op = .Stop_Confirmed, key = key})
	case "usage_zero", "usage_none":
		key, ok := launched_key(r)
		if !ok {return false}
		req := rec.Request{id = next_id(r), op = .Usage, key = key}
		if act.op == "usage_zero" {req.cost = rec.Cost{true, 0}}
		return apply(r, req)
	}
	return false
}

cause_name :: proc(c: rec.Cause) -> string {
	switch c {
	case .None: return "none"
	case .Succeeded: return "succeeded"
	case .Cancelled: return "cancelled"
	case .Timeout: return "timeout"
	case .Stalled: return "stalled"
	case .Uncertain: return "uncertain"
	case .Exhausted: return "exhausted"
	case .Internal: return "internal"
	}
	return "?"
}

next_name :: proc(n: rec.Next) -> string {
	switch n {
	case .None: return "none"
	case .Rerun: return "rerun"
	case .Handover: return "handover"
	case .Explicit: return "explicit"
	}
	return "?"
}

phase_name :: proc(p: rec.Phase) -> string {
	switch p {
	case .Claimed: return "claimed"
	case .Started: return "started"
	case .Stopping: return "stopping"
	case .None, .Fenced, .Closed: return "none"
	}
	return "?"
}

nst_name :: proc(n: rec.Nudge_State) -> string {
	switch n {
	case .Free: return "none"
	case .Claimed: return "claimed"
	case .Delivered: return "delivered"
	case .Failed: return "failed"
	case .Answered: return "answered"
	}
	return "?"
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	r := s.rig
	sum := rec.inspect(r.e)
	live := "none"
	if sum.live >= 0 {live = phase_name(r.e.attempts[sum.live].phase)}
	nudges: u32
	nst := "none"
	late: u32
	for i in 0 ..< int(r.e.attempt_n) {late += r.e.attempts[i].late_results}
	if r.e.attempt_n > 0 {
		a := r.e.attempts[r.e.attempt_n - 1]
		nudges = a.nudges
		if a.nudges > 0 {nst = nst_name(r.e.nudges[r.e.attempt_n - 1][a.nudges - 1].state)}
	}
	ok := q.check_field(diffs, "now", e.now, i64(r.now - START) / TICK)
	ok = q.check_field(diffs, "phase", e.phase, live) && ok
	ok = q.check_field(diffs, "cause", e.cause, cause_name(sum.cause)) && ok
	ok = q.check_field(diffs, "next", e.next, next_name(sum.next)) && ok
	ok = q.check_field(diffs, "used", e.used, i64(sum.allowance_used)) && ok
	ok = q.check_field(diffs, "attempts", e.attempts, i64(sum.attempts)) && ok
	ok = q.check_field(diffs, "launches", e.launches, i64(sum.totals.launches)) && ok
	ok = q.check_field(diffs, "local_n", e.local_n, i64(sum.totals.local_overflows)) && ok
	ok = q.check_field(diffs, "prov_n", e.prov_n, i64(sum.totals.provider_overflows)) && ok
	ok = q.check_field(diffs, "nudges", e.nudges, i64(nudges)) && ok
	ok = q.check_field(diffs, "nst", e.nst, nst) && ok
	ok = q.check_field(diffs, "late", e.late, i64(late)) && ok
	ok = q.check_field(diffs, "pend", e.pend, i64(sum.totals.pending_n)) && ok
	ok = q.check_field(diffs, "zero", e.zero, i64(sum.totals.zero_n)) && ok
	ok = q.check_field(diffs, "unrep", e.unrep, i64(sum.totals.unreported_n)) && ok
	ok = q.check_field(diffs, "valid", true, rec.validate(r.e)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "recovery",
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
