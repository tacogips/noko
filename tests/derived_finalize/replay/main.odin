package main

// Replays Quint traces of tests/derived_finalize/model.qnt through the public
// production decisions: derived_eligible, derived_publish_allowed, observe and
// adopt. Only decoded action inputs reach production. Expected state comes from
// the trace and is compared at init and after every step.

import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import gf "../../../odin/gitfinalize"

Inp :: struct {
	ident, policy, lineage, repo, grant, parent_grant, supported: bool,
	present:                                                      bool,
	phase, tip, claim:                                            string,
	epoch:                                                        u64,
}
Action :: struct {
	op:  string,
	inp: Inp,
}
View :: struct {
	phase, tip, claim, decision, reason: string,
	child, epoch, pubs:                  u64,
	prepared, eligible:                  bool,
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
	q.require_exact_fields(i, {"ev", "present", "phase", "tip", "claim", "epoch"}) or_return
	e := q.expect_record(q.field_value(i, "ev")) or_return
	q.require_exact_fields(e, {"ident", "policy", "lineage", "repo", "grant", "parentGrant", "supported"}) or_return
	v.inp.ident = flag(e, "ident") or_return
	v.inp.policy = flag(e, "policy") or_return
	v.inp.lineage = flag(e, "lineage") or_return
	v.inp.repo = flag(e, "repo") or_return
	v.inp.grant = flag(e, "grant") or_return
	v.inp.parent_grant = flag(e, "parentGrant") or_return
	v.inp.supported = flag(e, "supported") or_return
	v.inp.present = flag(i, "present") or_return
	v.inp.phase = text(i, "phase") or_return
	v.inp.tip = text(i, "tip") or_return
	v.inp.claim = text(i, "claim") or_return
	v.inp.epoch = number(i, "epoch") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (v: View, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(r, {"child", "phase", "tip", "epoch", "claim", "prepared", "eligible", "pubs", "decision", "reason"}) or_return
	v.child = number(r, "child") or_return
	v.phase = text(r, "phase") or_return
	v.tip = text(r, "tip") or_return
	v.claim = text(r, "claim") or_return
	v.decision = text(r, "decision") or_return
	v.reason = text(r, "reason") or_return
	v.epoch = number(r, "epoch") or_return
	v.pubs = number(r, "pubs") or_return
	v.prepared = flag(r, "prepared") or_return
	v.eligible = flag(r, "eligible") or_return
	return
}

CHILD :: u64(8)

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" {return false}
	s.view = View{child = CHILD, phase = "Absent", tip = "P", claim = "none", decision = "none", reason = "None"}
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
	}
	return .Unknown, false
}

// Fixed synthetic evidence. A false flag changes exactly the field it names.
evidence :: proc(i: Inp) -> (expected, observed: gf.Child_Evidence, approval: gf.Child_Approval) {
	expected = {generation = {run_id = CHILD, revision = 3, attempt = 1}, parent = 7, parent_revision = 5}
	observed = expected
	if !i.ident {observed.generation.digest[0] = 1}
	if !i.policy {observed.generation.policy[0] = 1}
	if !i.lineage {observed.lineage[0] = 1}
	approval = {repo = i.repo, grant = i.grant, parent_grant = i.parent_grant, policy = i.supported}
	return
}

boundary :: proc(i: Inp) -> gf.Reason {
	live := i.claim == "live"
	g := gf.Guards{
		owner_valid = live, cursor_valid = live, generation_ok = true, root_ok = true, host_ok = true,
		binding_ok = true, receipt_ok = true, workspace_ok = true, ref_direct = true, claim_exact = true,
	}
	expected, observed, approval := evidence(i)
	return gf.derived_publish_allowed(expected, observed, approval, g)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	v := &s.view
	phase, pok := phase_of(a.inp.phase)
	tip, tok := tip_of(a.inp.tip)
	switch a.op {
	case "admit":
		expected, observed, approval := evidence(a.inp)
		reason := gf.derived_eligible(expected, observed, approval)
		v.eligible = reason == .None
		v.decision, v.reason = "Select", reflect.enum_string(reason)
	case "stage", "prepare", "observe", "duplicate":
		if !pok || !tok {return false}
		d := gf.observe(a.inp.present, phase, tip)
		v.decision, v.reason = reflect.enum_string(d.action), reflect.enum_string(d.reason)
		if a.op == "stage" && d.action == .Start_Intent {v.phase, v.epoch, v.claim = "Pending", 1, "live"}
		if a.op == "prepare" && d.action == .Send_Cas {v.prepared = true}
	case "commit", "deny":
		// Production alone decides whether the update happens.
		reason := boundary(a.inp)
		v.prepared = false
		if reason == .None {
			v.tip, v.decision = "C", "Send_Cas"
			v.pubs += 1
		} else {
			v.decision = "Deny"
		}
		v.reason = reflect.enum_string(reason)
	case "settle", "deny_settle":
		if !pok || !tok {return false}
		d := gf.observe(a.inp.present, phase, tip)
		reason := boundary(a.inp)
		if d.action == .Settle_Done && reason == .None {
			v.phase, v.decision = "Done", "Settle_Done"
		} else {
			v.decision = "Deny"
		}
		v.reason = reflect.enum_string(reason)
	case "crash":
		v.claim, v.prepared = "stale", false
	case "adopt":
		if !pok {return false}
		rec := gf.Record{phase = phase, claim = gf.Claim{epoch = a.inp.epoch}}
		next, reason := gf.adopt(rec, gf.Claim{epoch = a.inp.epoch})
		v.epoch, v.claim, v.decision, v.reason = next, "live", "Adopt", reflect.enum_string(reason)
	case:
		return false
	}
	return true
}

compare :: proc(s: ^State, expected: View, diffs: ^[dynamic]q.Field_Diff) -> bool {
	a := s.view
	ok := true
	ok = q.check_field(diffs, "child", expected.child, a.child) && ok
	ok = q.check_field(diffs, "phase", expected.phase, a.phase) && ok
	ok = q.check_field(diffs, "tip", expected.tip, a.tip) && ok
	ok = q.check_field(diffs, "epoch", expected.epoch, a.epoch) && ok
	ok = q.check_field(diffs, "claim", expected.claim, a.claim) && ok
	ok = q.check_field(diffs, "prepared", expected.prepared, a.prepared) && ok
	ok = q.check_field(diffs, "eligible", expected.eligible, a.eligible) && ok
	ok = q.check_field(diffs, "pubs", expected.pubs, a.pubs) && ok
	ok = q.check_field(diffs, "decision", expected.decision, a.decision) && ok
	ok = q.check_field(diffs, "reason", expected.reason, a.reason) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

main :: proc() {
	driver := q.Driver(State, View, Action){
		name = "derived_finalize", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
}
