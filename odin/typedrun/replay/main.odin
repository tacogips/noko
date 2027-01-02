package main

// ITF replay runner for odin/typedrun/typedrun.qnt.
//
// Trace text is untrusted data. Names are decoded to enums and integers are
// range checked. decision and mayPublish come from the public production
// decisions of typedrun with decoded inputs only. Phase and counters are the
// runner's own bookkeeping of the model actions and certify no production IO.
// The principal check is also the runner's own. Host tests cover it.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import tr ".."

STATE_VARS := [?]string {
	"operation", "phase", "attempts", "admissions", "starts", "terminals", "replies", "writes", "mode", "rights",
	"rootCount", "variablesState", "patchState", "priorInvalid", "priorUnbound", "mismatch", "identityEvidence",
	"decision", "mayPublish", "controls",
	"prefixState", "prefixIntent", "prefixMeasured", "prefixOwner", "prefixRevision",
	"prefixUnchanged", "prefixSwapped", "prefixDecision", "prefixMode", "prefixRows",
	"prefixPublished", "prefixRight", "prefixStepStarts",
}

Op :: enum u8 {
	Init,
	Authenticate,
	Refuse,
	Reserve,
	Admit,
	Create,
	Confirm,
	Answer,
	Lose,
	Release,
	Prefix_Validate,
	Prefix_Invalidate,
	Prefix_Select,
	Prefix_Lose_Ack,
	Prefix_Reopen,
	Prefix_Start_Suffix,
}

Shape :: enum u8 {
	Absent,
	Null,
	Empty,
	One,
	Many,
	Scalar,
}

Phase :: enum u8 {
	Ready,
	Authenticated,
	Refused,
	Reserved,
	Admitted,
	Started,
	Confirmed,
	Answered,
	Uncertain,
	Released,
}

Verdict :: enum u8 {
	Pending,
	None,
	Unauthenticated,
	Roots,
	Validation,
	Unsupported,
	Resolver,
	Internal,
}

Request :: struct {
	rerun, rights, effective: bool,
	controls: [tr.Execute_Control]tr.Control_Evidence,
	roots:            int,
	variables, patch: Shape,
	invalid, unbound: bool,
	differs:          bool,
	identity:         bool,
}

Prefix_Phase :: enum u8 {Idle, Validated, Invalidated, Selected, Lost, Reopened}

Prefix_Inputs :: struct {
	intent, measured, owner, revision, unchanged, swapped: bool,
}

Prefix_Observed :: struct {
	phase: Prefix_Phase,
	input: Prefix_Inputs,
	decision: Verdict,
	mode: tr.Import_Mode,
	rows: tr.Prefix_Order,
	published: int,
	right: bool,
	step_starts: [3]u32,
}

Action :: struct {
	op:      Op,
	request: Request,
	prefix: Prefix_Inputs,
}

Observed :: struct {
	phase:       Phase,
	attempts:    int,
	admissions:  int,
	starts:      int,
	terminals:   int,
	replies:     int,
	writes:      int,
	decision:    Verdict,
	may_publish: bool,
	controls: [tr.Execute_Control]tr.Control_Evidence,
	prefix: Prefix_Observed,
}

State :: struct {
	using observed: Observed,
	request:        Request,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

named :: proc(row: q.Record, field: string, names: []string) -> (int, q.Decode_Error) {
	text, e := q.expect_string(q.field_value(row, field))
	if e != nil { return 0, q.in_field(e, field) }
	for name, i in names {
		if name == text { return i, nil }
	}
	return 0, fault("unknown name")
}

counted :: proc(row: q.Record, field: string) -> (int, q.Decode_Error) {
	x, e := q.expect_int(q.field_value(row, field), int)
	if e != nil { return 0, q.in_field(e, field) }
	if x < 0 || x > 8 { return 0, fault("count outside the model alphabet") }
	return x, nil
}

flag :: proc(row: q.Record, field: string) -> (bool, q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(row, field))
	if e != nil { return false, q.in_field(e, field) }
	return b, nil
}

OP_NAMES := [?]string{"init", "authenticate", "refuse", "reserveReplies", "admitOwner", "createRun", "confirmTerminal", "answerData", "loseEvidence", "releaseSession",
	"prefixValidate", "prefixInvalidate", "prefixSelect", "prefixLoseAck", "prefixReopen", "prefixStartSuffix"}
