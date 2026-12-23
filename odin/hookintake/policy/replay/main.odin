package main

// ITF replay runner for odin/hookintake/policy/intake.qnt.
//
// Trace text is untrusted data. Every operation name is decoded to an enum and
// every integer is range-checked against the model alphabet, so an unknown name
// or an out-of-range value is a decode fault with a fixed message.
//
// The runner rebuilds each state from the recorded inputs alone. Lock, key,
// slot and receipt bookkeeping is mirrored here from the design text. Every
// decision runs through the production procedures of odin/hookintake/policy:
// gate_decide, admit_decide, admit_effects, admit_status and checkpoint_decide.
// The writes follow the production effect counts, not the verdict names.
// Expected fields are decoded on their own, compared and never written into the
// state. After every step the runner compares the verdict, the effect counts,
// the status code, the receipt, the lock owner and, for both sources, the four
// replay keys, both outcome slots, the delivery cursor and the intake
// checkpoint.
//
// Targeted mutants build this runner with -define:HOOK_MUTANT=NAME. Each swaps
// one production decision for a defective one in mutant.odin, and replaying a
// correct trace through it must diverge.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../../vendor/raven/quint-odin"
import policy ".."

STATE_VARS := [?]string{"inp", "st", "acc"}
INP_FIELDS := [?]string{"op", "owner", "src", "key", "rid", "dig", "auth", "scope", "fresh", "fetched", "sup", "canc", "late", "crash", "flag"}
ST_FIELDS := [?]string{"a", "b", "lock", "res", "ek", "eo", "ep", "ed", "ec", "code", "rcpt"}
SRC_FIELDS := [?]string{"k1", "k2", "k3", "k4", "o1", "o2", "cur", "ck", "bad"}
SLOT_FIELDS := [?]string{"rid", "dig", "ph"}
SRC_NAMES := [?]string{"a", "b"}

// Quotas of the model. The store never lowers a stored quota.
KEY_QUOTA :: 3
OUTCOME_QUOTA :: 2

Op :: enum u8 {
	Init, Request, Hold, Release, Ack, Tamper, Open,
}

Action :: struct {
	op:                                   Op,
	owner, src, key, rid, dig:            int,
	auth, scope, fresh, fetched, sup:     bool,
	canc, late:                           bool,
	crash, flag:                          int,
}

Slot :: struct {
	rid, dig, ph: int,
}

Src :: struct {
	keys:         [4]int,
	outs:         [2]Slot,
	cur, ck, bad: int,
}

Obs :: struct {
	src:                                    [2]Src,
	lock:                                   int,
	res:                                    string,
	ek, eo, ep, ed, ec, code, rcpt:         int,
}

State :: struct {
	obs:      Obs,
	accepted: bool,
}

Expected :: struct {
	accepted: bool,
	obs:      Obs,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

field_int :: proc(rec: q.Record, name: string, lo, hi: int) -> (v: int, err: q.Decode_Error) {
	x, bad := q.expect_int(q.field_value(rec, name), int)
	if bad != nil {return 0, q.in_field(bad, name)}
	if x < lo || x > hi {return 0, q.in_field(fault("outside the model alphabet"), name)}
	return x, nil
}

field_bool :: proc(rec: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	x, bad := q.expect_bool(q.field_value(rec, name))
	if bad != nil {return false, q.in_field(bad, name)}
	return x, nil
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init": return .Init, true
	case "request": return .Request, true
	case "hold": return .Hold, true
	case "release": return .Release, true
	case "ack": return .Ack, true
	case "tamper": return .Tamper, true
	case "open": return .Open, true
	}
	return .Init, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp, e_inp := q.expect_record(q.field_value(row, "inp"))
	if e_inp != nil {return {}, q.in_field(e_inp, "inp")}
	if e_fields := q.require_exact_fields(inp, INP_FIELDS[:]); e_fields != nil {return {}, q.in_field(e_fields, "inp")}
	name, e_op := q.expect_string(q.field_value(inp, "op"))
	if e_op != nil {return {}, q.in_field(e_op, "op")}
	op, known := decode_op(name)
	if !known {return {}, fault("unknown op")}
	out.op = op
	out.owner = field_int(inp, "owner", 0, 1) or_return
	out.src = field_int(inp, "src", 0, 1) or_return
	out.key = field_int(inp, "key", 0, 4) or_return
	out.rid = field_int(inp, "rid", 0, 3) or_return
	out.dig = field_int(inp, "dig", 0, 2) or_return
	out.auth = field_bool(inp, "auth") or_return
	out.scope = field_bool(inp, "scope") or_return
	out.fresh = field_bool(inp, "fresh") or_return
	out.fetched = field_bool(inp, "fetched") or_return
	out.sup = field_bool(inp, "sup") or_return
	out.canc = field_bool(inp, "canc") or_return
	out.late = field_bool(inp, "late") or_return
	out.crash = field_int(inp, "crash", 0, 2) or_return
	out.flag = field_int(inp, "flag", 0, 2) or_return
	plain := out.key == 0 && out.rid == 0 && out.dig == 0 && out.crash == 0
	switch op {
	case .Init:
	case .Request:
		if out.key < 1 || out.rid < 1 || out.dig < 1 || out.flag != 0 {return {}, fault("request input outside its alphabet")}
	case .Hold, .Release, .Ack:
		if !plain || out.flag != 0 {return {}, fault("lock input outside its alphabet")}
	case .Tamper:
		if !plain {return {}, fault("tamper input outside its alphabet")}
	case .Open:
		if !plain || out.flag > 1 {return {}, fault("open input outside its alphabet")}
	}
	return out, nil
}

