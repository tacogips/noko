package main

// ITF replay for odin/specialist/model.qnt. Inputs op, job, arg and evidence
// drive the public production decisions. Every observable is compared at init
// and after each step. SPECIALIST_MUTANT builds one targeted fault.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import sp ".."

MUTANT :: #config(SPECIALIST_MUTANT, "")

Task :: struct {
	present:          bool,
	request:          int,
	status:           string,
	version:          int,
	recovery:         bool,
	receipt:          bool,
	receipt_version:  int,
	receipt_evidence: int,
	owner:            string,
	dispatch_state:   string,
	launch_phase:     int,
}

Machine :: struct {
	tasks:   [2]Task,
	effects: int,
	outcome: string,
}

apply_step :: proc(m: ^Machine, op: string, job, arg, evidence: int) -> bool {
	if job < 1 || job > 2 {return false}
	t := &m.tasks[job - 1]
	m.outcome = "ok"
	switch op {
	case "submit":
		same := t.request == arg
		if MUTANT == "intake" {same = true}
		switch sp.intake_decide(t.present, same) {
		case .Create:
			t.present, t.request = true, arg
			m.outcome = "created"
		case .Reuse:
			m.outcome = "reused"
		case .Conflict:
			m.outcome = "conflict"
		}
	case "cancel":
		if !t.present {
			m.outcome = "missing"
			return true
		}
		state, ok := sp.parse_state(t.status)
		if !ok {return false}
		admitted := sp.cancel_admit(state)
		if MUTANT == "cancel" && state == .Cancel_Requested {admitted = true}
		if !admitted {
			m.outcome = "invalid"
			return true
		}
		t.status = sp.state_name(.Cancel_Requested)
		t.version += 1
	case "launch":
		if !t.present {
			m.outcome = "missing"
			return true
		}
		state, ok := sp.parse_state(t.status)
		if !ok {return false}
		facts := sp.Dispatch_Claim_Facts {
			task_state    = state,
			has_owner     = t.owner != "",
			owner_matches = t.owner == sp.RUNNER_OWNER,
		}
		if t.dispatch_state != "none" {
			dispatch, known := sp.parse_dispatch_state(t.dispatch_state)
			if !known {return false}
			facts.has_dispatch, facts.dispatch_state = true, dispatch
			facts.dispatch_task_matches, facts.child_matches = true, true
		}
		if !sp.dispatch_claim_admit(facts) {
			m.outcome = "refused"
			return true
		}
		phase := sp.Launch_Phase.Preflighted
		for next in ([3]sp.Launch_Phase{.Launch_Authorized, .Monitor_Bound, .Node_Started}) {
			if !sp.launch_phase_next(phase, next) {return false}
			phase = next
		}
		t.version += 2 if t.owner == "" else 1
		t.status, t.owner = sp.state_name(.Running), sp.RUNNER_OWNER
		t.dispatch_state = sp.dispatch_state_name(.Running)
		t.launch_phase = sp.launch_phase_rank(phase)
	case "finish":
		if !t.present {
			m.outcome = "missing"
			return true
		}
		state, ok := sp.parse_state(t.status)
		if !ok {return false}
		version_matches := t.version == arg
		if MUTANT == "stale_finish" {state, version_matches = .Running, true}
		running := t.dispatch_state == sp.dispatch_state_name(.Running)
		if !sp.finish_admit(state, t.owner == sp.RUNNER_OWNER, version_matches, running) {
			m.outcome = "refused"
			return true
		}
		succeeded := evidence == 1
		t.status = sp.state_name(.Completed if succeeded else .Failed)
		t.version = arg + 1
		t.recovery = !succeeded
		t.dispatch_state = sp.dispatch_state_name(.Completed if succeeded else .Recovery_Required)
	case "prepare":
		if !t.present {
			m.outcome = "missing"
			return true
		}
		if t.status != sp.state_name(.Queued) || t.dispatch_state != "none" {
			m.outcome = "refused"
			return true
		}
		t.dispatch_state = sp.dispatch_state_name(.Prepared)
	case "settle":
		if !t.present {
			m.outcome = "missing"
			return true
		}
		state, ok := sp.parse_state(t.status)
		if !ok {return false}
		started := t.recovery ||
			(t.dispatch_state != "none" && t.dispatch_state != sp.dispatch_state_name(.Prepared))
		if MUTANT == "settle_started" {started = false}
		next, fits := sp.next_version(i64(t.version))
		if !sp.cancel_settle_admit(state, started) || !fits {
			m.outcome = "refused"
			return true
		}
		t.status, t.version = sp.state_name(.Cancelled), int(next)
		if t.dispatch_state == sp.dispatch_state_name(.Prepared) {
			t.dispatch_state = sp.dispatch_state_name(.Completed)
		}
	case "interrupt":
		t.status, t.version, t.recovery = sp.state_name(.Running), 2, true
	case "reconcile":
		facts := sp.Reconcile_Facts {
			has_receipt       = t.receipt,
			receipt_matches   = t.receipt_version == arg && t.receipt_evidence == evidence,
			linked            = t.recovery,
			version_matches   = t.version == arg,
			recovery_required = t.recovery,
		}
		if MUTANT == "version" {facts.version_matches = true}
		if MUTANT == "receipt" {facts.receipt_matches = true}
		switch sp.reconcile_decide(facts) {
		case .Apply:
			m.effects += 1
			t.status, t.version, t.recovery = sp.state_name(.Failed), arg + 1, false
			t.receipt, t.receipt_version, t.receipt_evidence = true, arg, evidence
		case .Replay:
			m.outcome = "replayed"
		case .Conflict:
			m.outcome = "conflict"
		case .Missing:
			m.outcome = "missing"
		case .Version_Conflict:
			m.outcome = "version"
		case .Invalid_State:
			m.outcome = "invalid"
		}
	case:
		return false
	}
	return true
}

