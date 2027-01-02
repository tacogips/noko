package main

// ITF replay runner for odin/sessiondiff/sessiondiff.qnt.
//
// Trace text is untrusted data. Every operation name is decoded to an enum and
// every integer is range-checked against the model alphabet, so an unknown
// name or an out-of-range value is a decode fault with a fixed message and no
// trace string reaches production code or a diagnostic.
//
// The lock, writer, capture and pin transitions are mirrored here from the
// design text. The publication decision runs through the production
// sessiondiff.confirm and the report through the production
// sessiondiff.compare over projections built from the model's run codes.
// Actual observables come only from this state. Expected fields are decoded
// on their own, compared and never written into the state.
//
// Targeted mutants build this runner with -define:SD_MUTANT=NAME. Each swaps
// one production decision for a defective one in mutant.odin, and replaying a
// correct trace through it must diverge at the intended observable.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sd ".."

STATE_VARS := [?]string{"inp", "st", "acc"}
INP_FIELDS := [?]string{"op", "side", "arg"}
ST_FIELDS := [?]string {
	"lock", "genL", "genR", "cL", "cR", "chL", "chR",
	"validL", "validR", "replaced", "selfMode",
	"capL", "capR", "snapL", "snapR", "snapChL", "snapChR",
	"secL", "secR", "pubL", "pubR",
	"heldAtFence", "verdict", "published",
	"equal", "compatible", "changed", "added", "removed",
	"revEqual", "revAdded", "revRemoved",
}

MUTANT :: #config(SD_MUTANT, "")
GEN_MAX :: 200

Op :: enum u8 {
	Init, Lock_Shared, Writer_Acquire, Writer_Publish, Writer_Release, Rogue_Edit, Rogue_Replace,
	Corrupt, Capture_Left, Capture_Right, Second_Pass, Fence, Release,
}

Action :: struct {
	op:        Op,
	side, arg: int,
}

