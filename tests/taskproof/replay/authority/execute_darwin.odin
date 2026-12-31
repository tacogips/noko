#+build darwin
package authority

import "core:crypto/ed25519"
import "core:fmt"

import tc "../../../../odin/taskcommand"
import local "../../../../odin/taskreconcile/local"

@(private)
owned_step :: proc(run: ^Replay, i: Input) -> local.Run_Owner {
	wall = at(max(run.expired_at, i.wall))
	if run.uncertain {return {}}
	if i.actor == 0 {return run.predecessor}
	return run.owners[i.actor]
}

@(private)
read_cursor :: proc(s: ^Store, session: string) -> (step: string, count: int, ok: bool) {
	state, read := read_sql(s, fmt.tprintf(`SELECT json_array(COALESCE(json_extract(header_json,'$.currentStepId'),''),
		json_extract(header_json,'$._rielaExecutionCount')) FROM workflow_runtime_snapshots WHERE session_id='%s'`, session))
	if !read {return}
	json := tc.json_parse(state, s.allocator) or_return
	if len(json.items) != 2 || json.items[0].kind != .String {return}
	n := tc.counter_of(json.items[1]) or_return
	return json.items[0].text, int(n), true
}

@(private)
compose_output :: proc(run: ^Replay, owner: local.Run_Owner, step: string) -> (encoded: string, ok: bool) {
	if owner.successor == nil {return "", false}
	a := run.store.allocator
	restored := tc.json_parse(owner.successor.source.variables, a) or_return
	vars := tc.run_initial_variables({}, {}, "task", a) or_return
	if restored.kind != .Object || !tc.run_merge_variables(&vars, restored) {return "", false}
	pin, found, failure := local.run_workflow_pin(run.store.path, owner.successor.source.workflow, .Any, a)
	if !found || failure != "" {return "", false}
	flow := tc.workflow_parse(owner.successor.source.workflow, pin.definition, pin.payloads, a) or_return
	index := tc.step_index(flow, step)
	if index == tc.NO_STEP || flow.steps[index].node.kind != .Compose {return "", false}
	value := tc.compose(flow.steps[index].node.payload, &vars, a) or_return
	text := tc.json_text(value, true, a)
	return text, text != ""
}

@(private)
execute_step :: proc(run: ^Replay, i: Input) -> (Reply, string) {
	s := &run.store
	db, a := s.path, s.allocator
	owner := owned_step(run, i)
	switch i.op {
	case "deliver":
		failure := local.run_deliver_successor(db, owner, a)
		if failure == tc.run_refusal_message(.Lease_Lost) || failure == "task run custody could not be verified" {
			return refusal("Lease_Lost"), ""
		}
		if failure != "" {return {}, failure}
		return result("Delivered"), ""
	case "enter":
		if owner.successor == nil || run.entries != 0 {return refusal("Entry"), ""}
		if !tc.successor_entry_allowed(owner.successor.source.resume, i.step, i.compose) {return refusal("Entry"), ""}
		failure, rolled_back := local.run_record_checked(db, owner, {session = owner.session, status = .Running}, wall, a)
		if failure != "" {
			if rolled_back && cursor_refusal(failure) {return refusal("Entry"), ""}
			return {}, failure
		}
		if _, composed := compose_output(run, owner, i.step); !composed {return {}, "execute restored Compose"}
		run.entries += 1
		return result("Entered"), ""
	case "save":
		return save(run, owner, i)
	}
	return {}, "unknown execution operation"
}

@(private)
cursor_refusal :: proc(failure: string) -> bool {
	return failure == tc.run_refusal_message(.Lease_Lost) || failure == "task run custody could not be verified"
}