SHAPE_NAMES := [?]string{"absent", "null", "empty", "one", "many", "scalar"}
PHASE_NAMES := [?]string{"Ready", "Authenticated", "Refused", "Reserved", "Admitted", "Started", "Confirmed", "Answered", "Uncertain", "Released"}
VERDICT_NAMES := [?]string{"pending", "none", "unauthenticated", "roots", "validation", "unsupported", "resolver", "internal"}
MODE_NAMES := [?]string{"execute", "rerun", "effective"}
CONTROL_NAMES := [?]string{"omitted", "invalid", "missing", "different", "matches"}

read_controls :: proc(row: q.Record) -> (out: [tr.Execute_Control]tr.Control_Evidence, err: q.Decode_Error) {
	values := q.expect_list(q.field_value(row, "controls")) or_return
	if len(values) != len(out) {return {}, fault("wrong control count")}
	for item, i in values {
		name := q.expect_string(item) or_return
		found := false
		for choice, j in CONTROL_NAMES {
			if choice == name {out[tr.Execute_Control(i)] = tr.Control_Evidence(j); found = true; break}
		}
		if !found {return {}, fault("unknown control evidence")}
	}
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (action: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	action.op = Op(named(row, "operation", OP_NAMES[:]) or_return)
	p := &action.prefix
	#partial switch action.op {
	case .Prefix_Validate:
		p.intent = flag(row, "prefixIntent") or_return
		p.measured = flag(row, "prefixMeasured") or_return
		p.owner = flag(row, "prefixOwner") or_return
		p.revision = flag(row, "prefixRevision") or_return
	case .Prefix_Invalidate:
		p.owner = flag(row, "prefixOwner") or_return
		p.revision = flag(row, "prefixRevision") or_return
		p.unchanged = flag(row, "prefixUnchanged") or_return
	case .Prefix_Select:
		p.swapped = flag(row, "prefixSwapped") or_return
	}
	// Other ordinary actions keep the authenticated request.
	if action.op != .Authenticate { return }
	r := &action.request
	mode := named(row, "mode", MODE_NAMES[:]) or_return
	r.rerun, r.effective = mode == 1, mode == 2
	r.controls = read_controls(row) or_return
	r.rights = flag(row, "rights") or_return
	r.roots = counted(row, "rootCount") or_return
	r.variables = Shape(named(row, "variablesState", SHAPE_NAMES[:]) or_return)
	r.patch = Shape(named(row, "patchState", SHAPE_NAMES[:]) or_return)
	r.invalid = flag(row, "priorInvalid") or_return
	r.unbound = flag(row, "priorUnbound") or_return
	r.differs = flag(row, "mismatch") or_return
	r.identity = flag(row, "identityEvidence") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Observed, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.phase = Phase(named(row, "phase", PHASE_NAMES[:]) or_return)
	r.attempts = counted(row, "attempts") or_return
	r.admissions = counted(row, "admissions") or_return
	r.starts = counted(row, "starts") or_return
	r.terminals = counted(row, "terminals") or_return
	r.replies = counted(row, "replies") or_return
	r.writes = counted(row, "writes") or_return
	r.decision = Verdict(named(row, "decision", VERDICT_NAMES[:]) or_return)
	r.may_publish = flag(row, "mayPublish") or_return
	r.controls = read_controls(row) or_return
	p := &r.prefix
	p.phase = Prefix_Phase(named(row, "prefixState", []string{"idle", "validated", "invalidated", "selected", "lost", "reopened"}) or_return)
	p.input.intent = flag(row, "prefixIntent") or_return
	p.input.measured = flag(row, "prefixMeasured") or_return
	p.input.owner = flag(row, "prefixOwner") or_return
	p.input.revision = flag(row, "prefixRevision") or_return
	p.input.unchanged = flag(row, "prefixUnchanged") or_return
	p.input.swapped = flag(row, "prefixSwapped") or_return
	p.decision = Verdict(named(row, "prefixDecision", VERDICT_NAMES[:]) or_return)
	p.mode = tr.Import_Mode(named(row, "prefixMode", []string{"invalid", "fresh", "preserve"}) or_return)
	rows := q.expect_list(q.field_value(row, "prefixRows")) or_return
	if len(rows) > tr.PREFIX_MAX {return {}, fault("too many prefix rows")}
	p.rows.count = u8(len(rows))
	for value, i in rows {
		p.rows.steps[i] = q.expect_int(value, u32) or_return
	}
	p.published = counted(row, "prefixPublished") or_return
	p.right = flag(row, "prefixRight") or_return
	starts := q.expect_list(q.field_value(row, "prefixStepStarts")) or_return
	if len(starts) != len(p.step_starts) {return {}, fault("wrong step count")}
	for value, i in starts {
		p.step_starts[i] = q.expect_int(value, u32) or_return
	}
	return
}

