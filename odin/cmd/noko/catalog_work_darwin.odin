#+build darwin
package main

import "core:time"
import "core:mem"
import trl "../../taskreconcile/local"

// Host-only composition. The local command is supplied to task_run_host_submit
// independently. The supervisor retains work across shutdown and joins it.
@(private)
catalog_work_serve :: proc(opts: Catalog_Serve_Options, run_store: string, start: time.Tick, work: ^Task_Run_Host) -> int {
	if work == nil || work.mode != .Composed {return 1}
	return catalog_serve_with_work(opts, run_store, start, work)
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
