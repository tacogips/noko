package main

import "core:mem"
import "core:os"

import rp "../../../odin/runprogress"
import q "../../../vendor/raven/quint-odin"

VARS := [?]string{"inp", "ledger"}
INPUTS := [?]string{"op", "branch"}
LEDGER := [?]string{"issues", "nudges", "reruns", "handovers", "status"}

Action :: struct {
	op: rp.Watch_Debit,
	branch: u32,
}

Projection :: struct {
	issues, nudges, reruns, handovers: u32,
	status: rp.Watch_Budget_Result,
}

Replay :: struct {
	budget: rp.Watch_Budget,
	reruns, handovers: u32,
	status: rp.Watch_Budget_Result,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

decode_action :: proc(row: q.Record, _: mem.Allocator) -> (a: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, VARS[:]) or_return
	input := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(input, INPUTS[:]) or_return
	a.branch = q.expect_int(q.field_value(input, "branch"), u32) or_return
	if a.branch > 1 {return {}, fault("invalid branch")}
	op := q.expect_string(q.field_value(input, "op")) or_return
	switch op {
	case "init": a.op = .None
	case "issue": a.op = .Issue
	case "nudge": a.op = .Nudge
	case "rerun": a.op = .Rerun
	case "handover": a.op = .Handover
	case: return {}, fault("invalid operation")
	}
	return
}

decode_expected :: proc(row: q.Record, _: mem.Allocator) -> (e: Projection, err: q.Decode_Error) {
	body := q.expect_record(q.field_value(row, "ledger")) or_return
	q.require_exact_fields(body, LEDGER[:]) or_return
	e.issues = q.expect_int(q.field_value(body, "issues"), u32) or_return
	e.nudges = q.expect_int(q.field_value(body, "nudges"), u32) or_return
	e.reruns = q.expect_int(q.field_value(body, "reruns"), u32) or_return
	e.handovers = q.expect_int(q.field_value(body, "handovers"), u32) or_return
	status := q.expect_string(q.field_value(body, "status")) or_return
	switch status {
	case "applied": e.status = .Applied
	case "root_limit": e.status = .Root_Limit
	case "restart_cap": e.status = .Restart_Cap
	case: return {}, fault("invalid status")
	}
	return
}

apply_init :: proc(s: ^Replay, a: Action) -> bool {
	if a != {} {return false}
	s.budget, s.status = rp.watch_debit({limit = 4, replacement_cap = 1}, .Issue, 2)
	return true
}

apply_step :: proc(s: ^Replay, a: Action) -> bool {
	if a.op == .None {return false}
	s.budget, s.status = rp.watch_debit(s.budget, a.op, 1)
	if s.status == .Applied {
		if a.op == .Rerun {s.reruns += 1}
		if a.op == .Handover {s.handovers += 1}
	}
	return true
}

compare :: proc(s: ^Replay, e: Projection, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "issues", e.issues, s.budget.issued)
	ok = q.check_field(diffs, "nudges", e.nudges, s.budget.nudges) && ok
	ok = q.check_field(diffs, "reruns", e.reruns, s.reruns) && ok
	ok = q.check_field(diffs, "handovers", e.handovers, s.handovers) && ok
	ok = q.check_field(diffs, "replacement_total", e.reruns + e.handovers, s.budget.replacements) && ok
	ok = q.check_field(diffs, "status", u8(e.status), u8(s.status)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .None: return "init"
	case .Issue: return "issue"
	case .Nudge: return "nudge"
	case .Rerun: return "rerun"
	case .Handover: return "handover"
	}
	return "invalid"
}

main :: proc() {
	driver := q.Driver(Replay, Projection, Action){
		name = "attemptwatchbudget",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
		action_name = action_name,
	}
	os.exit(q.run_cli(driver))
}