// What the host would measure after coercion.
measured :: proc(shape: Shape) -> tr.Object_Field {
	switch shape {
	case .Absent, .Null: return {}
	case .Empty:         return {present = true, is_object = true}
	case .One:           return {present = true, is_object = true, members = 1}
	case .Many:          return {present = true, is_object = true, members = 3}
	case .Scalar:        return {present = true}
	}
	return {}
}

decide :: proc(r: Request) -> Verdict {
	if !r.rights { return .Unauthenticated }
	// The model offers a caller limit of eight root fields.
	if r.roots > tr.root_limit(8) { return .Roots }
	if !tr.probed_once(r.roots) { return .Validation }
	refusal: tr.Refusal
	if r.rerun {
		refusal = tr.decide_rerun({workflow_equal = true, session_equal = true, step_equal = !r.differs, has_manager = r.unbound, bad_budget = r.invalid})
	} else {
		facts := tr.Execute_Facts{
			name_equal = !r.differs, bad_object = r.invalid, unbound = r.unbound,
			runtime_variables = measured(r.variables), node_patch = measured(r.patch),
		}
		refusal = tr.decide_effective_execute({legacy = facts, controls = r.controls}) if r.effective else tr.decide_execute(facts)
	}
	switch refusal {
	case .None:        return .None
	case .Validation:  return .Validation
	case .Unsupported: return .Unsupported
	case .Resolver:    return .Resolver
	}
	return .Internal
}

measure_prefix :: proc(p: Prefix_Inputs) -> tr.Prefix_Evidence {
	if !p.measured {return {}}
	return {
		state = .Measured, identity = true, linear = true, attempts = true, receipts = true,
		results = true, provenance = true, atomic_import = true, owner = p.owner, revision = p.revision,
	}
}

apply_prefix :: proc(s: ^State, action: Action) -> bool {
	p := &s.prefix
	inputs := action.prefix
	#partial switch action.op {
	case .Prefix_Validate:
		if s.phase != .Ready || p.phase != .Idle {return false}
		p.phase = .Validated
		p.input = inputs
		p.input.unchanged = true
		decision := tr.decide_rerun_with_prefix(
			{workflow_equal = true, session_equal = true, step_equal = true, preserve = inputs.intent},
			measure_prefix(inputs),
		)
		p.mode = decision.mode
		switch decision.refusal {
		case .None: p.decision = .None
		case .Validation: p.decision = .Validation
		case .Unsupported: p.decision = .Unsupported
		case .Resolver: p.decision = .Resolver
		}
	case .Prefix_Invalidate:
		if p.phase != .Validated {return false}
		p.phase = .Invalidated
		p.input.owner, p.input.revision, p.input.unchanged = inputs.owner, inputs.revision, inputs.unchanged
	case .Prefix_Select:
		if p.phase != .Validated && p.phase != .Invalidated && p.phase != .Selected && p.phase != .Reopened {return false}
		p.input.swapped = inputs.swapped
		expected := tr.Prefix_Order{count = 2, steps = {0, 1, 0}}
		observed: tr.Prefix_Order
		if p.input.intent {
			observed = tr.Prefix_Order{count = 2, steps = {1, 0, 0}} if inputs.swapped else expected
		}
		rows, selected := tr.prefix_publication(
			{mode = p.mode}, measure_prefix(p.input), p.input.unchanged, p.published == 0,
			expected, observed,
		)
		if selected {
			p.phase, p.rows, p.right = .Selected, rows, true
			p.published += 1
		}
	case .Prefix_Lose_Ack:
		if p.phase != .Selected {return false}
		p.phase, p.right = .Lost, false
	case .Prefix_Reopen:
		if p.phase != .Selected && p.phase != .Lost && p.phase != .Reopened {return false}
		p.phase, p.right = .Reopened, false
	case .Prefix_Start_Suffix:
		if p.phase != .Selected || !p.right {return false}
		p.right = false
		p.step_starts[2] += 1
	case: return false
	}
	return true
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s^ = {}
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	switch action.op {
	case .Init:
		return false
	case .Authenticate:
		if s.phase != .Ready { return false }
		s.request = action.request
		s.controls = action.request.controls
		s.phase = .Authenticated
		s.attempts += 1
		s.decision = decide(s.request)
		s.may_publish = false
	case .Refuse:
		if s.phase != .Ready && s.phase != .Authenticated && s.phase != .Reserved { return false }
		s.phase = .Refused
	case .Reserve:
		// A refusing decision makes a later reservation a divergence.
		if s.phase != .Authenticated || s.decision != .None { return false }
		s.phase = .Reserved
	case .Admit:
		if s.phase != .Reserved { return false }
		s.phase = .Admitted
		s.admissions += 1
	case .Create:
		if s.phase != .Admitted { return false }
		s.phase = .Started
		s.starts += 1
		s.writes += 1
	case .Confirm:
		if s.phase != .Started { return false }
		s.phase = .Confirmed
		s.terminals += 1
		s.may_publish = tr.publishable(true, s.request.identity, true)
	case .Answer:
		if s.phase != .Confirmed || !s.may_publish { return false }
		s.phase = .Answered
		s.replies += 1
	case .Lose:
		if s.phase != .Admitted && s.phase != .Started && s.phase != .Confirmed { return false }
		s.phase = .Uncertain
	case .Prefix_Validate, .Prefix_Invalidate, .Prefix_Select, .Prefix_Lose_Ack, .Prefix_Reopen, .Prefix_Start_Suffix:
		return apply_prefix(s, action)
	case .Release:
		if s.phase != .Refused && s.phase != .Answered && s.phase != .Uncertain { return false }
		s.phase = .Released
	}
	return true
}

