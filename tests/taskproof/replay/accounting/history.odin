package accounting

import "core:mem"
import tc "../../../../odin/taskcommand"

@(private)
Judgment :: struct {
	gate, step, execution, verdict, finding: u64,
}

@(private)
VERDICTS := [?]string{"accepted", "rejected", "needs_work", "skipped"}

@(private)
read_judgments :: proc(c: ^Cursor, arena: mem.Allocator) -> (value_out: []Judgment, ok: bool) {
	n := row_count(c, 5) or_return
	rows, err := make([]Judgment, n, arena)
	if err != nil {return nil, false}
	for &row in rows {
		f := take(c, 5) or_return
		if f[0] == 0 || f[1] == 0 || f[2] == 0 || f[3] > 3 || (f[3] == 0 && f[4] != 0) {return nil, false}
		row = {f[0], f[1], f[2], f[3], f[4]}
	}
	return rows, true
}

@(private)
gate_json :: proc(row: Judgment, arena: mem.Allocator) -> (value_out: tc.Json, ok: bool) {
	findings, note := "", ""
	if row.finding != 0 {
		findings = formatted(arena, `{{"id":"%d","severity":"high","message":"fixture"}}`, row.finding) or_return
	} else if row.verdict == 1 || row.verdict == 2 {
		note = formatted(arena, `"%s"`, tc.BLOCKING_IDENTITIES_NOTE) or_return
	}
	raw := formatted(arena, `{{"gateId":"%d","stepId":"%d","stepExecutionId":"%d","decision":"%s","severityCounts":{{"high":%d,"medium":0,"low":0}},"blockingFindings":[%s],"residualRisks":[],"diagnostics":[%s]}}`,
		row.gate, row.step, row.execution, VERDICTS[row.verdict], int(findings != ""), findings, note) or_return
	return tc.json_parse(raw, arena)
}

@(private)
gate_results :: proc(rows: []Judgment, arena: mem.Allocator) -> (value_out: []tc.Json, ok: bool) {
	gates, err := make([]tc.Json, len(rows), arena)
	if err != nil {return nil, false}
	for row, i in rows {gates[i] = gate_json(row, arena) or_return}
	return gates, true
}

@(private)
gate_evidence :: proc(rows: []tc.Json, arena: mem.Allocator) -> (value_out: []string, ok: bool) {
	evidence, err := make([]string, len(rows), arena)
	if err != nil {return nil, false}
	for row, i in rows {
		keys := []string{"kind", "payload"}
		items := []tc.Json{str("gate"), row}
		evidence[i] = tc.json_text(object(keys, items), false, arena)
		if evidence[i] == "" {return nil, false}
	}
	return evidence, true
}

@(private)
roots_for :: proc(rows: []Judgment, arena: mem.Allocator) -> (value_out: []tc.Json, ok: bool) {
	seen, seen_error := make(map[u64]bool, len(rows), arena)
	if seen_error != nil {return nil, false}
	for row in rows {
		if row.execution in seen {continue}
		if _, fault := map_insert(&seen, row.execution, false); fault != nil {return nil, false}
	}
	roots, err := make([]tc.Json, len(seen), arena)
	if err != nil {return nil, false}
	i := 0
	for row in rows {
		if seen[row.execution] {continue}
		seen[row.execution] = true
		roots[i] = root_json(row.execution, row.step, true, false, false, arena) or_return
		i += 1
	}
	return roots, true
}

@(private)
root_json :: proc(id, step: u64, completed, output, met: bool, arena: mem.Allocator) -> (value_out: tc.Json, ok: bool) {
	status := "completed" if completed else "failed"
	id_text, step_text := "", ""
	if id != 0 {id_text = formatted(arena, "%d", id) or_return}
	if step != 0 {step_text = formatted(arena, "%d", step) or_return}
	value := "null"
	if output {value = formatted(arena, `{{"loopGate":{{"acceptance":{{"met":%t}}}}}}`, met) or_return}
	raw := formatted(arena, `{{"executionId":"%s","stepId":"%s","status":"%s","acceptedOutput":%s}}`,
		id_text, step_text, status, value) or_return
	return tc.json_parse(raw, arena)
}

@(private)
outcome_of :: proc(status: string, gates: []tc.Json, arena: mem.Allocator) -> (value_out: tc.Json, ok: bool) {
	keys := []string{"sessionStatus", "gateResults"}
	items := []tc.Json{str(status), array(gates)}
	raw := tc.json_text(object(keys, items), false, arena)
	if raw == "" {return {}, false}
	return tc.json_parse(raw, arena)
}