decode_slot :: proc(v: q.Value) -> (s: Slot, err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, SLOT_FIELDS[:]) or_return
	s.rid = field_int(rec, "rid", 0, 3) or_return
	s.dig = field_int(rec, "dig", 0, 2) or_return
	s.ph = field_int(rec, "ph", 0, 3) or_return
	return
}

decode_src :: proc(v: q.Value) -> (x: Src, err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, SRC_FIELDS[:]) or_return
	x.keys[0] = field_int(rec, "k1", 0, 2) or_return
	x.keys[1] = field_int(rec, "k2", 0, 2) or_return
	x.keys[2] = field_int(rec, "k3", 0, 2) or_return
	x.keys[3] = field_int(rec, "k4", 0, 2) or_return
	x.outs[0] = decode_slot(q.field_value(rec, "o1")) or_return
	x.outs[1] = decode_slot(q.field_value(rec, "o2")) or_return
	x.cur = field_int(rec, "cur", 0, 3) or_return
	x.ck = field_int(rec, "ck", 0, 3) or_return
	x.bad = field_int(rec, "bad", 0, 2) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "acc")) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	o := &r.obs
	o.src[0] = decode_src(q.field_value(st, "a")) or_return
	o.src[1] = decode_src(q.field_value(st, "b")) or_return
	o.lock = field_int(st, "lock", -1, 1) or_return
	o.res = q.expect_string(q.field_value(st, "res")) or_return
	o.ek = field_int(st, "ek", 0, 1) or_return
	o.eo = field_int(st, "eo", 0, 1) or_return
	o.ep = field_int(st, "ep", 0, 1) or_return
	o.ed = field_int(st, "ed", 0, 1) or_return
	o.ec = field_int(st, "ec", 0, 1) or_return
	o.code = field_int(st, "code", 0, 599) or_return
	o.rcpt = field_int(st, "rcpt", 0, 2) or_return
	return
}

initial :: proc() -> Obs {
	return Obs{lock = -1, res = "init"}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	s.obs = initial()
	s.accepted = true
	return true
}

key_count :: proc(x: ^Src) -> int {
	n := 0
	for k in x.keys {
		if k != 0 {n += 1}
	}
	return n
}

out_count :: proc(x: ^Src) -> int {
	n := 0
	for o in x.outs {
		if o.ph != 0 {n += 1}
	}
	return n
}

pending_count :: proc(x: ^Src) -> int {
	n := 0
	for o in x.outs {
		if o.ph == 1 {n += 1}
	}
	return n
}

// One-based slot of the outcome with this relay ID, zero when none.
find_relay :: proc(x: ^Src, rid: int) -> int {
	for o, i in x.outs {
		if o.ph != 0 && o.rid == rid {return i + 1}
	}
	return 0
}

pending_slot :: proc(x: ^Src) -> int {
	for o, i in x.outs {
		if o.ph == 1 {return i + 1}
	}
	return 0
}

