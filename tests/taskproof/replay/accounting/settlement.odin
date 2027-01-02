package accounting

import "core:mem"
import "core:slice"
import "core:strings"
import tc "../../../../odin/taskcommand"

@(private)
clearance :: proc(c: ^Cursor, out: ^Fields, arena: mem.Allocator) -> bool {
	f := take(c, 2) or_return
	if f[0] > 1 || f[1] > 1 {return false}
	required_count := row_count(c, 2) or_return
	required, alloc := make([]tc.Json, required_count, arena)
	if alloc != nil {return false}
	for &gate in required {
		row := take(c, 2) or_return
		if row[0] == 0 || row[1] == 0 {return false}
		raw := formatted(arena, `{{"id":"%d","stepId":"%d","required":true}}`, row[0], row[1]) or_return
		gate = tc.json_parse(raw, arena) or_return
	}
	rows := read_judgments(c, arena) or_return
	gates := gate_results(rows, arena) or_return
	evidence := gate_evidence(gates, arena) or_return
	root_count := row_count(c, 5) or_return
	roots, err := make([]tc.Json, root_count, arena)
	if err != nil {return false}
	for &root in roots {
		row := take(c, 5) or_return
		if row[2] > 1 || row[3] > 1 || row[4] > row[3] {return false}
		root = root_json(row[0], row[1], row[2] == 1, row[3] == 1, row[4] == 1, arena) or_return
	}

	// The contract fixes the other completion predicates. Exercise the
	// acceptance criterion with real output, and hold stored gate approval
	// independently of that criterion.
	criteria := tc.json_parse(`[{"id":"criterion","statement":"approved output","gateIds":[]}]`, arena) or_return
	completion_keys := []string{"gates", "verification", "acceptance", "requiresHumanAccept"}
	completion_items := []tc.Json{array(required), array(nil), criteria, {kind = .Bool}}
	task_keys := []string{"completion"}
	task_items := []tc.Json{object(completion_keys, completion_items)}
	status := "completed" if f[1] == 1 else "failed"
	outcome := outcome_of(status, gates, arena) or_return
	input := tc.Acceptance_Input{
		task_id = TASK, task = object(task_keys, task_items), outcome = outcome, evidence = evidence,
		current = {loaded = true, status = status, executions = roots}, fresh_projection = f[0] == 1,
	}
	return add(out, {"clearance", u64(tc.acceptance_clear(input, arena))})
}

@(private)
PROJECTION_LEASE :: tc.Lease_Facts{active = true, fence_matches = true, digest_matches = true, unexpired = true}

@(private)
projection :: proc(c: ^Cursor, out: ^Fields, arena: mem.Allocator) -> bool {
	f := take(c, 7) or_return
	if f[0] > 2 {return false}
	for flag in f[1:] {
		if flag > 1 {return false}
	}
	rows := read_judgments(c, arena) or_return
	n := row_count(c, 2) or_return
	violations, alloc := make([]tc.Guard_Violation, n, arena)
	if alloc != nil {return false}
	for &entry in violations {
		row := take(c, 2) or_return
		if row[0] > 6 || ((row[0] == 3 || row[0] == 4) != (row[1] != 0)) {return false}
		gate := ""
		if row[1] != 0 {gate = formatted(arena, "%020d", row[1]) or_return}
		entry = {tc.Guard_Code(row[0]), gate}
	}
	n = row_count(c, 1) or_return
	facts: bit_set[tc.Missing_Policy_Fact]
	for _ in 0 ..< n {
		row := take(c, 1) or_return
		if row[0] > 7 {return false}
		facts += {tc.Missing_Policy_Fact(row[0])}
	}
	missing_facts, err := make([]tc.Missing_Policy_Fact, card(facts), arena)
	if err != nil {return false}
	i := 0
	for fact in tc.Missing_Policy_Fact {
		if fact in facts {missing_facts[i] = fact; i += 1}
	}

	// Tag 5 supplies an abstract assessment, including combinations beyond
	// the report assessor's domain. Read ordered judgments via the actual
	// report ledger; canonicalize the supplied abstract evidence for comparison.
	ordered := ordered_rows({current = rows, phase = .Report}, arena) or_return
	slice.sort_by(violations, proc(a, b: tc.Guard_Violation) -> bool {
		return a.code < b.code if a.code != b.code else a.gate_id < b.gate_id
	})
	used := 0
	for v in violations {
		if used == 0 || violations[used - 1] != v {violations[used] = v; used += 1}
	}
	assessment := tc.Policy_Assessment{
		validity = .Valid, phase = .Report, report_status = .Completed if f[3] == 1 else .Failed,
		policy = {action = .Fail if f[2] == 1 else .Warn, active = f[6] == 0},
		completion = {completed = f[3] == 1, human_required = f[5] == 1, gates_clear = f[4] == 1,
			criteria_clear = true, verifications_clear = true, findings_clear = true},
		hard_limit = f[1] == 1, gate_results = ordered, violations = violations[:used], missing = missing_facts,
	}
	facts_to_settle := tc.Settle_Facts{running = true, lease = PROJECTION_LEASE,
		status = assessment.report_status, version = 2, fence = 1}
	if f[0] == 0 {facts_to_settle.lease.active = false}
	result := tc.settle_with_policy(facts_to_settle, assessment)

	// A denied transition publishes nothing. A rollback discards a valid
	// candidate at the abstract write boundary; SQLite cuts are separate.
	if f[0] == 0 {
		if result.settlement.refusal != .Lease_Lost {
			return add(out, {"snapshot.state (lease denial was bypassed)", max(u64)})
		}
		if result.settlement.version != facts_to_settle.version || result.settlement.fence != facts_to_settle.fence ||
		   result.settlement.state != "" || result.stop {
			return add(out, {"snapshot.state", max(u64)})
		}
		return emit_snapshot(out, 0, false, {}, nil, nil)
	}
	if result.settlement.refusal != .None || result.settlement.version != facts_to_settle.version + 1 ||
	   result.settlement.fence != facts_to_settle.fence + 1 {
		return add(out, {"snapshot.state (native settlement did not advance)", max(u64)})
	}
	if f[0] == 1 {return emit_snapshot(out, 0, false, {}, nil, nil)}
	state: u64
	switch result.settlement.state {
	case "succeeded": state = 1
	case "needsDecision": state = 2
	case "failed": state = 3
	case: state = max(u64)
	}
	return emit_snapshot(out, state, result.stop, assessment.gate_results, assessment.violations, assessment.missing)
}

@(private)
emit_snapshot :: proc(out: ^Fields, state: u64, stop: bool, gates: []tc.Json,
	violations: []tc.Guard_Violation, facts: []tc.Missing_Policy_Fact) -> bool {
	add(out, {"snapshot.state", state}, {"snapshot.stop", u64(stop)}) or_return
	emit_judgments(out, gates) or_return
	add(out, {"violations.count", u64(len(violations))}) or_return
	for v in violations {
		gate := u64(0)
		if v.gate_id != "" {
			gate = decimal(strings.trim_left(v.gate_id, "0")) or_return
		}
		add(out, {"violation.code", u64(v.code)}, {"violation.gate", gate}) or_return
	}
	add(out, {"missing.count", u64(len(facts))}) or_return
	for fact in facts {add(out, {"missing.code", u64(fact)}) or_return}
	return true
}
