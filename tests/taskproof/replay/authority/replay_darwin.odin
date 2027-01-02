#+build darwin
package authority

import "core:crypto/ed25519"
import "core:fmt"
import "core:strings"

import tc "../../../../odin/taskcommand"
import local "../../../../odin/taskreconcile/local"

@(private)
Reply :: struct {
	disposition, refusal, decision: string,
	code: int,
	consumed: bool,
}

@(private)
Replay :: struct {
	store: Store,
	mode: string,
	signing: ed25519.Private_Key,
	predecessor, human: local.Run_Owner,
	owners: [3]local.Run_Owner,
	active: int,
	slots: [3]Approval,
	custody: tc.Run_Custody,
	tickets: [3]tc.Custody_Ticket,
	uncertain: bool,
	expired_at: i64,
	pending_signature: string,
	valid_pending, signed: bool,
	entries, sinks: int,
	human_entry: bool,
}

@(private)
refusal :: proc(reason: string) -> Reply {
	return {disposition = "Refused", refusal = reason}
}

@(private)
result :: proc(disposition: string) -> Reply {return {disposition = disposition}}

@(private)
decision_reply :: proc(facts: tc.Successor_Facts) -> Reply {
	decision := tc.decide_successor(facts)
	if decision.refusal == .None {return {disposition = "Admissible", decision = "None"}}
	name := fmt.tprintf("%v", decision.refusal)
	return {disposition = "Refused", refusal = name, decision = name}
}

@(private)
pure_facts :: proc(verified, source, nonce: bool, prefix, suffix: int) -> tc.Successor_Facts {
	return {
		scheduled = true, consistent = true, predecessor_verified = true, answer_verified = true,
		host_matches = true, dependencies_met = true, local_placement = true, guard_supported = true,
		grant_verified = verified, source_unspent = source, nonce_unspent = nonce,
		version = 4, expected_version = 4, fence = 2, expected_fence = 2,
		prefix_visits = prefix, suffix_visits = suffix,
	}
}

@(private)
plan_valid :: proc(n: int, run: ^Replay) -> (valid: bool, built: bool) {
	if n < 1 || n > 8192 {return false, false}
	b, err := strings.builder_make(run.store.allocator)
	if err != nil {return false, false}
	tc.json_write_part(&b, `{"id":"bound","nodes":[{"id":"n","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{}}}],"steps":[`) or_return
	for j in 0..<n {
		if j != 0 {tc.json_write_part(&b, ",") or_return}
		tc.json_write_part(&b, fmt.tprintf(`{{"id":"s%d","nodeId":"n"}}`, j)) or_return
	}
	tc.json_write_part(&b, "]}") or_return
	_, valid = tc.workflow_parse("bound", strings.to_string(b), "{}", run.store.allocator)
	return valid, true
}

@(private)
apply :: proc(run: ^Replay, i: Input) -> (Reply, string) {
	s := &run.store
	a, db := s.allocator, s.path
	switch i.op {
	case "init":
		return {}, ""
	case "configure":
		return {}, configure(run, i.mode)
	case "suspend", "recover":
		return report_step(run, i)
	case "answer":
		wall = at(ISSUED)
		failure := answer(s)
		if failure != "" {return {}, failure}
		return result("Applied"), ""
	case "ordinary_start":
		req, ok := make_request(s, 1)
		if !ok {return {}, "prepare Start"}
		_, message, disposition := local.run_admit_registered(db, req, wall, {}, a)
		if disposition == .Rolled_Back && message == tc.run_refusal_message(.Reservation_Pending) {
			return refusal("Reservation_Pending"), ""
		}
		return {}, fmt.tprintf("Start %v %s", disposition, message)
	case "prompt":
		return prompt(run, i)
	case "close":
		tc.custody_close(&run.custody)
		clear_approvals(run)
		return result("Closed"), ""
	case "transfer":
		return transfer(run, i)
	case "expire":
		run.expired_at = i.wall
		wall = at(i.wall)
		return result("Expired"), ""
	case "deliver", "enter", "save":
		return execute_step(run, i)
	case "reopen", "observe":
		receipt, verified := local.run_observe_successor(db, "task", PREDECESSOR, HANDOVER, a)
		if verified && receipt.status == .Completed {return result("Observed"), ""}
		if i.op == "observe" {return refusal("Unsettled"), ""}
		if run.uncertain {return result("Inspection_Required"), ""}
		claim, read := read_sql(s, ACTIVE_CLAIM)
		if !read {return {}, "read claim after reopen"}
		if claim == "1" {return result("Inspection_Required"), ""}
		status, _, message := local.run_session_state(db, run.human.session, a)
		if message == "" && status == .Completed {return result("Observed"), ""}
		return {}, "reopen has no verified receipt or claim"
	case "decide_successor":
		return decision_reply(pure_facts(true, true, true, i.prefix, i.suffix)), ""
	case "authority_decision":
		return decision_reply(pure_facts(i.signature, i.prefix == 1, i.suffix == 1, 3, 2)), ""
	case "successor_with_human":
		return decision_reply(pure_facts(false, true, true, 3, 2)), ""
	case "validate_plan":
		valid, built := plan_valid(i.plan_length, run)
		if !built {return {}, "prepare bound workflow"}
		if valid {return result("Plan_Valid"), ""}
		return refusal("Plan_Bound"), ""
	case "human_decision", "human_start", "human_finish":
		return human_step(run, i)
	}
	return {}, "unknown operation"
}