@(private)
save :: proc(run: ^Replay, owner: local.Run_Owner, i: Input) -> (Reply, string) {
	s := &run.store
	db, a := s.path, s.allocator
	if owner.successor == nil || run.entries == 0 || !i.compose {return refusal("Cursor"), ""}
	if i.step != "next" && i.step != "last" {return {}, "unknown save step"}
	next, ordinal, read := read_cursor(s, owner.session)
	if !read {return {}, "read live cursor"}
	output, composed := compose_output(run, owner, i.step)
	if !composed {return refusal("Cursor"), ""}
	record := local.Run_Record{session = owner.session, status = .Running,
		payload = execution(owner.session, i.step, output, .Completed)}
	final := ordinal == owner.successor.source.suffix_visits - 1
	if !final || next != i.step || ordinal != i.ordinal {
		// Use the fenced writer for the real wrong-step and duplicate
		// refusals. A caller-supplied ordinal is not part of Run_Record.
		if next == i.step && ordinal != i.ordinal {return refusal("Cursor"), ""}
		message, rolled_back := local.run_record_checked(db, owner, record, wall, a)
		if rolled_back && cursor_refusal(message) {return refusal("Cursor"), ""}
		if message != "" {return {}, message}
		return result("Saved_Running"), ""
	}
	phase, ok := read_registration(s, owner.session)
	if !ok {return {}, "read final registration"}
	if phase == "delivered" {
		if failure := local.run_mark_stopped(db, owner, wall, a); failure != "" {
			if cursor_refusal(failure) {return refusal("Cursor"), ""}
			return {}, failure
		}
	} else if phase != "publishing" {
		return refusal("Cursor"), ""
	}
	record.status = .Completed
	fail_receipt := i.cut == "failed_report"
	if fail_receipt && !write_sql(s, `CREATE TRIGGER refuse_receipt BEFORE UPDATE OF payload_json ON work_evidence
		WHEN json_type(NEW.payload_json,'$.receipt') = 'object' BEGIN SELECT RAISE(ABORT,'fixture receipt rollback'); END`) {
		return {}, "install final receipt cut"
	}
	receipt, failure, _ := local.run_settle(db, owner, wall, a, final_record = &record)
	if fail_receipt && !write_sql(s, "DROP TRIGGER refuse_receipt") {return {}, "remove receipt cut"}
	if failure != "" {
		if fail_receipt && failure == "work store error: fixture receipt rollback" {
			registration, checked := read_registration(s, owner.session)
			if !checked || registration != "publishing" {return {}, "read durable successor publication marker after failed receipt"}
			return result("Rolled_Back"), ""
		}
		if cursor_refusal(failure) {return refusal("Cursor"), ""}
		return {}, failure
	}
	if receipt.status != .Completed || receipt.session != owner.session {return {}, "unexpected final receipt"}
	if i.cut == "lost_reply" {return result("Unknown"), ""}
	run.sinks += 1
	return result("Committed"), ""
}

@(private)
read_registration :: proc(s: ^Store, session: string) -> (string, bool) {
	return read_sql(s, fmt.tprintf(`SELECT json_extract(payload_json,'$.registration') FROM work_evidence
		WHERE session_id='%s' AND json_extract(payload_json,'$.kind')='workflow'`, session))
}

@(private)
human_step :: proc(run: ^Replay, i: Input) -> (Reply, string) {
	s := &run.store
	db, a := s.path, s.allocator
	wall = at(ISSUED)
	switch i.op {
	case "human_decision":
		choice := tc.Choice.Rerun if i.binding == "human" else tc.Choice.Accept
		// This command stays pinned to the original human prompt.
		failure := local.decide_task(db, {task = "task", principal = "fixture-human",
			decision_id = "human-rerun", expected = 3, choice = choice}, wall, a)
		switch failure {
		case "": return result("Applied"), ""
		case tc.refusal_message(.Version_Conflict): return refusal("Version_Conflict"), ""
		case tc.refusal_message(.Completion_Unmet): return refusal("Rerun_Required"), ""
		}
		return {}, failure
	case "human_start":
		return start_human(run, i)
	case "human_finish":
		receipt, failure := complete_human(s, run.human)
		if failure != "" {return {}, failure}
		if receipt.status != .Completed {return {}, "human root failed"}
		return result("Committed"), ""
	}
	return {}, "unknown human operation"
}

@(private)
Human_Edit :: struct {
	apply, restore: string,
}

