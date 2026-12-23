package main

// ITF replay of odin/loopops/model.qnt through the public production
// decisions. Each step is applied from its recorded inputs alone. Expected
// fields are decoded separately and compared.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import lo "../../../odin/loopops"

STATE_VARS := [?]string {
	"op", "inStep", "inGate", "inTable", "inExplicit", "inStored", "inPresent", "inEvidence", "inGates",
	"inMutation", "inWarnings", "inEndpoint", "inReview", "inStorePos", "decision", "target", "ready",
	"issues", "warnings", "exitCode",
}

FROM_STEP :: "explicit-step"
GATE_STEP :: "gate-step"
GATE :: "review"
EXPLICIT_ID :: 7
STORED_ID :: 9

Op :: enum u8 {Init, Recover, Baseline, Readiness, Route}

Action :: struct {
	op:                                                  Op,
	step, gate, explicit, stored:                        bool,
	present, evidence, gates, endpoint, review:          bool,
	table, mutation, warnings, store_pos:                int,
}

Observed :: struct {
	decision:                             string,
	target, issues, warnings, exit_code:  int,
	ready:                                bool,
}

State :: struct {
	observed: Observed,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(row: q.Record, name: string, lo_bound, hi_bound: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(row, name), int) or_return
	if x < lo_bound || x > hi_bound { return 0, fault("integer outside the model alphabet") }
	return x, nil
}

flag :: proc(row: q.Record, name: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(row, name))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "op")) or_return
	switch name {
	case "init": r.op = .Init
	case "recover": r.op = .Recover
	case "baseline": r.op = .Baseline
	case "readiness": r.op = .Readiness
	case "route": r.op = .Route
	case: return r, fault("unknown op")
	}
	r.step = flag(row, "inStep") or_return
	r.gate = flag(row, "inGate") or_return
	r.table = ranged(row, "inTable", 0, 2) or_return
	r.explicit = flag(row, "inExplicit") or_return
	r.stored = flag(row, "inStored") or_return
	r.present = flag(row, "inPresent") or_return
	r.evidence = flag(row, "inEvidence") or_return
	r.gates = flag(row, "inGates") or_return
	r.mutation = ranged(row, "inMutation", 0, 3) or_return
	r.warnings = ranged(row, "inWarnings", 0, 2) or_return
	r.endpoint = flag(row, "inEndpoint") or_return
	r.review = flag(row, "inReview") or_return
	r.store_pos = ranged(row, "inStorePos", 0, 2) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Observed, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.decision = q.expect_string(q.field_value(row, "decision")) or_return
	r.target = ranged(row, "target", 0, 9) or_return
	r.ready = flag(row, "ready") or_return
	r.issues = ranged(row, "issues", 0, 14) or_return
	r.warnings = ranged(row, "warnings", 0, 2) or_return
	r.exit_code = ranged(row, "exitCode", 0, 2) or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s.observed = {decision = "none"}
	return true
}

recover :: proc(action: Action) -> Observed {
	table: [1]lo.Gate = {{GATE if action.table == 1 else "other", GATE_STEP}}
	step, reason := lo.select_recovery(action.step, FROM_STEP, action.gate, GATE, table[:min(action.table, 1)])
	r := Observed{exit_code = lo.selector_exit(reason)}
	switch reason {
	case .None: r.decision = "selected"
	case .Conflicting_Selector: r.decision = "conflicting"
	case .Missing_Selector: r.decision = "missing"
	case .No_Gates: r.decision = "noGates"
	case .Gate_Not_Found: r.decision = "gateNotFound"
	}
	if step == FROM_STEP { r.target = 1 }
	if step == GATE_STEP { r.target = 2 }
	return r
}

baseline :: proc(action: Action) -> Observed {
	id, reason := lo.select_baseline(action.explicit, EXPLICIT_ID, action.stored, STORED_ID)
	r := Observed{target = int(id), decision = "selected"}
	if reason == .Missing_Baseline {
		r.decision, r.exit_code = "missingBaseline", lo.EXIT_REFUSED
	}
	return r
}

readiness :: proc(action: Action) -> Observed {
	commands := [2]int{0, 1}
	meta := lo.Loop_Metadata{
		present = action.present,
		evidence_required = action.evidence, runtime_owned = action.evidence, has_gates = action.gates,
		plan_required = true, plan_pattern = true,
		has_mutation = action.mutation != 0,
		write_roots = action.mutation == 1 || action.mutation == 2,
		scratch = action.mutation == 1 || action.mutation == 2,
		commit = action.mutation == 1 || action.mutation == 2,
		push = action.mutation == 1,
		has_process = true, nested_riela = true, nested_codex = true, backends = true,
		commands = commands[:action.warnings],
	}
	report := lo.evaluate_readiness(meta)
	return {
		decision = "evaluated" if report.outcome == .Evaluated else "noLoop",
		ready = report.ready, issues = report.n, warnings = len(report.warnings),
		exit_code = lo.readiness_exit(report),
	}
}

route :: proc(action: Action) -> Observed {
	tail: [8]string
	n := 0
	add :: proc(tail: ^[8]string, n: ^int, token: string) {
		tail[n^] = token
		n^ += 1
	}
	if action.store_pos == 1 {
		add(&tail, &n, "--store")
		add(&tail, &n, "/s")
	}
	if action.review { add(&tail, &n, "--verify") }
	if action.endpoint { add(&tail, &n, "--endpoint=local") }
	add(&tail, &n, "file")
	if action.store_pos == 2 {
		add(&tail, &n, "--store")
		add(&tail, &n, "/s")
	}
	selected, refusal := lo.classify_start(tail[:n])
	r := Observed{exit_code = lo.start_exit(refusal)}
	#partial switch refusal {
	case .Remote_Unsupported: r.decision = "remote"
	case .Misplaced_Store: r.decision = "misplaced"
	case .None:
		switch selected {
		case .Review: r.decision = "review"
		case .Durable: r.decision = "durable"
		case .Standalone: r.decision = "standalone"
		}
	case: r.decision = "unexpected"
	}
	return r
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	switch action.op {
	case .Init: return false
	case .Recover: s.observed = recover(action)
	case .Baseline: s.observed = baseline(action)
	case .Readiness: s.observed = readiness(action)
	case .Route: s.observed = route(action)
	}
	return true
}

compare :: proc(s: ^State, expected: Observed, diffs: ^[dynamic]q.Field_Diff) -> bool {
	a := s.observed
	ok := q.check_field(diffs, "decision", expected.decision, a.decision)
	ok = q.check_field(diffs, "target", expected.target, a.target) && ok
	ok = q.check_field(diffs, "ready", expected.ready, a.ready) && ok
	ok = q.check_field(diffs, "issues", expected.issues, a.issues) && ok
	ok = q.check_field(diffs, "warnings", expected.warnings, a.warnings) && ok
	ok = q.check_field(diffs, "exitCode", expected.exit_code, a.exit_code) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init: return "init"
	case .Recover: return "recover"
	case .Baseline: return "baseline"
	case .Readiness: return "readiness"
	case .Route: return "route"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Observed, Action){
		name            = "loopops",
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
