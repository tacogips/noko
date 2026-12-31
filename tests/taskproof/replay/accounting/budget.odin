package accounting

import "core:fmt"
import "core:mem"
import "core:strings"
import tc "../../../../odin/taskcommand"

@(private)
TASK :: "taskproof"
@(private)
SESSION :: "taskproof-session"
@(private)
STATUS := [?]string{"completed", "failed", "cancelled", "suspended", "unavailable"}

@(private)
meter :: proc(c: ^Cursor, out: ^Fields, arena: mem.Allocator) -> bool {
	count := row_count(c, 8) or_return
	prior, err := make([]tc.Prior_Attempt, count, arena)
	if err != nil {return false}
	for &row, i in prior {
		fields := take(c, 6) or_return
		if fields[0] > 1 || fields[1] >= len(STATUS) || fields[2] > 3 || fields[3] > 1 {return false}
		elapsed := optional(fields[4], fields[5]) or_return
		costs := costs_of(c, false, arena) or_return
		executions := costs_of(c, true, arena) or_return
		if fields[2] != 2 && len(costs) != 0 {return false}

		id := formatted(arena, "attempt%d", i) or_return
		status := STATUS[fields[1]]
		payload_task := TASK if fields[0] == 1 else "foreign-task"
		items := []tc.Json{str(status), {}}
		keys := []string{"sessionStatus", "costs"}
		switch fields[2] {
		case 0: items, keys = items[:1], keys[:1]
		case 1: // null
		case 2: items[1] = array(costs)
		case 3: items[1] = str("bad costs")
		}
		payload := attempt_text(id, payload_task, object(keys, items), arena) or_return
		row = {
			id = id, session = SESSION, payload = payload,
			stored = {loaded = fields[3] == 1, status = "completed", timed = elapsed.enabled,
				duration_ms = elapsed.limit, executions = executions},
		}
	}
	task := tc.json_parse(`{"guard":{"onViolation":"warn","budget":{"maxTotalTokens":1,"maxWallClockMs":1}}}`, arena) or_return
	a := tc.assess_run({task_id = TASK, task = task, prior = prior, prior_count = {true, u64(count)}}, .Candidate, arena)
	if a.validity != .Valid {return false}
	return add(out, {"tokens.known", u64(a.prior.tokens.known)}, {"tokens.value", a.prior.tokens.value},
		{"wall_ms.known", u64(a.prior.wall_ms.known)}, {"wall_ms.value", a.prior.wall_ms.value})
}

@(private)
costs_of :: proc(c: ^Cursor, execution: bool, arena: mem.Allocator) -> (value_out: []tc.Json, ok: bool) {
	n := row_count(c, 3) or_return
	rows, err := make([]tc.Json, n, arena)
	if err != nil {return nil, false}
	for &row in rows {
		f := take(c, 3) or_return
		p := optional(f[1], f[2]) or_return
		id_key, value_key := "stepExecutionId", "totalTokens"
		if execution {id_key, value_key = "executionId", "tokens"}
		id := ""
		if f[0] != 0 {id = formatted(arena, "%d", f[0]) or_return}
		raw: string
		if p.enabled {
			raw = formatted(arena, `{{"%s":"%s","%s":%d}}`, id_key, id, value_key, p.limit) or_return
		} else {
			raw = formatted(arena, `{{"%s":"%s"}}`, id_key, id) or_return
		}
		row = tc.json_parse(raw, arena) or_return
	}
	return rows, true
}