@(private)
emit_judgments :: proc(out: ^Fields, rows: []tc.Json) -> bool {
	add(out, {"judgments.count", u64(len(rows))}) or_return
	for row in rows {
		g, s, e: u64
		g = json_id(row, "gateId") or_return
		s = json_id(row, "stepId") or_return
		e = json_id(row, "stepExecutionId") or_return
		decision := tc.json_string(row, "decision") or_return
		verdict := len(VERDICTS)
		for known, i in VERDICTS {
			if decision == known {verdict = i; break}
		}
		findings := tc.json_get(row, "blockingFindings") or_return
		finding := u64(0)
		if len(findings.items) > 1 {return false}
		if len(findings.items) == 1 {finding = json_id(findings.items[0], "id") or_return}
		add(out, {"judgment.gate", g}, {"judgment.step", s}, {"judgment.execution", e},
			{"judgment.verdict", u64(verdict)}, {"judgment.finding", finding}) or_return
	}
	return true
}

@(private)
json_id :: proc(row: tc.Json, key: string) -> (value_out: u64, ok: bool) {
	text := tc.json_string(row, key) or_return
	return decimal(text)
}

@(private)
History_Fixture :: struct {
	prior, current: []Judgment,
	phase: tc.Policy_Phase,
	prior_count: u64,
	sound: bool,
}

@(private)
convergence_task :: proc(visits, rounds: tc.Policy_Limit, arena: mem.Allocator) -> (value_out: tc.Json, ok: bool) {
	visit_limit, round_limit := "null", "null"
	if visits.enabled {visit_limit = formatted(arena, "%d", visits.limit) or_return}
	if rounds.enabled {round_limit = formatted(arena, "%d", rounds.limit) or_return}
	raw := formatted(arena, `{{"guard":{{"onViolation":"warn","convergence":{{"maxGateVisits":%s,"maxRepeatedFindingRounds":%s}}}}}}`, visit_limit, round_limit) or_return
	return tc.json_parse(raw, arena)
}

@(private)
history_input :: proc(f: History_Fixture, arena: mem.Allocator) -> (value_out: tc.Acceptance_Input, ok: bool) {
	prior: []tc.Prior_Attempt
	if f.prior_count != 0 || len(f.prior) != 0 || !f.sound {
		gates := gate_results(f.prior, arena) or_return
		if !f.sound {
			bad, err := make([]tc.Json, len(gates) + 1, arena)
			if err != nil {return {}, false}
			copy(bad, gates)
			bad[len(gates)] = str("corrupt historical judgment")
			gates = bad
		}
		outcome := outcome_of("completed", gates, arena) or_return
		payload := attempt_text("prior", TASK, outcome, arena) or_return
		err: mem.Allocator_Error
		prior, err = make([]tc.Prior_Attempt, 1, arena)
		if err != nil {return {}, false}
		prior[0] = {id = "prior", session = SESSION, payload = payload}
	}
	current_gates := gate_results(f.current, arena) or_return
	evidence := gate_evidence(current_gates, arena) or_return
	roots := roots_for(f.current, arena) or_return
	outcome := outcome_of("completed", current_gates, arena) or_return
	return {
		task_id = TASK, prior = prior, prior_count = {true, f.prior_count},
		evidence = evidence, outcome = outcome,
		current = {loaded = true, status = "completed", executions = roots},
	}, true
}

@(private)
convergence_assessment :: proc(input: tc.Acceptance_Input, phase: tc.Policy_Phase,
	visits, rounds: tc.Policy_Limit, arena: mem.Allocator) -> (value_out: tc.Policy_Assessment, ok: bool) {
	facts := input
	facts.task = object(nil, nil)
	if visits.enabled || rounds.enabled {facts.task = convergence_task(visits, rounds, arena) or_return}
	a := tc.assess_run(facts, phase, arena)
	return a, a.validity == .Valid
}

@(private)
history :: proc(c: ^Cursor, out: ^Fields, arena: mem.Allocator) -> bool {
	f := take(c, 8) or_return
	phase := phase_of(f[0]) or_return
	if f[2] > 1 || f[3] == 0 {return false}
	visits := optional(f[4], f[5]) or_return
	rounds := optional(f[6], f[7]) or_return
	prior := read_judgments(c, arena) or_return
	current := read_judgments(c, arena) or_return
	fixture := History_Fixture{prior, current, phase, f[1], f[2] == 1}
	input := history_input(fixture, arena) or_return
	a := convergence_assessment(input, phase, visits, rounds, arena) or_return
	gate := formatted(arena, "%d", f[3]) or_return

	// Observe the ordered row fields through the report ledger. A corrupt
	// prior is deliberately exercised above and cannot yield folded counts.
	// For the theorem's raw ledger fields, make a second sound observation.
	display := ordered_rows(fixture, arena) or_return
	reading := observe_rounds(fixture, f[3], arena) or_return
	add(out, {"history.visits", reading.visits}, {"history.rounds", reading.rounds},
		{"history.last_finding", reading.last}, {"history.incomplete", u64(reading.incomplete)},
		{"history.visits_exceeded", u64(violated(a, .Gate_Visits, gate))},
		{"history.rounds_exceeded", u64(violated(a, .Repeated_Findings, gate))},
		{"history.missing", u64(missing(a, .Convergence))}) or_return
	return emit_judgments(out, display)
}

