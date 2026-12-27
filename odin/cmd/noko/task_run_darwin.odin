#+build darwin
package main

// `noko task run ID`: preflight, admission, foreground execution, settlement,
// cancellation or abort, and the exit code
// (docs/migration/noko-task-command-parity.md).

import "core:crypto"
import "core:mem"
import "core:strings"
import "core:time"
import pdfcli "../../pdfcli"
import tc "../../taskcommand"
import trl "../../taskreconcile/local"

@(private = "file")
SECRET_BYTES :: 32

@(private = "file")
RUN_CANCELLED :: "task run cancelled"
@(private = "file")
RUN_FAILED :: "task execution failed"
@(private = "file")
REPORT_FAILED :: "report failed"
@(private = "file")
BAD_LEASE_POLICY :: "invalid task lease policy"

// The starting variables: the plan input, then the task's own identity.
@(private = "file")
task_run_variables :: proc(task, workflow: tc.Json, id: string, arena: mem.Allocator) -> tc.Variables {
	out := tc.Variables{keys = make([dynamic]string, arena), items = make([dynamic]tc.Json, arena)}
	if input, found := tc.json_get(workflow, "input"); found && input.kind == .Object {
		for key, i in input.keys {tc.variables_set(&out, key, input.items[i])}
	}
	tc.variables_set(&out, "taskId", {kind = .String, text = id})
	if instruction, found := tc.json_get(task, "instruction"); found {
		tc.variables_set(&out, "instruction", instruction)
	}
	return out
}

@(private = "file")
task_run_receipt :: proc(owner: trl.Run_Owner, receipt: trl.Run_Receipt, arena: mem.Allocator) -> string {
	out := strings.builder_make(arena)
	pairs := [][2]string{
		{`{"taskId":`, owner.task},
		{`,"attemptId":`, owner.attempt},
		{`,"sessionId":`, owner.session},
		{`,"status":`, tc.SESSION_STATUS_NAMES[receipt.status]},
		{`,"taskState":`, receipt.task_state},
	}
	for pair in pairs {
		strings.write_string(&out, pair[0])
		tc.json_write_string(&out, pair[1])
	}
	if receipt.handover != "" {
		strings.write_string(&out, `,"handoverId":`)
		tc.json_write_string(&out, receipt.handover)
	}
	strings.write_string(&out, "}\n")
	return strings.to_string(out)
}

@(private = "file")
task_run_cancelled :: proc(run: ^Task_Run) -> int {
	since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
	for {
		failure := trl.run_cancel(run.database, run.owner, task_run_now(), run.arena)
		if task_run_retry(failure, since, TASK_RUN_BUSY_WINDOW, &delay, false) {continue}
		if failure == "" {return command_fail(RUN_CANCELLED)}
		_ = command_fail(failure)
		return command_fail(REPORT_FAILED)
	}
}

// Gives up an unfinished attempt. A lost lease leaves it for reconciliation.
@(private = "file")
task_run_abandoned :: proc(run: ^Task_Run) -> int {
	reason := RUN_FAILED
	if run.stop == .Lease_Lost || run.stop == .Interrupted {reason = tc.run_refusal_message(run.stop)}
	since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
	for {
		failure := trl.run_abort(run.database, run.owner, task_run_now(), run.arena)
		if task_run_retry(failure, since, TASK_RUN_BUSY_WINDOW, &delay, false) {continue}
		if failure == tc.run_refusal_message(.Cancellation_Pending) {return task_run_cancelled(run)}
		if failure != "" && failure != reason {_ = command_fail(failure)}
		return command_fail(reason)
	}
}