// Records a result and clears every effect field. The caller fills the
// effects of a committed admission afterwards.
done :: proc(s: ^State, res: string, ok: bool) {
	o := &s.obs
	o.res = res
	o.ek, o.eo, o.ep, o.ed, o.ec, o.code, o.rcpt = 0, 0, 0, 0, 0, 0, 0
	s.accepted = ok
}

admit_slug :: proc(v: policy.Admit_Verdict) -> string {
	switch v {
	case .Accept: return "accept"
	case .Dead_Letter: return "dead_letter"
	case .Duplicate: return "duplicate"
	case .Duplicate_Dead: return "duplicate_dead"
	case .Alias: return "alias"
	case .Alias_Dead: return "alias_dead"
	case .Conflict: return "conflict"
	case .Pressure: return "pressure"
	case .Exhausted: return "exhausted"
	case .Cancel: return "cancel"
	case .Invalid: return "invalid"
	}
	return "invalid"
}

// Applies exactly the effect counts the policy returned. A new outcome takes
// the next intake sequence and moves the checkpoint with it. An alias binds
// one more key to the existing outcome. Intake moves the delivery cursor by
// the effect count, which is zero in production.
commit_effects :: proc(x: ^Src, e: policy.Effects, key, rid, dig, count, relay_slot: int) {
	if e.new_outcomes > 0 {
		seq := count + 1
		if seq <= OUTCOME_QUOTA {
			ph := 3 if e.new_dead > 0 else 1
			x.outs[seq - 1] = Slot{rid = rid, dig = dig, ph = ph}
			x.keys[key - 1] = seq
			x.ck = seq
		}
	} else if e.new_keys > 0 && relay_slot != 0 {
		x.keys[key - 1] = relay_slot
	}
	x.cur += int(e.cursor_moves)
}

step_request :: proc(s: ^State, a: Action) {
	o := &s.obs
	gate := decide_gate(policy.Request_Facts{
		authenticated = a.auth, instance_ok = a.scope, source_ok = a.scope, scope_ok = a.scope,
		kind_supported = a.sup, fetched = a.fetched, fresh = a.fresh, cancelled = a.canc,
	})
	switch gate {
	case .Proceed:
	case .Drop_Fetched:
		done(s, "drop_fetched", true)
		o.code = int(policy.Status.Dropped)
		return
	case .Unauthorized:
		done(s, "unauthorized", false)
		return
	case .Forbidden:
		done(s, "forbidden", false)
		return
	case .Stale:
		done(s, "stale", false)
		return
	case .Cancel:
		done(s, "cancel_gate", false)
		return
	}
	if o.lock != -1 && o.lock != a.owner {
		done(s, "busy", false)
		return
	}
	x := &o.src[a.src]
	count := out_count(x)
	highest := (count + 1) if x.bad == 2 else count
	switch decide_checkpoint(i64(x.ck), i64(count), i64(highest)) {
	case .Ahead, .Hole:
		o.lock = -1
		done(s, "corrupt", false)
		return
	case .Lagging:
		x.ck = count
	case .Equal:
	}
	replay_slot := x.keys[a.key - 1]
	relay_slot := find_relay(x, a.rid)
	row_replay, row_relay: Slot
	if replay_slot != 0 {row_replay = x.outs[replay_slot - 1]}
	if relay_slot != 0 {row_relay = x.outs[relay_slot - 1]}
	verdict := decide_admit(policy.Admit_Facts{
		replay_found = replay_slot != 0,
		replay_same = replay_slot != 0 && row_replay.rid == a.rid && row_replay.dig == a.dig,
		replay_dead = replay_slot != 0 && row_replay.ph == 3,
		relay_found = relay_slot != 0,
		relay_same = relay_slot != 0 && row_relay.dig == a.dig,
		relay_dead = relay_slot != 0 && row_relay.ph == 3,
		keys = i64(key_count(x)), key_quota = KEY_QUOTA,
		outcomes = i64(count), outcome_quota = OUTCOME_QUOTA,
		cursor = i64(x.cur), next_position = i64(x.cur + 1),
		unsettled = pending_count(x) > 0, intake_seq = i64(count),
		kind_supported = a.sup, cancelled = a.late,
	})
	effects := decide_effects(verdict, a.crash)
	status := int(policy.admit_status(verdict))
	receipt := 0
	#partial switch verdict {
	case .Accept, .Dead_Letter: receipt = count + 1
	case .Duplicate, .Duplicate_Dead: receipt = replay_slot
	case .Alias, .Alias_Dead: receipt = relay_slot
	}
	o.lock = -1
	commit_effects(x, effects, a.key, a.rid, a.dig, count, relay_slot)
	if a.crash == 1 {
		done(s, "crash_before", false)
		return
	}
	done(s, admit_slug(verdict), a.crash == 0 && status >= 200 && status < 300)
	o.ek, o.eo, o.ep, o.ed, o.ec = int(effects.new_keys), int(effects.new_outcomes), int(effects.new_pending), int(effects.new_dead), int(effects.cursor_moves)
	o.code, o.rcpt = status, receipt
}