@(private)
configure :: proc(run: ^Replay, mode: string) -> string {
	if run.mode != "" {return "previously configured"}
	switch mode {
	case "budget", "recovery", "gate", "transfer", "single", "human":
	case: return "unknown fixture mode"
	}
	run.mode = mode
	if mode != "human" && mode != "budget" {
		for actor in 1..=2 {
			ticket, reserved := tc.custody_reserve(&run.custody)
			if !reserved {return "reserve fixture gate ticket"}
			run.tickets[actor] = ticket
		}
	}
	s := &run.store
	if !seed_workflow(s, mode) {return "seed workflow"}
	signing: ed25519.Private_Key
	defer ed25519.private_key_clear(&signing)
	key := &run.signing if mode == "recovery" else &signing
	wall = at(ISSUED - 10*SECOND)
	owner, admitted := admit_predecessor(s, key)
	if !admitted {return "admit and deliver initial attempt"}
	run.predecessor = owner
	switch mode {
	case "recovery":
		return ""
	case "human":
		wall = at(ISSUED)
		if m := local.run_record(s.path, owner, {session = owner.session, status = .Running}, wall, s.allocator); m != "" {return m}
		_, failure := complete_human(s, owner)
		return failure
	case "budget":
		if !write_sql(s, `UPDATE work_tasks SET state='scheduled', version=4, fence=2,
			payload_json=json_set(payload_json,'$.state','scheduled','$.version',4,'$.fence',2)`) {
			return "set pure decision fixture"
		}
		return ""
	case:
		wall = at(ISSUED)
		if !make_pending(s, owner, key) {return "create signed suspended report"}
		receipt, state, failure := local.run_report_suspended(s.path, PREDECESSOR, clock, s.allocator)
		if failure != "" || state != .Published || receipt.handover != HANDOVER {
			return fmt.tprintf("publish initial report: %v %s", state, failure)
		}
		run.signed = true
		return answer(s)
	}
}

@(private)
deny_publication :: proc(data: rawptr) -> bool {
	(cast(^bool)data)^ = true
	return false
}

@(private)
report_step :: proc(run: ^Replay, i: Input) -> (Reply, string) {
	s := &run.store
	wall = at(ISSUED if i.op == "suspend" else i.wall)
	if i.op == "suspend" {
		if !make_pending(s, run.predecessor, &run.signing) {return {}, "create signed pending report"}
		signature, read := read_report_signature(s)
		if !read || len(signature) != 128 {return {}, "read signed pending report"}
		run.pending_signature = signature
		if !i.signature && !corrupt_report_signature(s) {return {}, "invalidate pending report"}
	}
	swapped := i.op == "recover" && !i.signature && run.valid_pending
	if swapped && !corrupt_report_signature(s) {return {}, "invalidate presented report"}
	gate := local.Run_Commit_Gate{}
	called := false
	if i.op == "suspend" && i.cut == "rollback" {gate = {&called, deny_publication}}
	receipt, state, failure := local.run_report_suspended(s.path, PREDECESSOR, clock, s.allocator, gate = gate)
	if swapped && !set_report_signature(s, run.pending_signature) {return {}, "restore stored report signature"}
	switch state {
	case .Published:
		run.signed = true
		if i.op == "suspend" {run.valid_pending = true}
		run.sinks += 1
		return {disposition = "Published", code = tc.run_exit_code(receipt.status, receipt.failure, false, false, receipt.handover != "")}, ""
	case .Observed:
		// The observer deliberately returns an empty receipt. Read the
		// committed session and sealed handover independently for the code.
		status, cause, unread := local.run_session_state(s.path, PREDECESSOR, s.allocator)
		sealed, read := read_sql(s, "SELECT count(*) FROM work_handovers WHERE session_id='source' AND status='sealed'")
		if unread != "" || !read {return {}, "read observed suspension"}
		code := tc.run_exit_code(status, cause, false, false, sealed == "1")
		return {disposition = "Observed", code = code}, ""
	case .Refused:
		if failure != "task suspended report could not be verified" {return {}, failure}
		if i.op == "recover" {return refusal("Pending_Refused"), ""}
		if !i.signature {return refusal("Unverified"), ""}
		if called {
			run.signed, run.valid_pending = true, true
			return result("Rolled_Back"), ""
		}
	}
	return {}, "unexpected report disposition"
}

@(private)
read_report_signature :: proc(s: ^Store) -> (string, bool) {
	return read_sql(s, `SELECT json_extract(payload_json,'$.report.signature') FROM work_evidence
		WHERE session_id='source' AND json_extract(payload_json,'$.kind')='workflow'`)
}

@(private)
corrupt_report_signature :: proc(s: ^Store) -> bool {
	// Keep the synthetic signature well-formed so the real verifier checks it.
	return write_sql(s, `UPDATE work_evidence SET payload_json=json_set(payload_json,'$.report.signature',
		CASE substr(json_extract(payload_json,'$.report.signature'),1,1) WHEN '0' THEN '1' ELSE '0' END
		|| substr(json_extract(payload_json,'$.report.signature'),2))
		WHERE session_id='source' AND json_extract(payload_json,'$.kind')='workflow'`)
}

@(private)
set_report_signature :: proc(s: ^Store, value: string) -> bool {
	if len(value) != 2 * ed25519.SIGNATURE_SIZE {return false}
	for digit in value {
		if !(digit >= '0' && digit <= '9') && !(digit >= 'a' && digit <= 'f') {return false}
	}
	return write_sql(s, fmt.tprintf(`UPDATE work_evidence SET payload_json=json_set(payload_json,'$.report.signature','%s')
		WHERE session_id='source' AND json_extract(payload_json,'$.kind')='workflow'`, value))
}