// The model state, field for field.
Obs :: struct {
	lock:                                    string,
	gen_l, gen_r, c_l, c_r, ch_l, ch_r:      int,
	valid_l, valid_r, replaced, self_mode:   bool,
	cap_l, cap_r, snap_l, snap_r:            int,
	snap_ch_l, snap_ch_r, sec_l, sec_r:      int,
	pub_l, pub_r:                            int,
	held_at_fence:                           bool,
	verdict:                                 string,
	published, equal, compatible:            bool,
	changed, added, removed:                 int,
	rev_equal:                               bool,
	rev_added, rev_removed:                  int,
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

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi {return 0, fault(detail)}
	return x, nil
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init": return .Init, true
	case "lockShared": return .Lock_Shared, true
	case "writerAcquire": return .Writer_Acquire, true
	case "writerPublish": return .Writer_Publish, true
	case "writerRelease": return .Writer_Release, true
	case "rogueEdit": return .Rogue_Edit, true
	case "rogueReplace": return .Rogue_Replace, true
	case "corrupt": return .Corrupt, true
	case "captureLeft": return .Capture_Left, true
	case "captureRight": return .Capture_Right, true
	case "secondPass": return .Second_Pass, true
	case "fence": return .Fence, true
	case "release": return .Release, true
	}
	return .Init, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil {return {}, e}
	inp, e_inp := q.expect_record(q.field_value(row, "inp"))
	if e_inp != nil {return {}, q.in_field(e_inp, "inp")}
	if e := q.require_exact_fields(inp, INP_FIELDS[:]); e != nil {return {}, q.in_field(e, "inp")}
	name, e_op := q.expect_string(q.field_value(inp, "op"))
	if e_op != nil {return {}, q.in_field(e_op, "op")}
	op, known := decode_op(name)
	if !known {return {}, fault("unknown op")}
	side, e_side := ranged(q.field_value(inp, "side"), 0, 1, "side outside the model alphabet")
	if e_side != nil {return {}, q.in_field(e_side, "side")}
	arg, e_arg := ranged(q.field_value(inp, "arg"), 0, 4, "arg outside the model alphabet")
	if e_arg != nil {return {}, q.in_field(e_arg, "arg")}
	switch op {
	case .Init:
		if side != 0 || arg > 1 {return {}, fault("init takes only its mode")}
	case .Writer_Publish, .Rogue_Edit:
	case .Corrupt:
		if arg != 0 {return {}, fault("action carries an input it does not take")}
	case .Capture_Right:
		if side != 1 || arg != 0 {return {}, fault("capture takes no input")}
	case .Lock_Shared, .Writer_Acquire, .Writer_Release, .Rogue_Replace, .Capture_Left, .Second_Pass, .Fence, .Release:
		if side != 0 || arg != 0 {return {}, fault("action carries an input it does not take")}
	}
	return Action{op = op, side = side, arg = arg}, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "acc")) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	o := &r.obs
	o.lock = q.expect_string(q.field_value(st, "lock")) or_return
	switch o.lock {
	case "free", "writer", "reader":
	case:
		return r, fault("unknown lock")
	}
	o.gen_l = ranged(q.field_value(st, "genL"), 1, GEN_MAX, "genL outside the model alphabet") or_return
	o.gen_r = ranged(q.field_value(st, "genR"), 1, GEN_MAX, "genR outside the model alphabet") or_return
	o.c_l = ranged(q.field_value(st, "cL"), 0, 4, "cL outside the model alphabet") or_return
	o.c_r = ranged(q.field_value(st, "cR"), 0, 4, "cR outside the model alphabet") or_return
	o.ch_l = ranged(q.field_value(st, "chL"), 10, GEN_MAX + 20, "chL outside the model alphabet") or_return
	o.ch_r = ranged(q.field_value(st, "chR"), 20, GEN_MAX + 30, "chR outside the model alphabet") or_return
	o.valid_l = q.expect_bool(q.field_value(st, "validL")) or_return
	o.valid_r = q.expect_bool(q.field_value(st, "validR")) or_return
	o.replaced = q.expect_bool(q.field_value(st, "replaced")) or_return
	o.self_mode = q.expect_bool(q.field_value(st, "selfMode")) or_return
	o.cap_l = ranged(q.field_value(st, "capL"), -1, GEN_MAX, "capL outside the model alphabet") or_return
	o.cap_r = ranged(q.field_value(st, "capR"), -1, GEN_MAX, "capR outside the model alphabet") or_return
	o.snap_l = ranged(q.field_value(st, "snapL"), -1, 4, "snapL outside the model alphabet") or_return
	o.snap_r = ranged(q.field_value(st, "snapR"), -1, 4, "snapR outside the model alphabet") or_return
	o.snap_ch_l = ranged(q.field_value(st, "snapChL"), -1, GEN_MAX + 20, "snapChL outside the model alphabet") or_return
	o.snap_ch_r = ranged(q.field_value(st, "snapChR"), -1, GEN_MAX + 30, "snapChR outside the model alphabet") or_return
	o.sec_l = ranged(q.field_value(st, "secL"), -1, GEN_MAX, "secL outside the model alphabet") or_return
	o.sec_r = ranged(q.field_value(st, "secR"), -1, GEN_MAX, "secR outside the model alphabet") or_return
	o.pub_l = ranged(q.field_value(st, "pubL"), -1, GEN_MAX, "pubL outside the model alphabet") or_return
	o.pub_r = ranged(q.field_value(st, "pubR"), -1, GEN_MAX, "pubR outside the model alphabet") or_return
	o.held_at_fence = q.expect_bool(q.field_value(st, "heldAtFence")) or_return
	o.verdict = q.expect_string(q.field_value(st, "verdict")) or_return
	switch o.verdict {
	case "none", "confirm", "reject":
	case:
		return r, fault("unknown verdict")
	}
	o.published = q.expect_bool(q.field_value(st, "published")) or_return
	o.equal = q.expect_bool(q.field_value(st, "equal")) or_return
	o.compatible = q.expect_bool(q.field_value(st, "compatible")) or_return
	o.changed = ranged(q.field_value(st, "changed"), 0, 2, "changed outside the model alphabet") or_return
	o.added = ranged(q.field_value(st, "added"), 0, 2, "added outside the model alphabet") or_return
	o.removed = ranged(q.field_value(st, "removed"), 0, 2, "removed outside the model alphabet") or_return
	o.rev_equal = q.expect_bool(q.field_value(st, "revEqual")) or_return
	o.rev_added = ranged(q.field_value(st, "revAdded"), 0, 2, "revAdded outside the model alphabet") or_return
	o.rev_removed = ranged(q.field_value(st, "revRemoved"), 0, 2, "revRemoved outside the model alphabet") or_return
	return
}

initial :: proc(self_mode: bool) -> Obs {
	return Obs{
		lock = "free", gen_l = 1, gen_r = 1, ch_l = 10, ch_r = 20, valid_l = true, valid_r = true, self_mode = self_mode,
		cap_l = -1, cap_r = -1, snap_l = -1, snap_r = -1, snap_ch_l = -1, snap_ch_r = -1, sec_l = -1, sec_r = -1,
		pub_l = -1, pub_r = -1, verdict = "none",
	}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	s.obs = initial(action.arg == 1)
	s.accepted = true
	return true
}

side_of :: proc(o: ^Obs, side: int) -> int {
	return 0 if o.self_mode else side
}