step_hold :: proc(s: ^State, a: Action) {
	if s.obs.lock != -1 {
		done(s, "busy", false)
		return
	}
	s.obs.lock = a.owner
	done(s, "locked", true)
}

step_release :: proc(s: ^State, a: Action) {
	if s.obs.lock != a.owner {
		done(s, "idle", false)
		return
	}
	s.obs.lock = -1
	done(s, "released", true)
}

step_ack :: proc(s: ^State, a: Action) {
	o := &s.obs
	x := &o.src[a.src]
	if o.lock != -1 && o.lock != a.owner {
		done(s, "busy", false)
		return
	}
	p := pending_slot(x)
	if p == 0 {
		done(s, "not_pending", false)
		return
	}
	x.outs[p - 1].ph = 2
	x.cur += 1
	done(s, "confirm", true)
}

step_tamper :: proc(s: ^State, a: Action) {
	x := &s.obs.src[a.src]
	if x.bad != 0 {
		done(s, "idle", false)
		return
	}
	switch a.flag {
	case 0:
		if x.ck <= 0 {
			done(s, "idle", false)
			return
		}
		x.ck -= 1
	case 1:
		x.ck = out_count(x) + 1
		x.bad = 1
	case:
		x.bad = 2
	}
	done(s, "tamper", true)
}

step_open :: proc(s: ^State, a: Action) {
	o := &s.obs
	x := &o.src[a.src]
	count := out_count(x)
	highest := (count + 1) if x.bad == 2 else count
	switch decide_checkpoint(i64(x.ck), i64(count), i64(highest)) {
	case .Ahead, .Hole:
		done(s, "refused", false)
	case .Equal:
		done(s, "equal", true)
	case .Lagging:
		if a.flag != 1 {
			done(s, "stale", true)
			return
		}
		if o.lock != -1 && o.lock != a.owner {
			done(s, "busy", false)
			return
		}
		x.ck = count
		done(s, "repaired", true)
	}
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init: return false
	case .Request: step_request(s, a)
	case .Hold: step_hold(s, a)
	case .Release: step_release(s, a)
	case .Ack: step_ack(s, a)
	case .Tamper: step_tamper(s, a)
	case .Open: step_open(s, a)
	}
	return true
}

src_text :: proc(x: Src) -> string {
	return fmt.tprintf("keys=%v o1=%v o2=%v cur=%d ck=%d bad=%d", x.keys, x.outs[0], x.outs[1], x.cur, x.ck, x.bad)
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	want := expected
	a, e := &s.obs, &want.obs
	ok := q.check_field(diffs, "acc", want.accepted, s.accepted)
	ok = q.check_field(diffs, "res", e.res, a.res) && ok
	ok = q.check_field(diffs, "ek", e.ek, a.ek) && ok
	ok = q.check_field(diffs, "eo", e.eo, a.eo) && ok
	ok = q.check_field(diffs, "ep", e.ep, a.ep) && ok
	ok = q.check_field(diffs, "ed", e.ed, a.ed) && ok
	ok = q.check_field(diffs, "ec", e.ec, a.ec) && ok
	ok = q.check_field(diffs, "code", e.code, a.code) && ok
	ok = q.check_field(diffs, "rcpt", e.rcpt, a.rcpt) && ok
	for name, i in SRC_NAMES {
		ok = q.check_field(diffs, name, src_text(e.src[i]), src_text(a.src[i])) && ok
	}
	ok = q.check_field(diffs, "lock", e.lock, a.lock) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init: return "init"
	case .Request: return "request"
	case .Hold: return "hold"
	case .Release: return "release"
	case .Ack: return "ack"
	case .Tamper: return "tamper"
	case .Open: return "open"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "intake",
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
