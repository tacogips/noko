package main

// ITF replay runner for odin/instances/model.qnt.
//
// Trace text is untrusted data. Names decode to enums and integers are range
// checked. Each request calls the production key equality and transition of
// odin/instances/decision with decoded inputs only. Expected fields are decoded
// on their own, compared and never written into the state.
//
// The mutation controls build this runner with -define:WI_MUTANT=NAME where
// NAME is scope, stale, reset or denied.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import d "../decision"

STATE_VARS := [?]string {
	"op", "inVerb", "inScope", "inIdent", "inExpected", "inBinding", "inName", "inFull",
	"keyState", "keyRev", "keyBind", "keyName", "why", "fx",
}

MUTANT :: #config(WI_MUTANT, "")
MAX_VALUE :: 1000

KEYS := [4]d.Key {
	{"local", .User, "a"},
	{"local", .User, "b"},
	{"local", .Project, "a"},
	{"local", .Project, "b"},
}

State :: struct {
	records: [4]d.Record(int, int),
	reason:  d.Reason,
	effect:  d.Effect,
}

Action :: struct {
	init:    bool,
	want:    d.Key,
	request: d.Request(int, int),
	full:    bool,
}

Expected :: struct {
	status:   [4]d.Status,
	revision: [4]int,
	binding:  [4]int,
	name:     [4]int,
	reason:   d.Reason,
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
	case "create": r.request.verb = .Create
	case "show": r.request.verb = .Show
	case "update": r.request.verb = .Update
	case "remove": r.request.verb = .Remove
	case: return r, fault("unknown verb")
	}
	scope := q.expect_string(q.field_value(row, "inScope")) or_return
	identity := q.expect_string(q.field_value(row, "inIdent")) or_return
	r.want.profile = "local"
	switch scope {
	case "user": r.want.scope = .User
	case "project": r.want.scope = .Project
	case: return r, fault("unknown scope")
	}
	switch identity {
	case "a": r.want.identity = "a"
	case "b": r.want.identity = "b"
	case: return r, fault("unknown identity")
	}
	r.request.expected = u64(ranged(q.field_value(row, "inExpected")) or_return)
	r.request.binding = ranged(q.field_value(row, "inBinding")) or_return
	r.request.name = ranged(q.field_value(row, "inName")) or_return
	r.full = q.expect_bool(q.field_value(row, "inFull")) or_return
	return
}

decode_numbers :: proc(v: q.Value) -> (out: [4]int, err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	if len(list) != 4 { return out, fault("a key list needs four entries") }
	for item, i in list { out[i] = ranged(item) or_return }
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	states := q.expect_list(q.field_value(row, "keyState")) or_return
	if len(states) != 4 { return r, fault("a key list needs four entries") }
	for item, i in states {
		text := q.expect_string(item) or_return
		switch text {
		case "unused": r.status[i] = .Unused
		case "live": r.status[i] = .Live
		case "deleted": r.status[i] = .Deleted
		case: return r, fault("unknown key state")
		}
	}
	r.revision = decode_numbers(q.field_value(row, "keyRev")) or_return
	r.binding = decode_numbers(q.field_value(row, "keyBind")) or_return
	r.name = decode_numbers(q.field_value(row, "keyName")) or_return
	why := q.expect_string(q.field_value(row, "why")) or_return
	switch why {
	case "none": r.reason = .None
	case "alreadyExists": r.reason = .Already_Exists
	case "notFound": r.reason = .Not_Found
	case "stale": r.reason = .Stale
	case "limit": r.reason = .Limit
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
	want := action.want
	index := -1
	for key, i in KEYS {
		candidate := want
		when MUTANT == "scope" {
			candidate.scope = key.scope
		}
		if d.same_key(key, candidate) {
			index = i
			break
		}
	}
	if index < 0 { return false }
	used := 0
	for record in s.records {
		if record.status != .Unused { used += 1 }
	}
	if action.full { used = d.MAX_KEYS }
	prior := s.records[index]
	request := action.request
	when MUTANT == "stale" {
		request.expected = prior.revision
	}
	when MUTANT == "reset" {
		if prior.status == .Deleted && request.verb == .Create { prior = {} }
	}
	next, reason, effect := d.step(prior, request, used)
	when MUTANT == "denied" {
		if reason != .None && request.verb != .Show { next.revision += 1 }
	}
	s.records[index], s.reason, s.effect = next, reason, effect
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	status: [4]d.Status
	revision, binding, name: [4]int
	for record, i in s.records {
		status[i], revision[i], binding[i], name[i] = record.status, int(record.revision), record.binding, record.name
	}
	ok := true
	for i in 0 ..< 4 {
		ok = q.check_field(diffs, "keyState", expected.status[i], status[i]) && ok
		ok = q.check_field(diffs, "keyRev", expected.revision[i], revision[i]) && ok
		ok = q.check_field(diffs, "keyBind", expected.binding[i], binding[i]) && ok
		ok = q.check_field(diffs, "keyName", expected.name[i], name[i]) && ok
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
	driver := q.Driver(State, Expected, Action){
		name            = "instances",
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
