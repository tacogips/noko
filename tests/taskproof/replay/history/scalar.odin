#+build darwin
package history

import "core:fmt"
import "core:mem"
import tc "../../../../odin/taskcommand"

@(private)
START :: `{"id":"d","task_id":"t","attempt_id":"a","producer":"runner","kind":{"kind":"start"},"created_at":"now"}`
@(private)
PROPOSAL_KIND :: `"producer":"human","kind":{"kind":"proposeWorkflowChange","proposal":{}},"reason":"fixture","caused_by":[],"created_at":"now"`

@(private)
Scalar_Guard :: struct {
	section, limit: string,
	code: tc.Guard_Code,
	missing: tc.Missing_Policy_Fact,
}

@(private)
scalar_guard :: proc(kind: string) -> (value_out: Scalar_Guard, success: bool) {
	switch kind {
	case "attempt": return {"budget", "maxAttempts", .Attempt_Budget, .Attempts}, true
	case "token": return {"budget", "maxTotalTokens", .Token_Budget, .Tokens}, true
	case "wall": return {"budget", "maxWallClockMs", .Wall_Clock_Budget, .Wall_Clock}, true
	case "proposal": return {"budget", "maxProposals", .Proposal_Budget, .Proposals}, true
	case "visits": return {"convergence", "maxGateVisits", .Gate_Visits, .Convergence}, true
	case "rounds": return {"convergence", "maxRepeatedFindingRounds", .Repeated_Findings, .Convergence}, true
	case "stall": return {"inactivity", "stallTimeoutMs", .Inactivity, .Inactivity}, true
	}
	return {}, false
}

@(private)
prior_cost :: proc(id, costs: string, a: mem.Allocator) -> tc.Prior_Attempt {
	return {id = id, session = id, payload = fmt.aprintf(
		`{{"id":"%s","sessionId":"%s","taskId":"t","outcome":{{"sessionStatus":"suspended","costs":%s}}}}`,
		id, id, costs, allocator = a)}
}

@(private)
cost_row :: proc(value: u64, a: mem.Allocator) -> string {
	return fmt.aprintf(`[{{"stepExecutionId":"e","totalTokens":%d}}]`, value, allocator = a)
}