task_run_main :: proc(database, id: string, task: tc.Json, arena: mem.Allocator) -> int {
	not_runnable := tc.run_refusal_message(.Not_Runnable)
	plan_value, _ := tc.json_get(task, "plan")
	workflow, _ := tc.json_get(plan_value, "workflow")
	name, _ := tc.json_string(workflow, "name")
	if name == "" {return command_fail(not_runnable)}
	version_value, _ := tc.json_get(task, "version")
	version, numbered := tc.counter_of(version_value)
	if !numbered {return command_fail(not_runnable)}
	policy, leasable := tc.lease_policy(task)
	if !leasable {return command_fail(BAD_LEASE_POLICY)}
	scope, scoped := tc.scope_of(workflow)
	if !scoped {return command_fail("invalid workflow scope")}

	plan := make(Task_Run_Plan, 8, arena)
	path := make([dynamic]string, arena)
	if refused := task_run_preflight(database, name, scope, &plan, &path, arena, task_run_local_placement(task)); refused != "" {return command_fail(refused)}

	credential, launch_token: [SECRET_BYTES]u8
	defer mem.zero_explicit(&credential, len(credential))
	defer mem.zero_explicit(&launch_token, len(launch_token))
	crypto.rand_bytes(credential[:])
	crypto.rand_bytes(launch_token[:])
	session := strings.concatenate({"session-", command_suffix(arena)}, arena)
	request := trl.Run_Request{
		task = id,
		workflow = name,
		session = session,
		attempt = strings.concatenate({"attempt-", command_suffix(arena)}, arena),
		decision = strings.concatenate({"decision-", command_suffix(arena)}, arena),
		claim = command_suffix(arena),
		credential = string(credential[:]),
		launch_token = string(launch_token[:]),
		expected_version = version,
		ttl_nanos = policy.ttl_nanos,
	}
	prior := task_run_watch_signals()
	defer task_run_restore_signals(prior)

	run := Task_Run{database = database, plan = plan, policy = policy, arena = arena}
	since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
	for {
		run.renewed = time.tick_now()
		refused: string
		run.owner, refused = trl.run_admit(database, request, task_run_now(), arena)
		if task_run_retry(refused, since, TASK_RUN_BUSY_WINDOW, &delay, true) {continue}
		if refused != "" {return command_fail(refused)}
		break
	}

	variables := task_run_variables(task, workflow, id, arena)
	end, _ := task_run_session(&run, run.owner.session, name, 0, &variables)
	execution_failed := end == .Broken

	if execution_failed {
		if run.stop == .Cancellation_Pending {return task_run_cancelled(&run)}
		status, _, broken := trl.run_session_state(database, run.owner.session, arena)
		ended := broken == "" && (status == .Completed || status == .Failed || status == .Suspended)
		if run.stop == .Lease_Lost || !ended {return task_run_abandoned(&run)}
	}

	final_record: ^trl.Run_Record
	switch end {
	case .Completed, .Not_Converging:
		if !run.has_final_record || run.final_record.session != run.owner.session {return command_fail(REPORT_FAILED)}
		if end == .Completed &&
		   (run.final_record.status != .Completed || run.final_record.failure != "") {return command_fail(REPORT_FAILED)}
		if end == .Not_Converging &&
		   (run.final_record.status != .Failed || run.final_record.failure != tc.LOOP_NOT_CONVERGING) {return command_fail(REPORT_FAILED)}
		final_record = &run.final_record
	case .Suspended, .Broken:
		if run.has_final_record {return command_fail(REPORT_FAILED)}
	}

	receipt: trl.Run_Receipt
	since, delay = time.tick_now(), TASK_RUN_BUSY_BACKOFF
	window := TASK_RUN_BUSY_WINDOW
	if final_record != nil {
		window = min(window, task_run_lease_window(&run) - time.tick_since(run.renewed))
	}
	for {
		if final_record != nil && !task_run_check_signal(&run) {return task_run_abandoned(&run)}
		unsettled: string
		pre_record_stop: tc.Run_Refusal
		receipt, unsettled, pre_record_stop = trl.run_settle(database, run.owner, task_run_now(), arena, final_record)
		if task_run_retry(unsettled, since, window, &delay, final_record != nil) {
			if final_record == nil || time.tick_since(since) < window {continue}
		}
		if unsettled == tc.run_refusal_message(.Cancellation_Pending) {return task_run_cancelled(&run)}
		if final_record != nil && (pre_record_stop == .Lease_Lost || unsettled == trl.OWNER_BUSY) {
			_ = task_run_held(&run, unsettled)
			if run.stop == .Lease_Lost || run.stop == .Interrupted {return task_run_abandoned(&run)}
		}
		if unsettled != "" {return command_fail(REPORT_FAILED)}
		break
	}
	if !pdfcli.write_all(.Out, task_run_receipt(run.owner, receipt, arena)) {return tc.EXIT_FAILURE}
	return tc.run_exit_code(receipt.status, receipt.failure, run.stop == .Lease_Lost, execution_failed, receipt.handover != "")
}
