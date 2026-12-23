package main

// ITF replay runner for tests/instance_graphql_legacy/legacy.qnt. Trace text is
// untrusted. Each request calls the production partition, expectation, selector,
// transition and environment merge procedures with decoded inputs only.
// Expected fields are decoded on their own and only compared.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import d "../../../odin/instances/decision"

MAX_VALUE :: 1000

STATE_VARS := [?]string {
	"op", "inVerb", "inScope", "inHasRevision", "inExpected", "inCatalog", "inExtra", "inHasSelector",
	"inSelector", "inWorkflow", "inPatch", "keyState", "keyRev", "keyBind", "keySelector", "keyVars", "why", "fx",
}

VARIABLE_NAMES := [2]string{"FIRST", "SECOND"}

Reason :: enum u8 {
	None,
	Scope,
	Revision_Required,
	Already_Exists,
	Not_Found,
	Stale,
	Selector,
}

Meta :: struct {
	selector: d.Workflow_Scope,
	env:      d.Env,
}

State :: struct {
	records: [2]d.Record(int, Meta),
	reason:  Reason,
	effect:  d.Effect,
}

Action :: struct {
	init:         bool,
	verb:         d.Verb,
	has_scope:    bool,
	scope:        d.Scope,
	has_revision: bool,
	expected:     u64,
	grant:        d.Grant,
	has_selector: bool,
	selector:     d.Workflow_Scope,
	workflow:     int,
	patch:        int,
}

Expected :: struct {
	status:   [2]d.Status,
	revision: [2]int,
	binding:  [2]int,
	selector: [2]d.Workflow_Scope,
	vars:     [2]int,
	reason:   Reason,
	effect:   d.Effect,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < 0 || x > MAX_VALUE { return 0, fault("integer outside the model alphabet") }
	return x, nil
}

selector_of :: proc(v: q.Value) -> (out: d.Workflow_Scope, err: q.Decode_Error) {
	text := q.expect_string(v) or_return
	switch text {
	case "auto": return .Auto, nil
	case "user": return .User, nil
	case "project": return .Project, nil
	}
	return .Auto, fault("unknown selector")
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	op := q.expect_string(q.field_value(row, "op")) or_return
	switch op {
	case "init": r.init = true
	case "request":
	case: return r, fault("unknown op")
	}
	verb := q.expect_string(q.field_value(row, "inVerb")) or_return
	switch verb {
	case "create": r.verb = .Create
	case "show": r.verb = .Show
	case "update": r.verb = .Update
	case "remove": r.verb = .Remove
	case: return r, fault("unknown verb")
	}
	scope := q.expect_string(q.field_value(row, "inScope")) or_return
	switch scope {
	case "none":
	case "user": r.has_scope, r.scope = true, .User
	case "project": r.has_scope, r.scope = true, .Project
	case: return r, fault("unknown scope")
	}
	r.has_revision = q.expect_bool(q.field_value(row, "inHasRevision")) or_return
	r.expected = u64(ranged(q.field_value(row, "inExpected")) or_return)
	r.grant = {launch = .User, workflow_scope = .User}
	r.grant.catalog = q.expect_bool(q.field_value(row, "inCatalog")) or_return
	r.grant.extra = q.expect_bool(q.field_value(row, "inExtra")) or_return
	r.has_selector = q.expect_bool(q.field_value(row, "inHasSelector")) or_return
	r.selector = selector_of(q.field_value(row, "inSelector")) or_return
	r.workflow = ranged(q.field_value(row, "inWorkflow")) or_return
	r.patch = ranged(q.field_value(row, "inPatch")) or_return
	if r.patch > 2 { return r, fault("unknown patch") }
	return
}