compare :: proc(s: ^State, expected: Observed, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "phase", expected.phase, s.phase)
	ok = q.check_field(diffs, "attempts", expected.attempts, s.attempts) && ok
	ok = q.check_field(diffs, "admissions", expected.admissions, s.admissions) && ok
	ok = q.check_field(diffs, "starts", expected.starts, s.starts) && ok
	ok = q.check_field(diffs, "terminals", expected.terminals, s.terminals) && ok
	ok = q.check_field(diffs, "replies", expected.replies, s.replies) && ok
	ok = q.check_field(diffs, "writes", expected.writes, s.writes) && ok
	ok = q.check_field(diffs, "decision", expected.decision, s.decision) && ok
	ok = q.check_field(diffs, "mayPublish", expected.may_publish, s.may_publish) && ok
	ok = q.check_field(diffs, "controls", expected.controls, s.controls) && ok
	ok = q.check_field(diffs, "prefixState", expected.prefix.phase, s.prefix.phase) && ok
	ok = q.check_field(diffs, "prefixIntent", expected.prefix.input.intent, s.prefix.input.intent) && ok
	ok = q.check_field(diffs, "prefixMeasured", expected.prefix.input.measured, s.prefix.input.measured) && ok
	ok = q.check_field(diffs, "prefixOwner", expected.prefix.input.owner, s.prefix.input.owner) && ok
	ok = q.check_field(diffs, "prefixRevision", expected.prefix.input.revision, s.prefix.input.revision) && ok
	ok = q.check_field(diffs, "prefixUnchanged", expected.prefix.input.unchanged, s.prefix.input.unchanged) && ok
	ok = q.check_field(diffs, "prefixSwapped", expected.prefix.input.swapped, s.prefix.input.swapped) && ok
	ok = q.check_field(diffs, "prefixDecision", expected.prefix.decision, s.prefix.decision) && ok
	ok = q.check_field(diffs, "prefixMode", expected.prefix.mode, s.prefix.mode) && ok
	ok = q.check_field(diffs, "prefixRows", expected.prefix.rows, s.prefix.rows) && ok
	ok = q.check_field(diffs, "prefixPublished", expected.prefix.published, s.prefix.published) && ok
	ok = q.check_field(diffs, "prefixRight", expected.prefix.right, s.prefix.right) && ok
	ok = q.check_field(diffs, "prefixStepStarts", expected.prefix.step_starts, s.prefix.step_starts) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	return OP_NAMES[int(action.op)]
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Observed, Action){
		name            = "typedrun",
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
