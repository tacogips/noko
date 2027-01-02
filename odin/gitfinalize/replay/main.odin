package main

// Replays Quint traces of odin/gitfinalize/model.qnt through the public
// production decisions: select, observe, publish_allowed and adopt. Only the
// decoded action inputs reach production. Expected state comes from the trace.
// Production state is compared with the trace at init and after every step.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import gf ".."

Inp :: struct {
	present:                                                  bool,
	phase, tip, claim:                                        string,
	gen, base, ws, direct, exact, revoked, cancelled, forged: bool,
	epoch:                                                    u64,
}
Action :: struct {
	op:  string,
	inp: Inp,
}
View :: struct {
	phase, tip, claim, decision, reason: string,
	epoch, pubs:                         u64,
	prepared, selected, revoked, cancelled: bool,
}
State :: struct {
	view: View,
}

text :: proc(r: q.Record, name: string) -> (string, q.Decode_Error) {
	return q.expect_string(q.field_value(r, name))
}
number :: proc(r: q.Record, name: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, name), u64)
}
flag :: proc(r: q.Record, name: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, name))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"op", "inp", "s"}) or_return
	v.op = text(row, "op") or_return
	i := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(i, {"present", "phase", "tip", "claim", "gen", "base", "ws", "direct", "exact", "revoked", "cancelled", "forged", "epoch"}) or_return
	v.inp.present = flag(i, "present") or_return
	v.inp.phase = text(i, "phase") or_return
	v.inp.tip = text(i, "tip") or_return
	v.inp.claim = text(i, "claim") or_return
	v.inp.gen = flag(i, "gen") or_return
	v.inp.base = flag(i, "base") or_return
	v.inp.ws = flag(i, "ws") or_return
	v.inp.direct = flag(i, "direct") or_return
	v.inp.exact = flag(i, "exact") or_return
	v.inp.revoked = flag(i, "revoked") or_return
	v.inp.cancelled = flag(i, "cancelled") or_return
	v.inp.forged = flag(i, "forged") or_return
	v.inp.epoch = number(i, "epoch") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (v: View, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(r, {"phase", "tip", "epoch", "claim", "prepared", "selected", "revoked", "cancelled", "pubs", "decision", "reason"}) or_return
	v.phase = text(r, "phase") or_return
	v.tip = text(r, "tip") or_return
	v.claim = text(r, "claim") or_return
	v.decision = text(r, "decision") or_return
	v.reason = text(r, "reason") or_return
	v.epoch = number(r, "epoch") or_return
	v.pubs = number(r, "pubs") or_return
	v.prepared = flag(r, "prepared") or_return
	v.selected = flag(r, "selected") or_return
	v.revoked = flag(r, "revoked") or_return
	v.cancelled = flag(r, "cancelled") or_return
	return
}

START :: View{phase = "Absent", tip = "P", claim = "none", decision = "none", reason = "None"}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" {return false}
	s.view = START
	return true
}

phase_of :: proc(name: string) -> (gf.Phase, bool) {
	switch name {
	case "Absent": return .Absent, true
	case "Pending": return .Pending, true
	case "Conflict": return .Conflict, true
	case "Done": return .Done, true
	}
	return .Absent, false
}

tip_of :: proc(name: string) -> (gf.Tip, bool) {
	switch name {
	case "P": return .Is_P, true
	case "C": return .Is_C, true
	case "Other": return .Other, true
	case "Unknown": return .Unknown, true
	}
	return .Unknown, false
}

// Static enum names. Views outlive the temp allocator, so never allocate here.
name_of :: proc(v: $T) -> string {
	return reflect.enum_string(v)
}

// Fixed synthetic identities. A flag flips exactly the field it names.
P_TEXT :: "1111111111111111111111111111111111111111"
C_TEXT :: "2222222222222222222222222222222222222222"
W_TEXT :: "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
REF_TEXT :: "refs/heads/noko-finalize/main"

make_sink :: proc() -> gf.Sink {
	s, _ := gf.sink_parse(fmt.tprintf("noko-git-v1 %s %s %s %s", W_TEXT, REF_TEXT, P_TEXT, C_TEXT))
	return s
}

