package main

// Input alphabet for the review-gate ITF runner. Verdicts retain their
// spelling until dispatch: pass authorizes Verify, approve authorizes Review.
import q "../../../vendor/raven/quint-odin"
import fr ".."
import "core:os"
import "core:mem"

Operation :: enum { Init, Advance, Retry, Converge, Cancel, Skip }
Verdict :: enum { Empty, Pass, Approve, Reject, Repair, Accept, Invalid, Cancelled }

operation :: proc(s: string) -> (Operation, bool) {
	switch s {
	case "init": return .Init, true
	case "advance": return .Advance, true
	case "retry": return .Retry, true
	case "converge": return .Converge, true
	case "cancel": return .Cancel, true
	case "skip": return .Skip, true
	}
	return {}, false
}

verdict :: proc(s: string) -> (Verdict, bool) {
	switch s {
	case "": return .Empty, true
	case "pass": return .Pass, true
	case "approve": return .Approve, true
	case "reject": return .Reject, true
	case "repair": return .Repair, true
	case "accept": return .Accept, true
	case "invalid": return .Invalid, true
	case "cancelled": return .Cancelled, true
	}
	return {}, false
}

// A passed result is meaningful only for the role that produced it.
role_verdict :: proc(role: fr.Review_Role, v: Verdict) -> fr.Review_Verdict {
	switch role {
	case .Verify:
		if v == .Pass { return .Passed }
	case .Review:
		if v == .Approve { return .Passed }
		if v == .Reject { return .Rejected }
	case .Repair:
		if v == .Repair { return .Repaired }
	case .Accept:
		if v == .Accept { return .Accepted }
	}
	return .Invalid
}

// Each ITF operation drives the same ticket and settlement functions as the
// local runner. Only the operation supplies inputs. Observations never enter
// the state machine, including on row zero and after a stopped attempt.
Action :: struct {
	op: Operation,
	v: Verdict,
	attempt, revision: u64,
	limit: u32,
}
Expected :: struct {
	attempt, revision, total: u64,
	limit, used: u32,
	pending, cause: string,
	verified, approved, stopped, accepted: bool,
}
State :: struct {
	gate: fr.Review_Gate,
	sched: fr.Sched,
	total: u64,
	converged: bool,
}

bad :: proc() -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, "invalid review operation", 0}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (x: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"st", "inp"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "verdict", "attempt", "revision", "limit"}) or_return
	op := q.expect_string(q.field_value(r, "op")) or_return
	v := q.expect_string(q.field_value(r, "verdict")) or_return
	ok: bool
	x.op, ok = operation(op)
	if !ok {return {}, bad()}
	x.v, ok = verdict(v)
	if !ok {return {}, bad()}
	x.attempt = q.expect_int(q.field_value(r, "attempt"), u64) or_return
	x.revision = q.expect_int(q.field_value(r, "revision"), u64) or_return
	x.limit = q.expect_int(q.field_value(r, "limit"), u32) or_return
	if x.op == .Advance {
		if x.attempt == 0 || x.v == .Empty || x.limit != 0 {return {}, bad()}
	} else {
		if x.attempt != 0 || x.revision != 0 || x.v != .Empty {return {}, bad()}
		if x.op == .Init {
			if x.limit == 0 || x.limit > 7 {return {}, bad()}
		} else if x.limit != 0 {return {}, bad()}
	}
	return x, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(r, {"attempt", "revision", "limit", "used", "total", "pending",
	                           "cause", "verified", "approved", "stopped", "accepted"}) or_return
	e.attempt = q.expect_int(q.field_value(r, "attempt"), u64) or_return
	e.revision = q.expect_int(q.field_value(r, "revision"), u64) or_return
	e.limit = q.expect_int(q.field_value(r, "limit"), u32) or_return
	e.used = q.expect_int(q.field_value(r, "used"), u32) or_return
	e.total = q.expect_int(q.field_value(r, "total"), u64) or_return
	e.pending = q.expect_string(q.field_value(r, "pending")) or_return
	e.cause = q.expect_string(q.field_value(r, "cause")) or_return
	e.verified = q.expect_bool(q.field_value(r, "verified")) or_return
	e.approved = q.expect_bool(q.field_value(r, "approved")) or_return
	e.stopped = q.expect_bool(q.field_value(r, "stopped")) or_return
	e.accepted = q.expect_bool(q.field_value(r, "accepted")) or_return
	return e, nil
}

