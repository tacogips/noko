package main

// ITF replay runner for odin/instances/patch.qnt.
//
// Trace text is untrusted data. Each request calls the production step, amend
// and keep_or of odin/instances/decision with decoded inputs only. Expected
// fields are compared and never written into the state.
//
// The mutation controls build this runner with -define:PATCH_MUTANT=NAME where
// NAME is replace, label, rebind or stale.

import "core:os"
import "core:mem"
import q "../../../vendor/raven/quint-odin"
import d "../decision"

STATE_VARS := [?]string {
	"op", "inExpected", "inEnv", "inLabel", "inSelector", "inSame",
	"revNo", "envVals", "labelVal", "selVal", "why",
}

MUTANT :: #config(PATCH_MUTANT, "")

NAMES := [3]string{"A", "B", "C"}
VALUES := [3]string{"", "1", "2"}

Meta :: struct {
	label:    int,
	selector: d.Workflow_Scope,
	env:      d.Env,
}

Reason :: enum u8 {
	None,
	Stale,
	Rebinding,
}

State :: struct {
	record: d.Record(int, Meta),
	reason: Reason,
}

Action :: struct {
	init:         bool,
	expected:     u64,
	env:          [3]int,
	label:        int,
	has_selector: bool,
	selector:     d.Workflow_Scope,
	same:         bool,
}

Expected :: struct {
	revision: int,
	env:      [3]int,
	label:    int,
	selector: d.Workflow_Scope,
	reason:   Reason,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, top: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < 0 || x > top { return 0, fault("integer outside the model alphabet") }
	return x, nil
}

triple :: proc(v: q.Value) -> (out: [3]int, err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	if len(list) != 3 { return out, fault("a name list needs three entries") }
	for item, i in list { out[i] = ranged(item, 2) or_return }
	return
}

selector_of :: proc(text: string) -> (d.Workflow_Scope, bool) {
	switch text {
	case "auto": return .Auto, true
	case "user": return .User, true
	case "project": return .Project, true
	}
	return .Auto, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	op := q.expect_string(q.field_value(row, "op")) or_return
	switch op {
	case "init": r.init = true
	case "amend":
	case: return r, fault("unknown op")
	}
	r.expected = u64(ranged(q.field_value(row, "inExpected"), 1000) or_return)
	r.env = triple(q.field_value(row, "inEnv")) or_return
	r.label = ranged(q.field_value(row, "inLabel"), 2) or_return
	r.same = q.expect_bool(q.field_value(row, "inSame")) or_return
	selector := q.expect_string(q.field_value(row, "inSelector")) or_return
	if selector != "omitted" {
		ok: bool
		r.selector, ok = selector_of(selector)
		if !ok { return r, fault("unknown selector") }
		r.has_selector = true
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.revision = ranged(q.field_value(row, "revNo"), 1000) or_return
	r.env = triple(q.field_value(row, "envVals")) or_return
	r.label = ranged(q.field_value(row, "labelVal"), 2) or_return
	selector := q.expect_string(q.field_value(row, "selVal")) or_return
	ok: bool
	r.selector, ok = selector_of(selector)
	if !ok { return r, fault("unknown selector") }
	why := q.expect_string(q.field_value(row, "why")) or_return
	switch why {
	case "none": r.reason = .None
	case "stale": r.reason = .Stale
	case "rebinding": r.reason = .Rebinding
	case: return r, fault("unknown reason")
	}
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if !action.init { return false }
	s^ = {}
	s.record.status, s.record.revision, s.record.name.label = .Live, 1, 1
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	if action.init { return false }
	prior := s.record
	expected := action.expected
	when MUTANT == "stale" {
		expected = prior.revision
	}
	next, reason, _ := d.step(prior, d.Request(int, Meta){verb = .Update, expected = expected, name = prior.name}, 1)
	if reason == .Stale {
		s.reason = .Stale
		return true
	}
	if reason != .None { return false }
	patch: [3]d.Env_Var
	count := 0
	for value, i in action.env {
		if value == 0 { continue }
		patch[count] = {NAMES[i], VALUES[value]}
		count += 1
	}
	old := prior.name
	base := old.env
	has_selector, same := action.has_selector, action.same
	omitted := action.label == 0
	when MUTANT == "replace" {
		base = {}
	}
	when MUTANT == "rebind" {
		has_selector, same = false, true
	}
	when MUTANT == "label" {
		omitted = false
	}
	merged := old
	switch d.amend(&base, patch[:count], old.selector, has_selector, action.selector, same, &merged.env) {
	case .None:
	case .Rebinding:
		s.reason = .Rebinding
		return true
	case .Limit:
		return false
	}
	merged.label = d.keep_or(old.label, action.label, omitted)
	next.name = merged
	s.record, s.reason = next, .None
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	env: [3]int
	at := 0
	for {
		entry, more := d.env_next(&s.record.name.env, &at)
		if !more { break }
		for name, i in NAMES {
			if name != entry.name { continue }
			env[i] = -1
			for value, v in VALUES {
				if v > 0 && value == entry.value { env[i] = v }
			}
		}
	}
	ok := q.check_field(diffs, "revNo", expected.revision, int(s.record.revision))
	for i in 0 ..< 3 {
		ok = q.check_field(diffs, "envVals", expected.env[i], env[i]) && ok
	}
	ok = q.check_field(diffs, "labelVal", expected.label, s.record.name.label) && ok
	ok = q.check_field(diffs, "selVal", expected.selector, s.record.name.selector) && ok
	ok = q.check_field(diffs, "why", expected.reason, s.reason) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	return "init" if action.init else "amend"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "patch",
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
