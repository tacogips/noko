package main

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import tp "../../../odin/turnproposal"
import wb "../../../odin/workboard"

Action :: struct {
	op, actor, changed, receipt, cut: string,
	now: i64,
}

Result :: struct {
	status: string,
	tokens, commands: int,
	prepared: bool,
	dispatches, revision: int,
	ack: bool,
}

State :: struct {
	result: Result,
	accepted: bool,
}

decode_action :: proc(row: q.Record, allocator: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	inp := q.expect_record(q.field_value(row, "input")) or_return
	out.op = q.expect_string(q.field_value(inp, "op")) or_return
	out.actor = q.expect_string(q.field_value(inp, "actor")) or_return
	out.changed = q.expect_string(q.field_value(inp, "changed")) or_return
	out.receipt = q.expect_string(q.field_value(inp, "receipt")) or_return
	out.cut = q.expect_string(q.field_value(inp, "cut")) or_return
	out.now = q.expect_int(q.field_value(inp, "now"), i64) or_return
	return
}

decode_expected :: proc(row: q.Record, allocator: mem.Allocator) -> (out: State, err: q.Decode_Error) {
	result := q.expect_record(q.field_value(row, "result")) or_return
	r := &out.result
	r.status = q.expect_string(q.field_value(result, "status")) or_return
	r.tokens = q.expect_int(q.field_value(result, "tokens"), int) or_return
	r.commands = q.expect_int(q.field_value(result, "commands"), int) or_return
	r.prepared = q.expect_bool(q.field_value(result, "prepared")) or_return
	r.dispatches = q.expect_int(q.field_value(result, "dispatches"), int) or_return
	r.revision = q.expect_int(q.field_value(result, "revision"), int) or_return
	r.ack = q.expect_bool(q.field_value(result, "ack")) or_return
	out.accepted = q.expect_bool(q.field_value(row, "accepted")) or_return
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" {return false}
	s^ = {result = {status = "none", revision = 1}, accepted = true}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	r := &s.result
	s.accepted = false
	live := a.changed == "" && tp.live_at(a.now,1,20,20,0,false)
	observed: tp.Receipt_Observation = .Unknown
	if a.receipt == "missing" && r.revision == 1 {observed = .Missing}
	if a.receipt == "exact" && r.revision == 2 {observed = .Exact}
	switch a.op {
	case "preview":
		if r.status == "none" {
			r.status = "Pending"
			s.accepted = true
		}
	case "approve", "reject":
		if a.actor != "cli" && a.actor != "service" {return false}
		if !live || r.status == "none" {return true}
		st: wb.Proposal_Status
		switch r.status {
		case "Pending": st = .Pending
		case "Approved": st = .Approved
		case "Rejected": st = .Rejected
		case: return false
		}
		choice: wb.Proposal_Decision = .Approve if a.op == "approve" else .Reject
		d := wb.proposal_decide(true,{status = st,created_at = 1},choice,a.now)
		if d.err != .None {return true}
		r.status = "Approved" if d.next_status == .Approved else "Rejected"
		r.tokens += int(d.issue_token)
		r.commands += int(d.enqueue_continuation)
		s.accepted = true
	case "prepare":
		if live && r.status == "Approved" && r.commands == 1 && !r.prepared {
			r.prepared = true
			s.accepted = true
		}
	case "deliver":
		fresh := a.changed == "" && tp.live_at(a.now,1,20,20,0,true)
		if tp.dispatch_allowed(r.prepared,r.status == "Approved",r.tokens == 1 && !r.ack,fresh,observed) {
			r.dispatches += 1
			r.revision += 1
			r.ack = a.cut == ""
			s.accepted = true
		}
	case "reconcile":
		if tp.receipt_action(r.prepared,r.ack,observed) == .Reconcile {
			r.ack = true
			s.accepted = true
		}
	case: return false
	}
	return true
}

compare :: proc(s: ^State, e: State, diffs: ^[dynamic]q.Field_Diff) -> bool {
	r, x := s.result, e.result
	ok := q.check_field(diffs,"status",x.status,r.status)
	ok = q.check_field(diffs,"tokens",x.tokens,r.tokens) && ok
	ok = q.check_field(diffs,"commands",x.commands,r.commands) && ok
	ok = q.check_field(diffs,"prepared",x.prepared,r.prepared) && ok
	ok = q.check_field(diffs,"dispatches",x.dispatches,r.dispatches) && ok
	ok = q.check_field(diffs,"revision",x.revision,r.revision) && ok
	ok = q.check_field(diffs,"ack",x.ack,r.ack) && ok
	return q.check_field(diffs,"accepted",e.accepted,s.accepted) && ok
}

name :: proc(a: Action) -> string {return a.op}
cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State,State,Action){
		name = "turn proposal", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = name, cleanup = cleanup,
	}
	os.exit(q.run_cli(driver))
}
