#+build darwin
package main

import "core:time"
import "core:mem"
import "core:thread"
import trl "../../taskreconcile/local"

// The embedding caller supplies the invocation independently of the socket
// and installs its own decider when starting the composed Work host.
@(private)
Catalog_Work_Invocation :: struct {
	request: Task_Run_Local_Request,
	data: rawptr,
	// Borrowed result strings are valid only during this synchronous call.
	result: proc(rawptr, Task_Run_Result),
}

@(private = "file")
Catalog_Work_Listener :: struct {
	opts: Catalog_Serve_Options,
	store: string,
	start: time.Tick,
	host: ^Task_Run_Host,
	code: int,
}

@(private = "file")
catalog_work_listen :: proc(listener: ^Catalog_Work_Listener) {
	listener.code = catalog_serve_with_work(listener.opts, listener.store, listener.start, listener.host)
}

@(private)
catalog_work_serve :: proc(opts: Catalog_Serve_Options, run_store: string, start: time.Tick, work: ^Task_Run_Host,
                           invocation: Catalog_Work_Invocation = {}) -> int {
	if work == nil || work.mode != .Composed {return 1}
	if invocation.request == nil {return catalog_serve_with_work(opts, run_store, start, work)}
	if invocation.result == nil {return 1}

	listener := Catalog_Work_Listener{opts, run_store, start, work, 1}
	// lifetime: this supervisor joins the listener before its stack and the
	// borrowed options, store and host can expire.
	server := thread.create_and_start_with_poly_data(&listener, catalog_work_listen)
	if server == nil {
		task_run_host_join(work)
		return 1
	}
	allocator := context.allocator
	job, refused := task_run_host_dispatch(work, invocation.request, allocator)
	if job == nil {
		invocation.result(invocation.data, task_run_failure(refused))
	} else {
		result := task_run_job_wait(work, job)
		if result.receipt.session != "" {trl.task_run_durability_boundary("work-successor-receipt-before")}
		invocation.result(invocation.data, result)
		if result.receipt.session != "" {trl.task_run_durability_boundary("work-successor-receipt-after")}
		task_run_job_destroy(job, allocator)
	}
	thread.destroy(server)
	task_run_host_join(work)
	return listener.code
}

// The same signed report operation is used during foreground execution.
// Reopen supplies an existing source identity separately from the listener.
@(private)
catalog_work_recover :: proc(database, source: string, arena: mem.Allocator) -> (trl.Run_Receipt, bool, string) {
	since, delay := time.tick_now(), TASK_RUN_BUSY_BACKOFF
	for {
		receipt, state, message := trl.run_report_suspended(database, source, task_run_now, arena)
		if task_run_retry(message, since, TASK_RUN_BUSY_WINDOW, &delay, false) {continue}
		return receipt, state == .Published, message
	}
}
