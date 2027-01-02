#+build darwin
package history

import "core:fmt"
import "core:mem"
import "core:strings"
import tc "../../../../odin/taskcommand"

@(private)
json_text :: proc(v: tc.Json, key: string) -> string {
	text, _ := tc.json_string(v, key)
	return text
}

@(private)
json_member :: proc(v: tc.Json, key: string) -> tc.Json {
	member, _ := tc.json_get(v, key)
	return member
}

@(private)
names :: proc(s: Site, values: []tc.Guard_Violation, allocator: mem.Allocator) -> (value_out: []string, success: bool) {
	out, err := make([]string, len(values), allocator)
	if err != nil {return nil, fail(s, "violations", "allocated projection", err)}
	for v, i in values {
		name := tc.GUARD_CODE_NAMES[v.code]
		if v.gate_id != "" {
			allocation: mem.Allocator_Error
			name, allocation = strings.concatenate({name, ":", v.gate_id}, allocator)
			if allocation != nil {return nil, fail(s, "violations", "allocated gate violation", allocation)}
		}
		out[i] = name
	}
	return out, true
}

@(private)
missing_names :: proc(s: Site, values: []tc.Missing_Policy_Fact, allocator: mem.Allocator) -> (value_out: []string, success: bool) {
	out, err := make([]string, len(values), allocator)
	if err != nil {return nil, fail(s, "missing", "allocated projection", err)}
	for v, i in values {out[i] = tc.MISSING_POLICY_FACT_NAMES[v]}
	return out, true
}

@(private)
gate_rows :: proc(s: Site, rows: []tc.Json, allocator: mem.Allocator) -> (value_out: []Judgment, success: bool) {
	out, err := make([]Judgment, len(rows), allocator)
	if err != nil {return nil, fail(s, "gateResults", "allocated projection", err)}
	for row, i in rows {
		findings := json_member(row, "blockingFindings")
		if len(findings.items) > 1 {return nil, fail(s, "blockingFindings.count", "0 or 1", len(findings.items))}
		finding := ""
		if len(findings.items) == 1 {finding = json_text(findings.items[0], "id")}
		out[i] = {json_text(row, "gateId"), json_text(row, "stepExecutionId"),
			json_text(row, "stepId"), json_text(row, "decision"), finding}
	}
	return out, true
}

@(private)
gate_json :: proc(j: Judgment, allocator: mem.Allocator) -> string {
	// The caller validates every input string against the finite alphabet.
	findings := "[]"
	if j.finding != "" {
		findings = fmt.aprintf(`[{{"id":"%s","severity":"high","message":"fixture"}}]`, j.finding, allocator = allocator)
	}
	note := `["blocking finding identities unavailable"]` if j.finding == "" && j.verdict != "accepted" else "[]"
	return fmt.aprintf(`{{"gateId":"%s","stepId":"%s","stepExecutionId":"%s","decision":"%s","severityCounts":{{"high":%d,"medium":0,"low":0,"informational":0}},"blockingFindings":%s,"evidenceRefs":[],"residualRisks":[],"diagnostics":%s}}`,
		j.gate, j.step, j.execution, j.verdict, int(j.finding != ""), findings, note, allocator = allocator)
}

@(private)
refusal_name :: proc(r: tc.Run_Refusal) -> string {
	if r == .None {return ""}
	name, _ := fmt.enum_value_to_string(r)
	return name
}

@(private)
candidate :: proc(base: Snapshot, prior: []tc.Prior_Attempt, assessment: tc.Policy_Assessment) -> tc.Advance {
	return tc.admit_with_policy({
		preflighted = true, runnable_state = base.phase == "ready" || base.phase == "scheduled",
		scheduled = base.phase == "scheduled", consistent = true, version = base.version, expected = base.version,
		fence = base.fence, guard_supported = true, dependencies_met = true, local_placement = true,
		prior_attempt = len(prior) > 0, prior_latest = true, prior_generation = 1,
		prior_reconciled = true, prior_superseded = base.fence, rerun_authorized = true,
	}, assessment)
}

