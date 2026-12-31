#+build darwin
package main

// `noko task run ID`: preflight, admission, foreground execution, settlement,
// cancellation or abort, and the exit code
// (docs/migration/noko-task-command-parity.md).

import "base:intrinsics"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import pdfcli "../../pdfcli"
import tc "../../taskcommand"
import trl "../../taskreconcile/local"
import "../../workhost"


@(private = "file")
task_run_receipt :: proc(owner: trl.Run_Owner, receipt: trl.Run_Receipt, arena: mem.Allocator) -> string {
	out, allocation := strings.builder_make(arena)
	if allocation != nil {return ""}
	pairs := [][2]string{
		{`{"taskId":`, owner.task},
		{`,"attemptId":`, owner.attempt},
		{`,"sessionId":`, owner.session},
		{`,"status":`, tc.SESSION_STATUS_NAMES[receipt.status]},
		{`,"taskState":`, receipt.task_state},
	}
	for pair in pairs {
		if !tc.json_write_part(&out, pair[0]) || !tc.json_write_string(&out, pair[1]) {return ""}
	}
	if receipt.handover != "" {
		if !tc.json_write_part(&out, `,"handoverId":`) || !tc.json_write_string(&out, receipt.handover) {return ""}
	}
	if !tc.json_write_part(&out, "}\n") {return ""}
	return strings.to_string(out)
}

@(private = "file")
task_run_interrupted: bool

@(private = "file")
task_run_on_signal :: proc "c" (_: posix.Signal) {
	intrinsics.atomic_store(&task_run_interrupted, true)
}

Task_Run_Signals :: struct {
	interrupt, terminate: proc "c" (_: posix.Signal),
}

// The caller restores the returned handlers.
task_run_watch_signals :: proc() -> (prior: Task_Run_Signals) {
	intrinsics.atomic_store(&task_run_interrupted, false)
	prior.interrupt = posix.signal(.SIGINT, task_run_on_signal)
	prior.terminate = posix.signal(.SIGTERM, task_run_on_signal)
	return
}

task_run_restore_signals :: proc(prior: Task_Run_Signals) {
	_ = posix.signal(.SIGINT, prior.interrupt)
	_ = posix.signal(.SIGTERM, prior.terminate)
}

task_run_signal_pending :: proc() -> bool {
	return intrinsics.atomic_load(&task_run_interrupted)
}

task_run_main :: proc(database, id: string, task: tc.Json, arena: mem.Allocator) -> int {
	prior := task_run_watch_signals()
	defer task_run_restore_signals(prior)

	host: Task_Run_Host
	if !task_run_host_start(&host, .Foreground, interrupted = task_run_signal_pending) {return command_fail("task run worker unavailable")}
	defer task_run_host_join(&host)
	job, refused := task_run_host_submit(&host, database, id, task, arena)
	task_run_host_close(&host)
	if job == nil {return command_fail(refused)}
	task_run_host_join(&host)
	defer task_run_job_destroy(job, arena)
	result := job.result
	if result.diagnostic != "" {_ = command_fail(result.diagnostic)}
	if result.message != "" {return command_fail(result.message)}
	line := task_run_receipt(job.run.owner, result.receipt, arena)
	if line == "" || !pdfcli.write_all(.Out, line) {return tc.EXIT_FAILURE}
	return result.code
}

// Compatibility names for the CLI and its counted catalog fixture.
Task_Run_Host :: workhost.Task_Run_Host
Task_Run_Job :: workhost.Task_Run_Job
Task_Run_Entry :: workhost.Task_Run_Entry
Task_Run_Result :: workhost.Task_Run_Result
Task_Run_Successor_Decider :: workhost.Task_Run_Successor_Decider
Task_Run_Successor_Decision :: workhost.Task_Run_Successor_Decision
Task_Run_Successor_Request :: workhost.Task_Run_Successor_Request
RUN_HOST_CLOSED :: workhost.RUN_HOST_CLOSED
RUN_HOST_FULL :: workhost.RUN_HOST_FULL
TASK_SUCCESSOR_DENIED :: workhost.TASK_SUCCESSOR_DENIED
task_run_host_start :: workhost.task_run_host_start
task_run_host_prepare :: workhost.task_run_host_prepare
task_run_prepare_successor :: workhost.task_run_prepare_successor
task_run_host_close :: workhost.task_run_host_close
task_run_host_closing :: workhost.task_run_host_closing
task_run_host_join :: workhost.task_run_host_join
task_run_host_try_join :: workhost.task_run_host_try_join
task_run_host_submit :: workhost.task_run_host_submit
task_run_job_wait :: workhost.task_run_job_wait
task_run_job_destroy :: workhost.task_run_job_destroy