@(private)
human_edit :: proc(binding: string) -> (Human_Edit, bool) {
	switch binding {
	case "human": return {}, true
	case "attempt": return {
		`UPDATE work_decisions SET payload_json=json_set(payload_json,'$.attempt_id','foreign') WHERE id='human-rerun'`,
		`UPDATE work_decisions SET payload_json=json_set(payload_json,'$.attempt_id','initial-attempt') WHERE id='human-rerun'`,
	}, true
	case "session": return {
		`UPDATE work_decisions SET session_id='foreign' WHERE id='human-rerun'`,
		`UPDATE work_decisions SET session_id='source' WHERE id='human-rerun'`,
	}, true
	case "evidence": return {
		`UPDATE work_decisions SET payload_json=json_set(payload_json,'$.caused_by',json('["missing"]')) WHERE id='human-rerun'`,
		`UPDATE work_decisions SET payload_json=json_set(payload_json,'$.caused_by',json('[]')) WHERE id='human-rerun'`,
	}, true
	case "toVersion": return {
		`UPDATE work_decision_applications SET payload_json=json_set(payload_json,'$.toVersion',3) WHERE decision_id='human-rerun'`,
		`UPDATE work_decision_applications SET payload_json=json_set(payload_json,'$.toVersion',4) WHERE decision_id='human-rerun'`,
	}, true
	case "generation": return {
		`UPDATE work_attempts SET generation=-1 WHERE session_id='source'`,
		`UPDATE work_attempts SET generation=1 WHERE session_id='source'`,
	}, true
	case "fence": return {
		`UPDATE work_attempts SET superseded_by_fence=1 WHERE session_id='source'`,
		`UPDATE work_attempts SET superseded_by_fence=2 WHERE session_id='source'`,
	}, true
	case "unreconciled": return {
		`UPDATE work_attempts SET state='failed' WHERE session_id='source'`,
		`UPDATE work_attempts SET state='reconciled' WHERE session_id='source'`,
	}, true
	case "not_latest": return {
		`INSERT INTO work_attempts SELECT 'foreign','foreign','task',state,generation,launch_phase,superseded_by_fence,payload_json
			FROM work_attempts WHERE session_id='source'`,
		`DELETE FROM work_attempts WHERE session_id='foreign'`,
	}, true
	case "not_applied": return {
		`UPDATE work_decision_applications SET decision_id='unapplied' WHERE decision_id='human-rerun'`,
		`UPDATE work_decision_applications SET decision_id='human-rerun' WHERE decision_id='unapplied'`,
	}, true
	case "machine", "successor": return {
		`UPDATE work_decisions SET payload_json=json_set(payload_json,'$.producer','system') WHERE id='human-rerun'`,
		`UPDATE work_decisions SET payload_json=json_set(payload_json,'$.producer','human') WHERE id='human-rerun'`,
	}, true
	}
	return {}, false
}

@(private)
start_human :: proc(run: ^Replay, i: Input) -> (Reply, string) {
	s := &run.store
	request, built := make_request(s, 1)
	if !built {return {}, "prepare human Start"}
	edit, known := human_edit(i.binding)
	if !known {return {}, "unknown rerun binding"}
	signing: ed25519.Private_Key
	defer ed25519.private_key_clear(&signing)
	if !ed25519.private_key_generate(&signing) {return {}, "generate synthetic report key"}
	ed25519.private_key_public_bytes(&signing, request.report_key[:])
	if edit.apply != "" && !write_sql(s, edit.apply) {return {}, "install human binding substitution"}
	owner, refusal_text, disposition := local.run_admit_registered(s.path, request, wall, {}, s.allocator)
	if edit.restore != "" && !write_sql(s, edit.restore) {return {}, "remove human binding substitution"}
	switch disposition {
	case .Committed:
		if f := local.run_deliver(s.path, owner, request.credential, request.launch_token, wall, s.allocator); f != "" {
			return {}, f
		}
		if f := local.run_record(s.path, owner, {session = owner.session, status = .Running}, wall, s.allocator); f != "" {
			return {}, f
		}
		flow, parsed := tc.workflow_parse("w", workflow_text("human"), "{}", s.allocator)
		variables: tc.Variables
		if !parsed {return {}, "parse human root"}
		if _, composed := tc.compose(flow.steps[0].node.payload, &variables, s.allocator); !composed {
			return {}, "execute human root"
		}
		run.human, run.human_entry = owner, true
		run.entries += 1
		return result("Admitted"), ""
	case .Rolled_Back:
		for reason in ([?]tc.Run_Refusal{.Rerun_Required, .Not_Runnable, .Reservation_Pending}) {
			if refusal_text == tc.run_refusal_message(reason) {return refusal("Rerun_Required"), ""}
		}
	case .Unknown:
	}
	return {}, refusal_text if refusal_text != "" else "unconfirmed human Start"
}