@(private)
ordered_rows :: proc(f: History_Fixture, arena: mem.Allocator) -> (value_out: []tc.Json, ok: bool) {
	current := f.current if f.phase != .Candidate else nil
	all, err := make([]Judgment, len(f.prior) + len(current), arena)
	if err != nil {return nil, false}
	copy(all, f.prior)
	copy(all[len(f.prior):], current)
	input := history_input({current = all, sound = true}, arena) or_return
	a := convergence_assessment(input, .Report, {}, {}, arena) or_return
	return a.gate_results, a.gate_history == .Sound
}

@(private)
Round_Reading :: struct {
	visits, rounds, last: u64,
	incomplete: bool,
}

@(private)
observe_rounds :: proc(f: History_Fixture, gate: u64, arena: mem.Allocator) -> (value_out: Round_Reading, ok: bool) {
	probe := f
	probe.sound = true
	if probe.prior_count > 1 {probe.prior_count = 1}
	if len(probe.prior) != 0 {probe.prior_count = 1}
	if probe.phase == .Candidate {probe.current = nil}
	input := history_input(probe, arena) or_return
	gate_text := formatted(arena, "%d", gate) or_return
	upper := u64(len(probe.prior)) + u64(len(probe.current)) + 1
	result: Round_Reading
	result.visits = read_threshold(input, probe.phase, gate_text, upper, .Gate_Visits, arena) or_return
	if result.visits == 0 {return result, true}
	result.rounds = read_threshold(input, probe.phase, gate_text, upper, .Repeated_Findings, arena) or_return

	// Missing convergence is global. Isolate just the target gate before
	// querying the incompleteness bit at an unreachable round threshold.
	isolated := probe
	isolated.prior = gate_only(probe.prior, gate, arena) or_return
	isolated.current = gate_only(probe.current, gate, arena) or_return
	one := history_input(isolated, arena) or_return
	a := convergence_assessment(one, isolated.phase, {}, {true, max(u64)}, arena) or_return
	result.incomplete = missing(a, .Convergence)
	if result.rounds == 0 {return result, true}

	// A rejection with the same last identity is the only one that can
	// raise a nonzero run above its previous size.
	for partition in ([][]Judgment{isolated.prior, isolated.current}) {
		for row in partition {
			if row.finding == 0 || (row.verdict != 1 && row.verdict != 2) {continue}
			next := isolated
			target := &next.current
			if next.phase == .Candidate {target = &next.prior}
			revised, err := make([]Judgment, len(target^) + 1, arena)
			if err != nil {return {}, false}
			copy(revised, target^)
			revised[len(target^)] = row
			target^ = revised
			if next.phase == .Candidate {next.prior_count = 1}
			with_row := history_input(next, arena) or_return
			probed := convergence_assessment(with_row, next.phase, {}, {true, result.rounds + 1}, arena) or_return
			if violated(probed, .Repeated_Findings, gate_text) {
				result.last = row.finding
				return result, true
			}
		}
	}
	return result, true
}

@(private)
gate_only :: proc(rows: []Judgment, gate: u64, arena: mem.Allocator) -> (value_out: []Judgment, ok: bool) {
	count := 0
	for row in rows {if row.gate == gate {count += 1}}
	result, err := make([]Judgment, count, arena)
	if err != nil {return nil, false}
	i := 0
	for row in rows {
		if row.gate == gate {
			result[i] = row
			i += 1
		}
	}
	return result, true
}

@(private)
read_threshold :: proc(input: tc.Acceptance_Input, phase: tc.Policy_Phase, gate: string,
	upper: u64, code: tc.Guard_Code, arena: mem.Allocator) -> (value_out: u64, ok: bool) {
	lo, hi := u64(0), upper
	for lo < hi {
		mid := lo + (hi - lo) / 2 + (hi - lo) % 2
		visits, rounds: tc.Policy_Limit
		if code == .Gate_Visits {visits = {true, mid - 1}} else {rounds = {true, mid}}
		a := convergence_assessment(input, phase, visits, rounds, arena) or_return
		if violated(a, code, gate) {lo = mid} else {hi = mid - 1}
	}
	return lo, true
}