bump :: proc(o: ^Obs, side: int, v: int) {
	if side_of(o, side) == 0 {
		o.gen_l += 1
		o.c_l = v
		o.ch_l += 1
	} else {
		o.gen_r += 1
		o.c_r = v
		o.ch_r += 1
	}
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	o := &s.obs
	s.accepted = true
	switch action.op {
	case .Init:
		return false
	case .Lock_Shared:
		if o.lock == "free" {o.lock = "reader"} else {s.accepted = false}
	case .Writer_Acquire:
		if o.lock == "free" {o.lock = "writer"} else {s.accepted = false}
	case .Writer_Publish:
		if o.lock == "writer" {bump(o, action.side, action.arg)} else {s.accepted = false}
	case .Writer_Release:
		if o.lock == "writer" {o.lock = "free"} else {s.accepted = false}
	case .Rogue_Edit:
		bump(o, action.side, action.arg)
	case .Rogue_Replace:
		if o.verdict == "none" {o.replaced = true} else {s.accepted = false}
	case .Corrupt:
		if o.verdict != "none" {
			s.accepted = false
		} else if side_of(o, action.side) == 0 {
			o.valid_l = false
		} else {
			o.valid_r = false
		}
	case .Capture_Left:
		if o.lock == "reader" && o.cap_l < 0 {
			o.cap_l, o.snap_l, o.snap_ch_l = o.gen_l, o.c_l, o.ch_l
		} else {s.accepted = false}
	case .Capture_Right:
		if o.lock == "reader" && o.cap_r < 0 {
			if o.self_mode {
				o.cap_r, o.snap_r, o.snap_ch_r = o.gen_l, o.c_l, o.ch_l
			} else {
				o.cap_r, o.snap_r, o.snap_ch_r = o.gen_r, o.c_r, o.ch_r
			}
		} else {s.accepted = false}
	case .Second_Pass:
		if o.lock == "reader" && o.cap_l >= 0 && o.cap_r >= 0 && o.sec_l < 0 {
			o.sec_l = o.gen_l
			o.sec_r = o.gen_l if o.self_mode else o.gen_r
		} else {s.accepted = false}
	case .Fence:
		if o.sec_l >= 0 && o.verdict == "none" {fence(o)} else {s.accepted = false}
	case .Release:
		if o.lock == "reader" && o.verdict != "none" {o.lock = "free"} else {s.accepted = false}
	}
	return true
}

// The final fence through the production decision and report.
fence :: proc(o: ^Obs) {
	right_valid := o.valid_l if o.self_mode else o.valid_r
	right_gen := o.gen_l if o.self_mode else o.gen_r
	pins := !o.replaced && o.gen_l == o.sec_l && right_gen == o.sec_r
	evidence := sd.Confirmation{
		lock_held = o.lock == "reader", left_valid = o.valid_l, right_valid = right_valid,
		left_stable = o.sec_l == o.cap_l, right_stable = o.sec_r == o.cap_r, pins_ok = pins,
	}
	o.pub_l, o.pub_r = o.gen_l, right_gen
	if decide(evidence) != .Confirm {
		o.verdict = "reject"
		o.held_at_fence = o.lock == "reader"
		return
	}
	o.verdict, o.published, o.held_at_fence = "confirm", true, true
	left, right := project(o.snap_l, o.snap_ch_l), project(o.snap_r, o.snap_ch_r)
	defer free(left)
	defer free(right)
	forward := report(left, right, o.snap_ch_l, o.snap_ch_r)
	reverse := report(right, left, o.snap_ch_r, o.snap_ch_l)
	o.equal, o.compatible = forward.equal, forward.compatible
	o.changed, o.added, o.removed = forward.changed, forward.added, forward.removed
	o.rev_equal, o.rev_added, o.rev_removed = reverse.equal, reverse.added, reverse.removed
}

Counts :: struct {
	equal, compatible:       bool,
	changed, added, removed: int,
}

// One production comparison. Counts are zero for incompatible definitions.
report :: proc(l, r: ^sd.Projection, l_chain, r_chain: int) -> Counts {
	rep, ok := sd.compare(mutant_left(l, r), mutant_right(l, r), context.allocator)
	if !ok {return {}}
	defer sd.report_release(&rep, context.allocator)
	out := Counts{equal = rep.equal, compatible = rep.compatible}
	if rep.compatible {
		out.changed, out.added, out.removed = int(rep.changed), int(rep.added), int(rep.removed)
	}
	out.equal = mutant_equal(out.equal, l_chain, r_chain)
	return out
}