start :: proc(s: ^State, attempt: u64, limit: u32) -> bool {
	index := int(s.gate.pending)
	if index >= len(s.gate.steps) {return false}
	plan := fr.Plan{admitted = true, entry = s.gate.steps[index]}
	ok: bool
	s.sched, ok = fr.sched_init(&plan, attempt, limit)
	s.converged = false
	return ok
}

apply_init :: proc(s: ^State, x: Action) -> bool {
	if x.op != .Init {return false}
	s^ = {}
	return fr.review_bind(&s.gate, {0, 1, 2, 3}) && start(s, 1, x.limit)
}

stop :: proc(s: ^State, cause: fr.Term) {
	fr.sched_stop(&s.sched, cause)
}

apply_step :: proc(s: ^State, x: Action) -> bool {
	if x.op == .Init {return false}
	if fr.sched_terminal(&s.sched) {
		if x.op != .Retry || !fr.review_retry_allowed(&s.gate, &s.sched, s.converged) {return true}
		if s.sched.run_id == max(u64) {return false}
		gate, ok := fr.review_restart(&s.gate)
		if !ok {return false}
		s.gate = gate
		return start(s, s.sched.run_id + 1, s.sched.limit)
	}
	switch x.op {
	case .Init: return false
	case .Cancel: stop(s, .Cancelled)
	case .Retry, .Skip: // no permission to change the current cursor
	case .Converge, .Advance:
		if x.op == .Converge && s.sched.used < s.sched.limit {
			stop(s, .Failed)
			s.converged = true
			return true
		}
		role := s.gate.pending
		t, issued := fr.review_issue(&s.gate, &s.sched, role)
		if !issued {return s.sched.cause == .Step_Limit}
		if x.op == .Converge {return false}
		s.total += 1
		if x.v == .Cancelled {
			if !fr.review_fail(&s.gate, &s.sched, t, .Cancelled, false) {return false}
		} else if x.attempt != t.run_id ||
		          !fr.review_settle(&s.gate, &s.sched, t, role, x.revision, role_verdict(role, x.v)) {
			if !fr.review_fail(&s.gate, &s.sched, t, .Failed, false) {return false}
		}
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	g, m := &s.gate, &s.sched
	pending := "unexpected"
	switch g.pending {
	case .Verify: pending = "verify"
	case .Review: pending = "review"
	case .Repair: pending = "repair"
	case .Accept: pending = "accept"
	}
	if g.accepted {pending = "done"}
	cause := ""
	switch m.cause {
	case .None:
	case .Succeeded: cause = "complete"
	case .Step_Limit: cause = "exhausted"
	case .Failed: cause = "converged" if s.converged else "failed"
	case .Cancelled: cause = "cancelled"
	case .Timeout, .Internal, .Out_Of_Memory: cause = "unexpected"
	}
	ok := q.check_field(diffs, "attempt", e.attempt, m.run_id)
	ok = q.check_field(diffs, "revision", e.revision, g.revision) && ok
	ok = q.check_field(diffs, "limit", e.limit, m.limit) && ok
	ok = q.check_field(diffs, "used", e.used, m.used) && ok
	ok = q.check_field(diffs, "total", e.total, s.total) && ok
	ok = q.check_field(diffs, "pending", e.pending, pending) && ok
	ok = q.check_field(diffs, "cause", e.cause, cause) && ok
	ok = q.check_field(diffs, "verified", e.verified, g.verified) && ok
	ok = q.check_field(diffs, "approved", e.approved, g.approved) && ok
	ok = q.check_field(diffs, "stopped", e.stopped, fr.sched_terminal(m)) && ok
	ok = q.check_field(diffs, "accepted", e.accepted, g.accepted) && ok
	return ok
}

action_name :: proc(x: Action) -> string {
	switch x.op {
	case .Init: return "init"
	case .Advance: return "advance"
	case .Retry: return "retry"
	case .Converge: return "converge"
	case .Cancel: return "cancel"
	case .Skip: return "skip"
	}
	return "unexpected"
}

main :: proc() {
	if len(os.args) > 1 && os.args[1] == "--retirement" {
		os.args[1] = os.args[0]
		os.args = os.args[1:]
		driver := q.Driver(State, Retirement_Expected, Retirement_Action){name = "review_retirement", decode_action = decode_retirement_action, decode_expected = decode_retirement_expected, apply_init = retirement_init, apply_step = retirement_step, compare = retirement_compare, action_name = retirement_name}
		os.exit(q.run_cli(driver))
	}
	driver := q.Driver(State, Expected, Action){
		name = "review_gate", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name,
	}
	os.exit(q.run_cli(driver))
}
