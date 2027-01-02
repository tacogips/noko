#+build darwin
package main

import "core:time"
import "core:thread"
import "../../workhost"

Catalog_Work_Invocation :: workhost.Invocation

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
	_ = workhost.invoke(work, invocation)
	thread.destroy(server)
	task_run_host_join(work)
	return listener.code
}

catalog_work_recover :: workhost.recover
