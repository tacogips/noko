#+build darwin
package workhost

import "core:time"
import "core:mem"
import trl "../taskreconcile/local"

// The embedding caller supplies the invocation independently of the socket
// and installs its own decider when starting the composed Work host.
Invocation :: struct {
	request: Task_Run_Local_Request,
	data: rawptr,
	// Borrowed result strings are valid only during this synchronous call.
	result: proc(rawptr, Task_Run_Result),
}

// Execute and deliver one local invocation. The embedding owner keeps the
// host, request and sink alive until this synchronous operation returns.
invoke :: proc(work: ^Task_Run_Host, invocation: Invocation, admission := Admission{}) -> bool {
	if work == nil || work.mode != .Composed || invocation.request == nil || invocation.result == nil {return false}
	allocator := context.allocator
	job, refused := task_run_host_dispatch(work, invocation.request, allocator, admission)
	if job == nil {
		invocation.result(invocation.data, task_run_failure(refused))
	} else {
		result := task_run_job_wait(work, job)
		if result.receipt.session != "" {trl.task_run_durability_boundary("work-successor-receipt-before")}
		invocation.result(invocation.data, result)
		if result.receipt.session != "" {trl.task_run_durability_boundary("work-successor-receipt-after")}
		task_run_job_destroy(job, allocator)
	}
	return true
}

// The same signed report operation is used during foreground execution.
// Reopen supplies an existing source identity separately from the listener.
recover :: proc(database, source: string, arena: mem.Allocator, admission := Admission{}, selected := trl.Work_Panel_Row{}) -> (trl.Run_Receipt, bool, string) {
	since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
	for {
		receipt, state, message := trl.run_report_suspended(database, source, task_run_now, arena, admission.store, admission.gate, selected)
		if task_run_retry(message, since, TASK_RUN_BUSY_WINDOW, &delay, nil) {continue}
		return receipt, state == .Published, message
	}
}