@(private)
admission :: proc(c: ^Cursor, out: ^Fields, arena: mem.Allocator) -> bool {
	f := take(c, 6) or_return
	version := signed(f[0], f[1]) or_return
	fence := signed(f[2], f[3]) or_return
	if f[4] > 1 || f[5] > 1 {return false}
	// An unknown prior attempt count can still carry a lower bound of one.
	limit := 1 if f[4] == 1 else 2
	task := task_budget("maxAttempts", u64(limit), false, arena) or_return
	a := tc.assess_run({task = task, prior_count = {f[5] == 0, 1}}, .Candidate, arena)
	if a.validity != .Valid {return false}
	result := tc.admit_with_policy({
		preflighted = true, runnable_state = true, consistent = true, dependencies_met = true,
		local_placement = true, version = version, expected = version, fence = fence,
	}, a)
	return add(out, {"refusal", u64(result.refusal)}, {"version.negative", u64(result.version < 0)},
		{"version.magnitude", magnitude(result.version)}, {"fence.negative", u64(result.fence < 0)},
		{"fence.magnitude", magnitude(result.fence)})
}

@(private)
signed :: proc(sign, value: u64) -> (value_out: i64, ok: bool) {
	switch sign {
	case 0: if value <= u64(max(i64)) {return i64(value), true}
	case 1:
		if value == u64(max(i64)) + 1 {return min(i64), true}
		if value > 0 && value <= u64(max(i64)) {return -i64(value), true}
	}
	return 0, false
}

@(private)
magnitude :: proc(n: i64) -> u64 {
	return u64(-(n + 1)) + 1 if n < 0 else u64(n)
}

@(private)
attempts :: proc(c: ^Cursor, out: ^Fields, arena: mem.Allocator) -> bool {
	f := take(c, 6) or_return
	phase := phase_of(f[0]) or_return
	if f[1] > 1 || f[2] > 1 {return false}
	limit := optional(f[4], f[5]) or_return
	status := "failed" if f[1] == 1 else "completed"
	outcome := tc.json_parse(formatted(arena, `{{"sessionStatus":"%s"}}`, status) or_return, arena) or_return
	input := tc.Acceptance_Input{
		task_id = TASK, outcome = outcome, prior_count = {f[2] == 1, f[3]},
		current = {loaded = true, status = status, failure_kind = "adapterFailure"},
	}
	if !limit.enabled {
		input.task = object(nil, nil)
		a := tc.assess_run(input, phase, arena)
		if a.validity != .Valid {return false}
		return attempt_fields(out, false, false, 0, violated(a, .Attempt_Budget), missing(a, .Attempts))
	}
	actual := probe_attempt(input, phase, limit.limit, arena) or_return
	applied := probe_attempt(input, phase, 0, arena) or_return
	if !applied.over {return attempt_fields(out, false, false, 0, actual.over, actual.absent)}

	// The count is private. Find the largest inclusive cap the production
	// assessment trips. This also distinguishes max(u64) from wrapping to zero.
	lo, hi := u64(0), max(u64)
	for lo < hi {
		distance := hi - lo
		mid := lo + distance / 2 + distance % 2
		probe := probe_attempt(input, phase, mid, arena) or_return
		if probe.over {lo = mid} else {hi = mid - 1}
	}
	return attempt_fields(out, true, !actual.absent, lo, actual.over, actual.absent)
}

@(private)
Attempt_Probe :: struct {over, absent: bool}

@(private)
probe_attempt :: proc(input: tc.Acceptance_Input, phase: tc.Policy_Phase, limit: u64, arena: mem.Allocator) -> (value_out: Attempt_Probe, ok: bool) {
	facts := input
	facts.task = task_budget("maxAttempts", limit, true, arena) or_return
	a := tc.assess_run(facts, phase, arena)
	return {violated(a, .Attempt_Budget), missing(a, .Attempts)}, a.validity == .Valid
}

@(private)
attempt_fields :: proc(out: ^Fields, applied, known: bool, count: u64, over, absent: bool) -> bool {
	return add(out, {"attempts.applied", u64(applied)}, {"attempts.known", u64(known)}, {"attempts.value", count},
		{"attempts.exceeded", u64(over)}, {"attempts.missing", u64(absent)})
}