guards_of :: proc(i: Inp) -> gf.Guards {
	live := i.claim == "live"
	return gf.Guards{
		owner_valid = live, cursor_valid = live, generation_ok = i.gen, root_ok = i.base, host_ok = i.base,
		binding_ok = i.base, receipt_ok = i.base, workspace_ok = i.ws, ref_direct = i.direct,
		claim_exact = i.exact, revoked = i.revoked, cancelled = i.cancelled,
	}
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	v := &s.view
	phase, pok := phase_of(a.inp.phase)
	tip, tok := tip_of(a.inp.tip)
	switch a.op {
	case "select":
		sink := make_sink()
		req := gf.Request{w = sink.w, ref = sink.ref, ref_len = sink.ref_len, p = sink.p, c = sink.c}
		observed := gf.Generation{run_id = 7, revision = 3, attempt = 1}
		expected := observed
		if !a.inp.gen {observed.digest[0] = 1}
		if !a.inp.ws {req.w[0] = '1'}
		if a.inp.forged {req.p[0] = '3'}
		reason := gf.select(sink, req, expected, observed, true, false, false)
		v.selected = reason == .None
		v.decision = "Select"
		v.reason = name_of(reason)
	case "stage", "prepare", "observe", "conflict", "settle", "replay":
		if !pok || !tok {return false}
		d := gf.observe(a.inp.present, phase, tip)
		v.decision = name_of(d.action)
		v.reason = name_of(d.reason)
		#partial switch d.action {
		case .Start_Intent:
			if a.op == "stage" {v.phase, v.epoch, v.claim = "Pending", 1, "live"}
		case .Send_Cas:
			if a.op == "prepare" {v.prepared = true}
		case .Record_Conflict:
			if a.op == "conflict" {v.phase = "Conflict"}
		case .Settle_Done:
			if a.op == "settle" {v.phase = "Done"}
		}
	case "move":
		v.tip = "Other"
	case "move_c":
		v.tip = "C"
	case "revoke":
		v.revoked = true
	case "cancel":
		v.cancelled = true
	case "crash":
		v.claim, v.prepared = "stale", false
	case "lose_owner":
		v.claim = "stale"
	case "adopt":
		if !pok {return false}
		rec := gf.Record{phase = phase, claim = gf.Claim{epoch = a.inp.epoch}}
		next, reason := gf.adopt(rec, gf.Claim{epoch = a.inp.epoch})
		v.epoch, v.claim, v.decision, v.reason = next, "live", "Adopt", name_of(reason)
	case "commit", "deny":
		// Production alone decides whether the update happens.
		reason := gf.publish_allowed(guards_of(a.inp))
		v.prepared = false
		if reason == .None {
			v.tip, v.decision = "C", "Send_Cas"
			v.pubs += 1
		} else {
			v.decision = "Deny"
		}
		v.reason = name_of(reason)
	case:
		return false
	}
	return true
}

compare :: proc(s: ^State, expected: View, diffs: ^[dynamic]q.Field_Diff) -> bool {
	a := s.view
	ok := true
	ok = q.check_field(diffs, "phase", expected.phase, a.phase) && ok
	ok = q.check_field(diffs, "tip", expected.tip, a.tip) && ok
	ok = q.check_field(diffs, "epoch", expected.epoch, a.epoch) && ok
	ok = q.check_field(diffs, "claim", expected.claim, a.claim) && ok
	ok = q.check_field(diffs, "prepared", expected.prepared, a.prepared) && ok
	ok = q.check_field(diffs, "selected", expected.selected, a.selected) && ok
	ok = q.check_field(diffs, "revoked", expected.revoked, a.revoked) && ok
	ok = q.check_field(diffs, "cancelled", expected.cancelled, a.cancelled) && ok
	ok = q.check_field(diffs, "pubs", expected.pubs, a.pubs) && ok
	ok = q.check_field(diffs, "decision", expected.decision, a.decision) && ok
	ok = q.check_field(diffs, "reason", expected.reason, a.reason) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

main :: proc() {
	driver := q.Driver(State, View, Action){
		name = "gitfinalize", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
}
