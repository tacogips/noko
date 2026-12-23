package main

// ITF replay of odin/workflowcopy/workflowcopy.qnt through the public policy.
// Each row decodes its operation and inputs from `inp` and the expected values
// from `s`. Every decision comes from the production package. Unknown operations
// and values outside the model alphabet are decode faults.

import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import wc ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"phase", "leaf", "kept", "reason", "edits"}
INP_FIELDS := [?]string{"op", "verb", "scope", "bound", "sameName", "overwrite", "target", "headSeq", "compete", "leafIsNew"}

SOURCE :: `{"format":"noko-local-v1","id":"one","entryStepId":"one","nodes":[{"id":"one","kind":"pass"}],"steps":[{"id":"one","nodeId":"one"}],"transitions":[]}`
PRIOR :: `{"format":"noko-local-v1","id":"one","entryStepId":"one","nodes":[{"id":"one","kind":"literal","text":"prior"}],"steps":[{"id":"one","nodeId":"one"}],"transitions":[]}`

Op :: enum {Init, Begin, Admit, Validate, Stage, Publish, Break, Commit, Interrupt, Idle}
Kind :: enum {Absent, Current, Prior, Extra, Foreign}

Action :: struct {
	op:          Op,
	verb:        wc.Verb,
	scope:       wc.Scope,
	bound:       bool,
	same_name:   bool,
	overwrite:   bool,
	target:      Kind,
	head_seq:    i64,
	compete:     bool,
	leaf_is_new: bool,
}

Expected :: struct {
	phase, leaf, kept, reason: string,
	edits:                     i64,
}

// Only static strings are retained between rows.
State :: struct {
	initialized:               bool,
	request:                   Action,
	phase, leaf, kept, reason: string,
	edits:                     i64,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

pick :: proc(v: q.Value, names: []string, detail: string) -> (index: int, err: q.Decode_Error) {
	text := q.expect_string(v) or_return
	for name, i in names {
		if name == text {return i, nil}
	}
	return 0, fault(detail)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	ops := [?]string{"init", "begin", "admit", "validate", "stage", "publish", "break", "commit", "interrupt", "idle"}
	verbs := [?]string{"checkout", "create"}
	scopes := [?]string{"auto", "project", "user"}
	kinds := [?]string{"absent", "current", "prior", "extra", "foreign"}
	i := pick(q.field_value(inp, "op"), ops[:], "unknown op") or_return
	act.op = Op(i)
	i = pick(q.field_value(inp, "verb"), verbs[:], "unknown verb") or_return
	act.verb = wc.Verb(i)
	i = pick(q.field_value(inp, "scope"), scopes[:], "unknown scope") or_return
	act.scope = wc.Scope(i)
	i = pick(q.field_value(inp, "target"), kinds[:], "unknown target") or_return
	act.target = Kind(i)
	act.bound = q.expect_bool(q.field_value(inp, "bound")) or_return
	act.same_name = q.expect_bool(q.field_value(inp, "sameName")) or_return
	act.overwrite = q.expect_bool(q.field_value(inp, "overwrite")) or_return
	act.compete = q.expect_bool(q.field_value(inp, "compete")) or_return
	act.leaf_is_new = q.expect_bool(q.field_value(inp, "leafIsNew")) or_return
	act.head_seq = q.expect_int(q.field_value(inp, "headSeq"), i64) or_return
	if act.head_seq < 1 || act.head_seq > 2 {return act, fault("headSeq outside the model alphabet")}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.phase = q.expect_string(q.field_value(st, "phase")) or_return
	e.leaf = q.expect_string(q.field_value(st, "leaf")) or_return
	e.kept = q.expect_string(q.field_value(st, "kept")) or_return
	e.reason = q.expect_string(q.field_value(st, "reason")) or_return
	e.edits = q.expect_int(q.field_value(st, "edits"), i64) or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	s^ = {initialized = true, phase = "idle", leaf = "absent", kept = "none", reason = "none"}
	return true
}

evidence :: proc(sequence: i64) -> wc.Evidence {
	return {authority = {0 = 1}, id = "one", sequence = sequence, commit = 1, revision = {0 = 2}, instance = {0 = 3}}
}

result_id :: proc(r: Action) -> string {
	return wc.output_id(r.verb, "one", r.same_name ? "one" : "copy")
}

// The complete export of one revision under the requested output identity.
export_of :: proc(source: string, id: string) -> (out: []u8, ok: bool) {
	bytes, err := wc.render(transmute([]u8)source, "one", id, context.allocator)
	return bytes, err == .None
}

// The wrong edit of the "nested" mutant, which renames every equal identifier.
rename_every :: proc(source: []u8) -> []u8 {
	out, _ := strings.replace_all(string(source), `"id":"one"`, `"id":"copy"`)
	return transmute([]u8)out
}

// Classify a concrete existing tree with the production tree comparison.
classify_target :: proc(r: Action) -> (wc.Target, bool) {
	if r.target == .Absent {return .Absent, true}
	id := result_id(r)
	current, ok1 := export_of(SOURCE, id)
	prior, ok2 := export_of(PRIOR, id)
	defer delete(current)
	defer delete(prior)
	if !ok1 || !ok2 {return .Foreign, false}
	other := "unrelated"
	tree: [2]wc.Entry
	count := 1
	tree[0] = {path = wc.BUNDLE_FILE, kind = .File, bytes = current}
	#partial switch r.target {
	case .Prior:
		tree[0].bytes = prior
	case .Foreign:
		tree[0].bytes = transmute([]u8)other
	case .Extra:
		tree[0] = {path = "stale", kind = .File, bytes = transmute([]u8)other}
		tree[1] = {path = wc.BUNDLE_FILE, kind = .File, bytes = current}
		count = 2
		// Sorted order places workflow.json after stale.
	}
	for bytes in ([2][]u8{current, prior}) {
		expected := [1]wc.Entry{{path = wc.BUNDLE_FILE, kind = .File, bytes = bytes}}
		if tree_matches(tree[:count], expected[:]) {return .Owned, true}
	}
	return .Foreign, true
}