@(private)
scalar :: proc(s: Site, operation: Input, a: mem.Allocator) -> (value_out: Output, success: bool) {
	kind, edge := operation.kind, operation.edge
	guard, legal := scalar_guard(kind)
	limit: u128 = 2
	count: u64 = 1
	known := edge != "unknown"
	input := tc.Acceptance_Input{task_id = "t", prior_count = {true, 0}}
	phase := tc.Policy_Phase.Candidate
	source := "{}"
	priors: [2]tc.Prior_Attempt
	decisions: [4]tc.Row_Text
	binding := [1]tc.Runner_Start_Binding{{"d", "t", "a", "s", "s", "now"}}
	if legal {
		ceiling := u64(max(i64) / tc.NANOS_PER_MILLI) if kind == "wall" || kind == "stall" else max(u64)
		switch edge {
		case "disabled", "below":
		case "zero": limit, count = 0, 0
		case "equal", "unknown": count = 2
		case "over": count = 3
		case "maximum": limit, count = u128(ceiling), ceiling
		case "overflow": limit = u128(ceiling) + 1
		case: return {}, fail(s, "input.edge", "scalar limit edge", edge)
		}
		if edge != "disabled" {
			extra := ""
			if kind == "stall" {extra = `,"monitorIntervalMs":1,"heartbeatBackends":["local"]`}
			source = fmt.aprintf(`{{"guard":{{"onViolation":"warn","%s":{{"%s":%d%s}}}}}}`,
				guard.section, guard.limit, limit, extra, allocator = a)
		}
	} else {
		switch kind {
		case "monitor":
			interval: int
			switch edge {
			case "zero": interval = 0
			case "equal": interval = 50
			case "over": interval = 51
			case: return {}, fail(s, "input.edge", "monitor interval edge", edge)
			}
			source = fmt.aprintf(`{{"guard":{{"onViolation":"warn","inactivity":{{"stallTimeoutMs":50,"monitorIntervalMs":%d,"heartbeatBackends":["local"]}}}}}}`, interval, allocator = a)
		case "cost":
			kind = "token"
			source = `{"guard":{"onViolation":"warn","budget":{"maxTotalTokens":7}}}`
		case "binding":
			kind = "proposal"
			source = `{"guard":{"onViolation":"warn","budget":{"maxProposals":1}}}`
		case: return {}, fail(s, "input.kind", "History scalar kind", kind)
		}
		guard, _ = scalar_guard(kind)
	}
	task, parsed := tc.json_parse(source, a)
	if !parsed {return {}, fail(s, "scalar.policy", "valid JSON", source)}
	input.task = task
	if operation.kind == "cost" {
		switch edge {
		case "last":
			priors[0] = prior_cost("a", `[{"stepExecutionId":"e","totalTokens":7},{"stepExecutionId":"e","totalTokens":2}]`, a)
			input.prior = priors[:1]
		case "missing_last":
			priors[0] = prior_cost("a", `[{"stepExecutionId":"e","totalTokens":7},{"stepExecutionId":"e"}]`, a)
			input.prior = priors[:1]
		case "distinct_attempts", "saturated":
			priors = {prior_cost("a", cost_row(max(u64) if edge == "saturated" else 7, a), a),
				prior_cost("b", cost_row(2, a), a)}
			input.prior = priors[:]
		case: return {}, fail(s, "input.edge", "cost history edge", edge)
		}
		input.prior_count.value = u64(len(input.prior))
	} else if operation.kind == "binding" {
		decisions[0] = {"d", START}
		input.decisions = decisions[:1]
		switch edge {
		case "bound": input.runner_starts = binding[:]
		case "unbound":
			binding[0].row_session = "other"
			input.runner_starts = binding[:]
		case "malformed": decisions[0] = {"d", "{}"}
		case "proposal":
			decisions[1] = {"p", `{"id":"p","task_id":"t","attempt_id":"a",` + PROPOSAL_KIND + "}"}
			input.runner_starts = binding[:]
			input.decisions = decisions[:2]
		case: return {}, fail(s, "input.edge", "binding edge", edge)
		}
	} else if legal && edge != "overflow" {
		switch kind {
		case "attempt": input.prior_count = {known, count}
		case "token", "wall":
			priors[0] = prior_cost("a", cost_row(count, a), a)
			priors[0].stored = {loaded = true, status = "suspended", timed = true, duration_ms = count}
			input.prior = priors[:1]
			if !known {
				priors[1] = prior_cost("b", `[{"stepExecutionId":"e"}]`, a)
				input.prior = priors[:]
			}
			input.prior_count.value = u64(len(input.prior))
		case "stall":
			phase = .Live
			input.live.idle_ms = {known, count}
		case "proposal":
			if edge == "maximum" {
				// The live policy accepts an already metered proposal lower bound.
				phase = .Live
				input.live.prior.proposals = {true, count}
				input.live.current.proposals.known = true
				break
			}
			for i in 0 ..< int(count) {
				id := fmt.aprintf("proposal-%d", i, allocator = a)
				decisions[i] = {id, fmt.aprintf(`{{"id":"%s","task_id":"t","attempt_id":"a",%s}}`,
					id, PROPOSAL_KIND, allocator = a)}
			}
			if !known {decisions[int(count)] = {"missing", "{}"}}
			input.decisions = decisions[:int(count) + int(!known)]
		case "visits", "rounds":
			if edge == "maximum" {break}
			// Use an accepted zero-round row at the zero rounds threshold.
			// For visits, an empty first-candidate history is a known zero.
			if kind == "visits" && count == 0 {break}
			b, err := make([dynamic]string, 0, 4, a)
			if err != nil {return {}, fail(s, "scalar.history", "allocated rows", err)}
			if !known && kind == "rounds" {
				if _, push := append(&b, gate_json({"g","e","review","rejected",""}, a)); push != nil {
					return {}, fail(s, "scalar.history", "allocated unknown judgment", push)
				}
			}
			for _ in 0 ..< int(count) + int(kind == "rounds" && count == 0) {
				row := Judgment{"g","e","review","accepted",""}
				if kind == "rounds" && count != 0 {row.verdict, row.finding = "rejected", "A"}
				if _, push := append(&b, gate_json(row, a)); push != nil {
					return {}, fail(s, "scalar.history", "allocated judgment", push)
				}
			}
			list := join_json(b[:], a) or_return
			priors[0] = {id = "a", session = "a", payload = fmt.aprintf(
				`{{"id":"a","sessionId":"a","taskId":"t","outcome":{{"sessionStatus":"completed","gateResults":%s}}}}`, list, allocator = a)}
			input.prior = priors[:1]
			if !known && kind == "visits" {
				priors[1] = {id = "b", session = "b", payload = "{}"}
				input.prior = priors[:]
			}
			input.prior_count.value = u64(len(input.prior))
		}
	}

	observed: tc.Policy_Assessment
	violation: [1]tc.Guard_Violation
	missing := [1]tc.Missing_Policy_Fact{.Convergence}
	if edge == "maximum" && (kind == "visits" || kind == "rounds") {
		// Supply an already accumulated count to the same threshold decision
		// used by the production fold. All finite histories use assess_run.
		policy, supported := tc.run_policy(input.task)
		if !supported {return {}, fail(s, "scalar.limit", "supported convergence policy", source)}
		parsed_limit := policy.max_visits if kind == "visits" else policy.max_rounds
		same(s, "scalar.limit", tc.Policy_Limit{true, count}, parsed_limit) or_return
		counts := tc.Convergence_Counts{visits = count}
		if kind == "rounds" {counts.rounds, counts.had_last = count, true}
		decision := tc.compare_convergence(policy, counts)
		observed = {validity = .Valid, phase = .Candidate, policy = policy}
		if decision.visits_exceeded || decision.rounds_reached {
			code := tc.Guard_Code.Gate_Visits if decision.visits_exceeded else tc.Guard_Code.Repeated_Findings
			violation[0] = {code, "g"}
			observed.violations = violation[:]
		}
		if decision.missing_rounds {observed.missing = missing[:]}
	} else {
		observed = tc.assess_run(input, phase, a)
	}
	out: Output
	if phase == .Candidate {
		out.refusal = refusal_name(candidate({phase = "ready", version = 1}, nil, observed).refusal)
	} else {
		switch {
		case observed.validity == .Unsupported: out.refusal = "Guard_Unsupported"
		case observed.validity != .Valid: out.refusal = "Guard_Evidence_Unavailable"
		case len(observed.violations) != 0: out.refusal = "Guard_Exhausted"
		case len(observed.missing) != 0: out.refusal = "Guard_Evidence_Unavailable"
		}
	}
	if len(observed.violations) > 0 {
		same(s, "scalar.violation.count", 1, len(observed.violations)) or_return
		same(s, "scalar.violation.code", guard.code, observed.violations[0].code) or_return
		values, allocation := make([]string, 1, a)
		if allocation != nil {return {}, fail(s, "scalar.violation", "allocated projection", allocation)}
		values[0] = kind
		out.violations = values
	}
	if len(observed.missing) > 0 {
		same(s, "scalar.missing.count", 1, len(observed.missing)) or_return
		same(s, "scalar.missing.fact", guard.missing, observed.missing[0]) or_return
		values, allocation := make([]string, 1, a)
		if allocation != nil {return {}, fail(s, "scalar.missing", "allocated projection", allocation)}
		values[0] = kind
		out.missing = values
	}
	return out, true
}