@(private)
report_decision :: proc(base: Snapshot, assessment: tc.Policy_Assessment) -> tc.Policy_Settlement {
	return tc.settle_with_policy({running = base.phase == "running",
		lease = {active = true, fence_matches = true, digest_matches = true, unexpired = true},
		status = .Completed, version = base.version, fence = base.fence}, assessment)
}

// Production exposes threshold decisions. Recover the finite counters by
// observing those decisions at successive limits. No judgment fold lives here.
@(private)
convergence_counts :: proc(s: Site, input: tc.Acceptance_Input, phase: tc.Policy_Phase,
                            bound: int, out: ^Output, allocator: mem.Allocator) -> bool {
	facts := input
	fields := [2]string{"guard", "completion"}
	values := [2]tc.Json{{}, json_member(input.task, "completion")}
	facts.task = {kind = .Object, keys = fields[:], items = values[:]}
	// Probe one threshold beyond the input length to detect an overcount,
	// including a phantom visit on an empty history.
	for n in 1 ..= bound + 1 {
		task := fmt.aprintf(`{{"guard":{{"onViolation":"warn","convergence":{{"maxGateVisits":%d,"maxRepeatedFindingRounds":%d}}}}}}`,
			n - 1, n, allocator = allocator)
		probe, parsed := tc.json_parse(task, allocator)
		if !parsed {return fail(s, "convergence.probe.policy", "valid JSON", task)}
		values[0] = json_member(probe, "guard")
		seen := tc.assess_run(facts, phase, allocator)
		same(s, "convergence.probe.validity", tc.Policy_Validity.Valid, seen.validity) or_return
		for v in seen.violations {
			if n > bound {return fail(s, "convergence.probe.count", bound, n)}
			if v.gate_id != "g" && v.gate_id != "h" {
				return fail(s, "convergence.probe.gate", "g or h", v.gate_id)
			}
			#partial switch v.code {
			case .Gate_Visits:
				if v.gate_id == "g" {out.visits_g = u64(n)}
				if v.gate_id == "h" {out.visits_h = u64(n)}
			case .Repeated_Findings:
				if v.gate_id == "g" {out.rounds_g = u64(n)}
				if v.gate_id == "h" {out.rounds_h = u64(n)}
			case: return fail(s, "convergence.probe.violation", "gate visit or round", v)
			}
		}
	}
	return true
}

@(private)
assess :: proc(s: Site, facts: tc.Acceptance_Input, phase: tc.Policy_Phase, base: Snapshot, bound: int,
               allocator: mem.Allocator) -> (value_out: Output, success: bool) {
	observed := tc.assess_run(facts, phase, allocator)
	same(s, "assessment.validity", tc.Policy_Validity.Valid, observed.validity) or_return
	out: Output
	out.rows = gate_rows(s, observed.gate_results, allocator) or_return
	out.violations = names(s, observed.violations, allocator) or_return
	out.missing = missing_names(s, observed.missing, allocator) or_return
	#partial switch phase {
	case .Candidate:
		out.refusal = refusal_name(candidate(base, facts.prior, observed).refusal)
		if out.refusal == "" {out.state = "running"}
	case .Report:
		result := report_decision(base, observed)
		out.state, out.refusal, out.stop = result.settlement.state, refusal_name(result.settlement.refusal), result.stop
		out.clear = tc.guards_clear(observed) && tc.completion_clear(observed.completion)
	case .Human:
		out.clear = tc.acceptance_clear(facts, allocator)
		choice := tc.decide(.Accept, {needs_decision = base.phase == "needsDecision", version = base.version,
			expected = u64(base.version), fence = base.fence, superseded_by_fence = base.fence,
			reconciled = true, latest = true, accept_clear = out.clear})
		if choice.refusal == .Completion_Unmet {
			out.refusal = "Acceptance_Not_Clear"
		} else if choice.refusal != .None {
			out.refusal, _ = fmt.enum_value_to_string(choice.refusal)
		}
		out.state = tc.effect_state(choice.effect) if out.clear else base.phase
	case: return {}, fail(s, "assessment.phase", "Candidate, Report or Human", phase)
	}
	convergence_counts(s, facts, phase, bound, &out, allocator) or_return
	return out, true
}
