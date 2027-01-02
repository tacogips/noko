// Pure projection, paging and label decisions of the local review loop reads
// (docs/migration/noko-graphql-loop-evidence.md). Value types only. No effect,
// no host import. Every bound is checked before anything is appended.
package loopviews

MAX_RUNS :: 8
MAX_ROWS :: 128
MAX_GATES :: 128
PAGE_DEFAULT :: 50
PAGE_MAX :: 50

Role :: enum u8 {Verify, Review, Repair, Accept}
Verdict :: enum u8 {None, Passed, Rejected, Repaired, Accepted}
Disposition :: enum u8 {Success, Failure, Unlaunched, Uncertain}
Decision :: enum u8 {Passed, Rejected, Accepted}
Status :: enum u8 {
	Incomplete,
	Succeeded,
	Failed,
	Step_Limit,
	Timeout,
	Cancelled,
	Stalled,
	Ambiguous,
	Exhausted,
	Internal,
	Out_Of_Memory,
}

// The fixed contract two runs must share before their gates are compared.
Contract :: struct {
	definition:            [32]u8,
	steps:                 [4]u32,
	verifier:              [32]u8,
	max_visits, max_equal: u32,
}

// One closed role receipt, in closure order.
Closed :: struct {
	role:            Role,
	step, execution: u32,
	disposition:     Disposition,
	verdict:         Verdict,
}

Step_Row :: struct {
	step, execution: u32,
	disposition:     Disposition,
}

Gate_Row :: struct {
	decision:        Decision,
	step, execution: u32,
}

Session :: struct {
	id, revision: u64,
	contract:     Contract,
	status:       Status,
	rows:         [MAX_ROWS]Step_Row,
	n_rows:       int,
	gates:        [MAX_GATES]Gate_Row,
	n_gates:      int,
}

status_label :: proc "contextless" (s: Status) -> string {
	switch s {
	case .Incomplete: return "incomplete"
	case .Succeeded: return "succeeded"
	case .Failed: return "failed"
	case .Step_Limit: return "step_limit"
	case .Timeout: return "timeout"
	case .Cancelled: return "cancelled"
	case .Stalled: return "stalled"
	case .Ambiguous: return "ambiguous"
	case .Exhausted: return "exhausted"
	case .Internal: return "internal"
	case .Out_Of_Memory: return "out_of_memory"
	}
	return "incomplete"
}

status_parse :: proc "contextless" (text: string) -> (Status, bool) {
	for s in Status {
		if status_label(s) == text { return s, true }
	}
	return .Incomplete, false
}

decision_label :: proc "contextless" (d: Decision) -> string {
	switch d {
	case .Passed: return "passed"
	case .Rejected: return "rejected"
	case .Accepted: return "accepted"
	}
	return "rejected"
}

decision_parse :: proc "contextless" (text: string) -> (Decision, bool) {
	for d in Decision {
		if decision_label(d) == text { return d, true }
	}
	return .Rejected, false
}

disposition_label :: proc "contextless" (d: Disposition) -> string {
	switch d {
	case .Success: return "success"
	case .Failure: return "failure"
	case .Unlaunched: return "unlaunched"
	case .Uncertain: return "uncertain"
	}
	return "uncertain"
}

// Build one session from replayed closed receipts. A pass never implies
// acceptance. Acceptance needs a successful terminal and the replayed gate.
// A false answer leaves the whole value zero.
project :: proc(
	out: ^Session, id, revision: u64, contract: Contract, status: Status, accepted: bool, rows: []Closed,
) -> (ok: bool) {
	if out == nil { return false }
	out^ = {}
	defer if !ok { out^ = {} }
	if id == 0 || revision == 0 || len(rows) > MAX_ROWS { return false }
	out.id, out.revision, out.contract, out.status = id, revision, contract, status
	accepted_rows := 0
	for row in rows {
		if row.execution == 0 { return false }
		out.rows[out.n_rows] = {row.step, row.execution, row.disposition}
		out.n_rows += 1
		if row.disposition != .Success { continue }
		decision: Decision
		switch row.role {
		case .Verify, .Repair: continue
		case .Review:
			#partial switch row.verdict {
			case .Passed: decision = .Passed
			case .Rejected: decision = .Rejected
			case: return false
			}
		case .Accept:
			if row.verdict != .Accepted || status != .Succeeded || !accepted { return false }
			decision = .Accepted
			accepted_rows += 1
		}
		if out.n_gates >= MAX_GATES { return false }
		out.gates[out.n_gates] = {decision, row.step, row.execution}
		out.n_gates += 1
	}
	// A successful review run has exactly one acceptance.
	if (status == .Succeeded) != (accepted_rows == 1) { return false }
	return true
}

Filter :: struct {
	workflow: Maybe([32]u8),
	status:   Maybe(Status),
	decision: Maybe(Decision),
	limit:    int,
}

matches :: proc(s: ^Session, f: Filter) -> bool {
	if want, has := f.workflow.?; has && s.contract.definition != want { return false }
	if want, has := f.status.?; has && s.status != want { return false }
	if want, has := f.decision.?; has {
		for g in s.gates[:s.n_gates] {
			if g.decision == want { return true }
		}
		return false
	}
	return true
}

// Select matching sessions of a strictly ascending list, then apply the limit.
// The indices refer to the input. Matching runs keep all of their gates.
page :: proc(sessions: []^Session, f: Filter, out: ^[MAX_RUNS]int) -> (n: int, ok: bool) {
	if out == nil || len(sessions) > MAX_RUNS || f.limit < 1 || f.limit > PAGE_MAX { return 0, false }
	for s, i in sessions {
		if s == nil || (i > 0 && sessions[i - 1].id >= s.id) { return 0, false }
	}
	for s, i in sessions {
		if n == f.limit { break }
		if matches(s, f) {
			out[n] = i
			n += 1
		}
	}
	return n, true
}

// Totals of one selected page. At most MAX_RUNS times MAX_GATES.
totals :: proc(sessions: []^Session, selected: []int) -> (count, gates: int, ok: bool) {
	if len(selected) > MAX_RUNS { return 0, 0, false }
	for i in selected {
		if i < 0 || i >= len(sessions) || sessions[i].n_gates < 0 || sessions[i].n_gates > MAX_GATES { return 0, 0, false }
		gates += sessions[i].n_gates
	}
	return len(selected), gates, true
}