finish :: proc(s: ^State, reason: string) {
	s.phase = "done"
	s.reason = reason
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {return false}
	switch act.op {
	case .Init:
		return false
	case .Begin:
		s.request = act
		s.phase = "requested"
		switch act.target {
		case .Absent:
			s.leaf = "absent"
		case .Current, .Prior:
			s.leaf = "old"
		case .Extra, .Foreign:
			s.leaf = "foreign"
		}
	case .Admit:
		switch scope_decision(s.request.scope, s.request.bound) {
		case .Unsupported_User:
			finish(s, "user_scope")
		case .Unbound_Project:
			finish(s, "unbound")
		case .Ok:
			s.phase = "selected"
		}
	case .Validate:
		target, ok := classify_target(s.request)
		if !ok {return false}
		switch permission(evidence(1), evidence(act.head_seq), target, s.request.overwrite) {
		case .Stale:
			finish(s, "stale")
		case .Exists:
			finish(s, "exists")
		case .Foreign:
			finish(s, "foreign")
		case .Create, .Replace:
			s.phase = "validated"
		}
	case .Stage:
		id := result_id(s.request)
		source := SOURCE
		out, ok := rename(transmute([]u8)source, "one", id)
		if !ok {return false}
		defer delete(out)
		s.edits = id == "one" ? 0 : i64(strings.count(string(out), `"copy"`))
		s.phase = "staged"
	case .Publish:
		gate := wc.Gate {
			fence = wc.same_evidence(evidence(1), evidence(act.head_seq)),
			parent = true,
			leaf = !(act.compete && s.request.target == .Absent),
			inventory = !(act.compete && s.request.target != .Absent),
			stage = true,
		}
		if publish_gate(gate) {
			s.phase = "published"
			s.kept = s.request.target == .Absent ? "none" : "old"
			s.leaf = "new"
		} else if !gate.fence {
			finish(s, "stale")
		} else {
			s.leaf = s.request.target == .Absent ? "foreign" : "edited"
			finish(s, "failed")
		}
	case .Break:
		exchanged := s.kept == "old"
		switch recovery(true, false, exchanged, act.leaf_is_new, exchanged) {
		case .Exchange_Back:
			s.leaf, s.kept = "old", "none"
			finish(s, "failed")
		case .Withdraw_New:
			s.leaf = "absent"
			finish(s, "failed")
		case .Keep_Both:
			s.leaf = "foreign"
			finish(s, "recovery")
		case .Report_Committed:
			finish(s, "replaced")
		case .Unchanged:
			finish(s, "failed")
		}
	case .Commit:
		reason := s.kept == "old" ? "replaced" : "created"
		s.kept = "none"
		finish(s, reason)
	case .Interrupt:
		finish(s, "recovery")
	case .Idle:
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "phase", e.phase, s.phase)
	ok = q.check_field(diffs, "leaf", e.leaf, s.leaf) && ok
	ok = q.check_field(diffs, "kept", e.kept, s.kept) && ok
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	ok = q.check_field(diffs, "edits", e.edits, s.edits) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	names := [Op]string {
		.Init = "init", .Begin = "begin", .Admit = "admit", .Validate = "validate", .Stage = "stage",
		.Publish = "publish", .Break = "break", .Commit = "commit", .Interrupt = "interrupt", .Idle = "idle",
	}
	return names[a.op]
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "workflowcopy",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