pair :: proc(v: q.Value) -> (out: [2]int, err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	if len(list) != 2 { return out, fault("a key list needs two entries") }
	for item, i in list { out[i] = ranged(item) or_return }
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	states := q.expect_list(q.field_value(row, "keyState")) or_return
	selectors := q.expect_list(q.field_value(row, "keySelector")) or_return
	if len(states) != 2 || len(selectors) != 2 { return r, fault("a key list needs two entries") }
	for item, i in states {
		text := q.expect_string(item) or_return
		switch text {
		case "unused": r.status[i] = .Unused
		case "live": r.status[i] = .Live
		case "deleted": r.status[i] = .Deleted
		case: return r, fault("unknown key state")
		}
	}
	for item, i in selectors { r.selector[i] = selector_of(item) or_return }
	r.revision = pair(q.field_value(row, "keyRev")) or_return
	r.binding = pair(q.field_value(row, "keyBind")) or_return
	r.vars = pair(q.field_value(row, "keyVars")) or_return
	why := q.expect_string(q.field_value(row, "why")) or_return
	switch why {
	case "none": r.reason = .None
	case "scope": r.reason = .Scope
	case "revisionRequired": r.reason = .Revision_Required
	case "alreadyExists": r.reason = .Already_Exists
	case "notFound": r.reason = .Not_Found
	case "stale": r.reason = .Stale
	case "selector": r.reason = .Selector
	case: return r, fault("unknown reason")
	}
	change := q.expect_string(q.field_value(row, "fx")) or_return
	switch change {
	case "none": r.effect = .None
	case "install": r.effect = .Install
	case "rename": r.effect = .Rename
	case "tombstone": r.effect = .Tombstone
	case: return r, fault("unknown effect")
	}
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if !action.init { return false }
	s^ = {}
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	if action.init { return false }
	s.reason, s.effect = .None, .None
	partition, admitted := d.partition(action.grant, action.has_scope, action.scope)
	if !admitted {
		s.reason = .Scope
		return true
	}
	expectation: d.Expectation
	if action.verb != .Show {
		chosen, allowed := d.expectation(action.grant, action.has_revision)
		if !allowed {
			s.reason = .Revision_Required
			return true
		}
		expectation = chosen
	}
	index := int(partition)
	prior := s.records[index]
	rebind := action.verb == .Update && prior.status == .Live &&
		(action.workflow > 0 || (action.has_selector && action.selector != prior.name.selector))
	request := d.Request(int, Meta) {
		verb = action.verb, expected = action.expected, expectation = expectation, rebind = rebind,
		binding = action.workflow if action.workflow > 0 else prior.binding,
	}
	next, reason, effect := d.step(prior, request, 0)
	switch reason {
	case .None:
	case .Already_Exists: s.reason = .Already_Exists
	case .Not_Found: s.reason = .Not_Found
	case .Stale: s.reason = .Stale
	case .Limit: return false
	}
	if reason != .None || effect == .None { return true }
	selector := action.selector if action.has_selector else (prior.name.selector if effect == .Rename else .Auto)
	if (effect == .Install || rebind) && !d.selector_granted(action.grant, selector) {
		s.reason = .Selector
		return true
	}
	if effect != .Tombstone {
		next.name.selector = selector
		old: d.Env
		if effect == .Rename { old = prior.name.env }
		patch: [1]d.Env_Var
		count := 0
		if action.patch > 0 {
			patch[0] = {VARIABLE_NAMES[action.patch - 1], "synthetic"}
			count = 1
		}
		if !d.env_merge(&old, patch[:count], &next.name.env) { return false }
	}
	s.records[index], s.effect = next, effect
	return true
}

variables :: proc(env: ^d.Env) -> (mask: int) {
	at := 0
	for {
		entry, more := d.env_next(env, &at)
		if !more { return }
		for name, i in VARIABLE_NAMES {
			if entry.name == name { mask |= 1 << uint(i) }
		}
	}
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	for i in 0 ..< 2 {
		record := &s.records[i]
		ok = q.check_field(diffs, "keyState", expected.status[i], record.status) && ok
		ok = q.check_field(diffs, "keyRev", expected.revision[i], int(record.revision)) && ok
		ok = q.check_field(diffs, "keyBind", expected.binding[i], record.binding) && ok
		ok = q.check_field(diffs, "keySelector", expected.selector[i], record.name.selector) && ok
		ok = q.check_field(diffs, "keyVars", expected.vars[i], variables(&record.name.env)) && ok
	}
	ok = q.check_field(diffs, "why", expected.reason, s.reason) && ok
	ok = q.check_field(diffs, "fx", expected.effect, s.effect) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	return "init" if action.init else "request"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "instance-graphql-legacy",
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
