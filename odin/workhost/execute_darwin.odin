#+build darwin
package workhost

// `noko task run ID`: preflight, admission, foreground execution, settlement,
// cancellation or abort, and the exit code
// (docs/migration/noko-task-command-parity.md).

import "core:time"
import tc "../taskcommand"
import trl "../taskreconcile/local"

@(private = "file")
RUN_CANCELLED :: "task run cancelled"
@(private = "file")
RUN_FAILED :: "task execution failed"
@(private = "file")
REPORT_FAILED :: "report failed"
@(private)
BAD_LEASE_POLICY :: "invalid task lease policy"

@(private)
task_run_cancelled :: proc(run: ^Task_Run) -> Task_Run_Result {
	since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
	for {
		failure := trl.run_cancel(run.database, run.owner, task_run_now(), run.arena)
		if task_run_retry(failure, since, TASK_RUN_BUSY_WINDOW, &delay, nil) {continue}
		if failure == "" {return {code = tc.EXIT_FAILURE, message = RUN_CANCELLED, confirmed = true}}
		return task_run_failure(REPORT_FAILED, failure)
	}
}

// Gives up an unfinished attempt. A lost lease leaves it for reconciliation.
@(private = "file")
task_run_abandoned :: proc(run: ^Task_Run) -> Task_Run_Result {
	reason := RUN_FAILED
	if run.stop == .Lease_Lost || run.stop == .Interrupted {reason = tc.run_refusal_message(run.stop)}
	if run.late_result {return task_run_failure(reason)}
	since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
	for {
		failure := trl.run_abort(run.database, run.owner, .Executor_Stopped, task_run_now(), run.arena)
		if task_run_retry(failure, since, TASK_RUN_BUSY_WINDOW, &delay, nil) {continue}
		if failure == tc.run_refusal_message(.Cancellation_Pending) {return task_run_cancelled(run)}
		if failure == "" {return {code = tc.EXIT_FAILURE, message = reason, confirmed = true}}
		return task_run_failure(reason, failure if failure != reason else "")
	}
}

Task_Run_Result :: struct {
	code: int,
	message, diagnostic: string,
	receipt: trl.Run_Receipt,
	confirmed: bool,
}

task_run_failure :: proc(message: string, diagnostic := "") -> Task_Run_Result {
	return {code = tc.EXIT_FAILURE, message = message, diagnostic = diagnostic}
}

task_run_execute :: proc(job: ^Task_Run_Job) -> Task_Run_Result {
	run := &job.run
	database, arena := run.database, run.arena
	name := job.request.workflow
	entry := 0
	if run.owner.successor != nil {entry = run.entry}
	end, _ := task_run_session(run, run.owner.session, name, entry, &job.variables)

	execution_failed := end == .Broken

	if execution_failed {
		if run.stop == .Cancellation_Pending {return task_run_cancelled(run)}
		status, _, broken := trl.run_session_state(database, run.owner.session, arena)
		ended := broken == "" && (status == .Completed || status == .Failed || status == .Suspended)
		if run.stop == .Lease_Lost || !ended {return task_run_abandoned(run)}
	}

	final_record: ^trl.Run_Record
	switch end {
	case .Completed, .Not_Converging:
		if !run.has_final_record || run.final_record.session != run.owner.session {return task_run_failure(REPORT_FAILED)}
		if end == .Completed &&
		   (run.final_record.status != .Completed || run.final_record.failure != "") {return task_run_failure(REPORT_FAILED)}
		if end == .Not_Converging &&
		   (run.final_record.status != .Failed || run.final_record.failure != tc.LOOP_NOT_CONVERGING) {return task_run_failure(REPORT_FAILED)}
		final_record = &run.final_record
	case .Suspended, .Broken:
		if run.has_final_record {return task_run_failure(REPORT_FAILED)}
	}

	if final_record != nil {
		since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
		for {
			if !task_run_check_signal(run) {return task_run_abandoned(run)}
			stopped := trl.run_mark_stopped(database, run.owner, task_run_now(), arena)
			if task_run_retry(stopped, since, TASK_RUN_BUSY_WINDOW, &delay, run.interrupted) {continue}
			if stopped == tc.run_refusal_message(.Cancellation_Pending) {return task_run_cancelled(run)}
			if stopped != "" {
				if stopped == tc.run_refusal_message(.Lease_Lost) {return task_run_failure(stopped)}
				return task_run_failure(REPORT_FAILED)
			}
			break
		}
	}

	if run.signed_suspension {
		since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
		for {
			receipt, disposition, failure := trl.run_report_suspended(database, run.owner.session, task_run_now, arena)
			if task_run_retry(failure, since, TASK_RUN_BUSY_WINDOW, &delay, run.interrupted) {continue}
			if failure == tc.run_refusal_message(.Cancellation_Pending) {return task_run_cancelled(run)}

			if failure != "" || disposition != .Published {return task_run_failure(REPORT_FAILED)}
			return {code = tc.EXIT_SUSPENDED, receipt = receipt, confirmed = true}
		}
	}

	receipt: trl.Run_Receipt
	since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
	window := TASK_RUN_BUSY_WINDOW
	if final_record != nil {
		window = min(window, task_run_lease_window(run) - time.tick_since(run.renewed))
	}
	for {
		if final_record != nil && !task_run_check_signal(run) {return task_run_abandoned(run)}
		unsettled: string
		pre_record_stop: tc.Run_Refusal
		receipt, unsettled, pre_record_stop = trl.run_settle(database, run.owner, task_run_now(), arena, final_record)
		if task_run_retry(unsettled, since, window, &delay, run.interrupted if final_record != nil else nil) {
			if final_record == nil || time.tick_since(since) < window {continue}
		}
		if unsettled == tc.run_refusal_message(.Cancellation_Pending) {return task_run_cancelled(run)}
		if final_record != nil && (pre_record_stop == .Lease_Lost || unsettled == trl.OWNER_BUSY) {
			_ = task_run_held(run, unsettled)
			if run.stop == .Lease_Lost || run.stop == .Interrupted {return task_run_failure(tc.run_refusal_message(run.stop))}
		}
		if unsettled != "" {return task_run_failure(REPORT_FAILED)}
		break
	}
	code := tc.run_exit_code(receipt.status, receipt.failure, run.stop == .Lease_Lost, execution_failed, receipt.handover != "")
	return {code = code, receipt = receipt, confirmed = true}
}