// Rows and flags for each model code. Definitions differ only for code 3,
// the second row exists only for code 4 and the first result differs for 2.
project :: proc(code, chain: int) -> ^sd.Projection {
	p := new(sd.Projection)
	p.definition[0] = 2 if code == 3 else 1
	p.policy = {kind = 1, limit = 8, deadline_ms = 100, stall_ms = 10}
	n := 2 if code == 4 else 1
	for i in 0 ..< n {
		result := u8(2 if (i == 0 && code == 2) else 1)
		p.rows[i] = sd.Row{step = u32(i), state = .Success, attempt = u64(i + 1), issuances = 1, output = {size = 1}}
		p.rows[i].output.hash[0] = mutant_result(result)
	}
	p.row_count = u32(n)
	sd.finish_rows(p)
	last := p.rows[n - 1]
	p.terminal = {cause = .Succeeded, used = u32(n), highest_attempt = u64(n),
		decisive = {present = true, step = last.step, attempt = last.attempt}, sink = last.output}
	// The chain is context only. It is kept out of the projection on purpose.
	p.revision = u64(chain)
	return p
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	// The expected row is an immutable parameter, so read it through a local copy.
	want := expected
	a, e := &s.obs, &want.obs
	ok := q.check_field(diffs, "accepted", want.accepted, s.accepted)
	ok = q.check_field(diffs, "lock", e.lock, a.lock) && ok
	ok = q.check_field(diffs, "genL", e.gen_l, a.gen_l) && ok
	ok = q.check_field(diffs, "genR", e.gen_r, a.gen_r) && ok
	ok = q.check_field(diffs, "cL", e.c_l, a.c_l) && ok
	ok = q.check_field(diffs, "cR", e.c_r, a.c_r) && ok
	ok = q.check_field(diffs, "chL", e.ch_l, a.ch_l) && ok
	ok = q.check_field(diffs, "chR", e.ch_r, a.ch_r) && ok
	ok = q.check_field(diffs, "validL", e.valid_l, a.valid_l) && ok
	ok = q.check_field(diffs, "validR", e.valid_r, a.valid_r) && ok
	ok = q.check_field(diffs, "replaced", e.replaced, a.replaced) && ok
	ok = q.check_field(diffs, "selfMode", e.self_mode, a.self_mode) && ok
	ok = q.check_field(diffs, "capL", e.cap_l, a.cap_l) && ok
	ok = q.check_field(diffs, "capR", e.cap_r, a.cap_r) && ok
	ok = q.check_field(diffs, "snapL", e.snap_l, a.snap_l) && ok
	ok = q.check_field(diffs, "snapR", e.snap_r, a.snap_r) && ok
	ok = q.check_field(diffs, "snapChL", e.snap_ch_l, a.snap_ch_l) && ok
	ok = q.check_field(diffs, "snapChR", e.snap_ch_r, a.snap_ch_r) && ok
	ok = q.check_field(diffs, "secL", e.sec_l, a.sec_l) && ok
	ok = q.check_field(diffs, "secR", e.sec_r, a.sec_r) && ok
	ok = q.check_field(diffs, "pubL", e.pub_l, a.pub_l) && ok
	ok = q.check_field(diffs, "pubR", e.pub_r, a.pub_r) && ok
	ok = q.check_field(diffs, "heldAtFence", e.held_at_fence, a.held_at_fence) && ok
	ok = q.check_field(diffs, "verdict", e.verdict, a.verdict) && ok
	ok = q.check_field(diffs, "published", e.published, a.published) && ok
	ok = q.check_field(diffs, "equal", e.equal, a.equal) && ok
	ok = q.check_field(diffs, "compatible", e.compatible, a.compatible) && ok
	ok = q.check_field(diffs, "changed", e.changed, a.changed) && ok
	ok = q.check_field(diffs, "added", e.added, a.added) && ok
	ok = q.check_field(diffs, "removed", e.removed, a.removed) && ok
	ok = q.check_field(diffs, "revEqual", e.rev_equal, a.rev_equal) && ok
	ok = q.check_field(diffs, "revAdded", e.rev_added, a.rev_added) && ok
	ok = q.check_field(diffs, "revRemoved", e.rev_removed, a.rev_removed) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init: return "init"
	case .Lock_Shared: return "lockShared"
	case .Writer_Acquire: return "writerAcquire"
	case .Writer_Publish: return "writerPublish"
	case .Writer_Release: return "writerRelease"
	case .Rogue_Edit: return "rogueEdit"
	case .Rogue_Replace: return "rogueReplace"
	case .Corrupt: return "corrupt"
	case .Capture_Left: return "captureLeft"
	case .Capture_Right: return "captureRight"
	case .Second_Pass: return "secondPass"
	case .Fence: return "fence"
	case .Release: return "release"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "sessiondiff",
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