integer :: proc(value: json.Value) -> (number: int, ok: bool) {
	#partial switch v in value {
	case json.Integer:
		return int(v), true
	case json.Float:
		return int(v), true
	case json.Object:
		digits := v["#bigint"].(json.String) or_return
		return strconv.parse_int(string(digits))
	}
	return 0, false
}

boolean :: proc(value: json.Value) -> (bool, bool) {
	v, ok := value.(json.Boolean)
	return bool(v), ok
}

text :: proc(value: json.Value) -> (string, bool) {
	v, ok := value.(json.String)
	return string(v), ok
}

expected_of :: proc(state: json.Object) -> (m: Machine, ok: bool) {
	tasks := state["tasks"].(json.Object) or_return
	pairs := tasks["#map"].(json.Array) or_return
	if len(pairs) != 2 {return {}, false}
	for pair in pairs {
		entry := pair.(json.Array) or_return
		if len(entry) != 2 {return {}, false}
		key := integer(entry[0]) or_return
		if key < 1 || key > 2 {return {}, false}
		row := entry[1].(json.Object) or_return
		m.tasks[key - 1] = Task {
			present          = boolean(row["present"]) or_return,
			request          = integer(row["request"]) or_return,
			status           = text(row["status"]) or_return,
			version          = integer(row["version"]) or_return,
			recovery         = boolean(row["recovery"]) or_return,
			receipt          = boolean(row["receipt"]) or_return,
			receipt_version  = integer(row["receiptVersion"]) or_return,
			receipt_evidence = integer(row["receiptEvidence"]) or_return,
			owner            = text(row["owner"]) or_return,
			dispatch_state   = text(row["dispatchState"]) or_return,
			launch_phase     = integer(row["launchPhase"]) or_return,
		}
	}
	m.effects = integer(state["effects"]) or_return
	m.outcome = text(state["outcome"]) or_return
	return m, true
}

difference :: proc(actual, expected: Machine) -> string {
	if actual.outcome != expected.outcome {return "outcome"}
	if actual.effects != expected.effects {return "effects"}
	if actual.tasks != expected.tasks {return "tasks"}
	return ""
}

fail :: proc(code: int, message: string) -> ! {
	fmt.println(message)
	os.exit(code)
}

main :: proc() {
	if len(os.args) != 2 {fail(2, "usage: replay TRACE")}
	data, read_error := os.read_entire_file(os.args[1], context.allocator)
	if read_error != nil {fail(2, "DECODE unreadable trace")}
	root, parse_error := json.parse(data)
	if parse_error != .None {fail(2, "DECODE bad JSON")}
	document, is_object := root.(json.Object)
	if !is_object {fail(2, "DECODE no object")}
	states, has_states := document["states"].(json.Array)
	if !has_states || len(states) == 0 {fail(2, "DECODE no states")}
	machine := Machine{outcome = "ok"}
	for &task in machine.tasks {
		task.status = sp.state_name(.Queued)
		task.dispatch_state = "none"
	}
	for row, index in states {
		object, row_ok := row.(json.Object)
		if !row_ok {fail(2, "DECODE row")}
		state, state_ok := object["s"].(json.Object)
		if !state_ok {fail(2, "DECODE state")}
		op, op_ok := text(state["op"])
		job, job_ok := integer(state["job"])
		arg, arg_ok := integer(state["arg"])
		evidence, evidence_ok := integer(state["evidence"])
		expected, expected_ok := expected_of(state)
		if !op_ok || !job_ok || !arg_ok || !evidence_ok || !expected_ok {fail(2, "DECODE fields")}
		if index == 0 {
			if op != "init" {fail(2, "DECODE missing init")}
		} else if !apply_step(&machine, op, job, arg, evidence) {
			fail(2, "DECODE unknown operation")
		}
		if field := difference(machine, expected); field != "" {
			fail(1, fmt.tprintf("STATE_MISMATCH step %d field %s", index, field))
		}
	}
	fmt.println("replay ok", len(states))
}