@(private)
proposals :: proc(c: ^Cursor, out: ^Fields, arena: mem.Allocator) -> bool {
	decisions, decision_error := make([dynamic]tc.Row_Text, arena)
	starts, start_error := make([dynamic]tc.Runner_Start_Binding, arena)
	if decision_error != nil || start_error != nil {return false}
	for partition in 0 ..< 2 {
		n := row_count(c, 1) or_return
		for _ in 0 ..< n {
			row := take(c, 1) or_return
			id := formatted(arena, "decision%d-%d", partition, len(decisions)) or_return
			attempt := "prior" if partition == 0 else "current"
			raw: string
			switch row[0] {
			case 0, 1:
				kind := `"kind":"proposeWorkflowChange","proposal":{}` if row[0] == 0 else `"kind":"accept"`
				raw = formatted(arena, `{{"id":"%s","task_id":"%s","attempt_id":"%s","producer":"human","kind":{{%s}},"reason":"fixture","caused_by":[],"created_at":"now"}}`,
					id, TASK, attempt, kind) or_return
			case 2, 3:
				raw = formatted(arena, `{{"id":"%s","task_id":"%s","attempt_id":"%s","producer":"runner","kind":{{"kind":"start"}},"created_at":"now"}}`,
					id, TASK, attempt) or_return
				session := "session-prior" if partition == 0 else "session-current"
				bound_session := session if row[0] == 2 else "foreign"
				_, err := append(&starts, tc.Runner_Start_Binding{id, TASK, attempt, session, bound_session, "now"})
				if err != nil {return false}
			case: return false
			}
			_, err := append(&decisions, tc.Row_Text{id, raw})
			if err != nil {return false}
		}
	}
	task := task_budget("maxProposals", 1, false, arena) or_return
	a := tc.assess_run({task_id = TASK, task = task, decisions = decisions[:], runner_starts = starts[:],
		prior_count = {known = true}}, .Candidate, arena)
	if a.validity != .Valid {return false}
	return add(out, {"proposals.known", u64(a.prior.proposals.known)}, {"proposals.value", a.prior.proposals.value})
}

// Format fixed fixture templates with bounded scalar substitutions.
// Odin fmt reserves braces for placeholders. Double literal JSON braces.
@(private)
formatted :: proc(arena: mem.Allocator, format: string, args: ..any) -> (value_out: string, ok: bool) {
	buffer: [1024]byte
	raw := fmt.bprintf(buffer[:], format, ..args)
	if len(raw) >= len(buffer) {return "", false}
	text, err := strings.clone(raw, arena)
	return text, err == nil
}

@(private)
task_budget :: proc(key: string, limit: u64, retry: bool, arena: mem.Allocator) -> (value_out: tc.Json, ok: bool) {
	raw := formatted(arena, `{{"guard":{{"onViolation":"warn","budget":{{"%s":%d}}}},"director":{{"deterministic":{{"rerunOnAdapterFailure":%t}}}}}}`, key, limit, retry) or_return
	return tc.json_parse(raw, arena)
}

// These JSON views borrow their arguments.
@(private)
str :: proc(text: string) -> tc.Json {return {kind = .String, text = text}}
@(private)
array :: proc(items: []tc.Json) -> tc.Json {return {kind = .Array, items = items}}
@(private)
object :: proc(keys: []string, items: []tc.Json) -> tc.Json {return {kind = .Object, keys = keys, items = items}}

@(private)
attempt_text :: proc(id, task: string, outcome: tc.Json, arena: mem.Allocator) -> (value_out: string, ok: bool) {
	keys := []string{"id", "sessionId", "taskId", "outcome"}
	items := []tc.Json{str(id), str(SESSION), str(task), outcome}
	raw := tc.json_text(object(keys, items), false, arena)
	return raw, raw != ""
}

@(private)
violated :: proc(a: tc.Policy_Assessment, code: tc.Guard_Code, gate := "") -> bool {
	for row in a.violations {
		if row.code == code && row.gate_id == gate {return true}
	}
	return false
}

@(private)
missing :: proc(a: tc.Policy_Assessment, fact: tc.Missing_Policy_Fact) -> bool {
	for row in a.missing {
		if row == fact {return true}
	}
	return false
}
