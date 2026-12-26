package specialisthost

// Settlement of a supervised run from what the store can still confirm.

// How the settlement ended. The zero value is the worst case.
Run_End :: enum {
	Broken, // the store is unknown or the lease is lost
	Failed,
	Cancelled,
	Completed,
}

// Reads whether a cancel was asked. is_cancel_requested, except under fault
// injection.
Cancel_Read :: proc(store: ^Store, task_id: string) -> (bool, Status)

// A run that the supervisor reaped.
Run_Result :: struct {
	dispatch_id, task_id: string,
	running_version:      i64,
	succeeded:            bool, // the workflow itself succeeded
	store_lost:           bool, // a read or a renewal failed during the run
	answer:               string,
}

// Records the result, or the fence of a confirmed cancel. A state that cannot
// be read is never recorded as a failure of the workflow: the dispatch stays
// running, so that it is not executed again and orphan recovery finds it once
// the run lock is free. status is .Ok unless a store operation refused.
settle_run :: proc(store: ^Store, run: Run_Result, read: Cancel_Read = is_cancel_requested) -> (end: Run_End, status: Status) {
	requested, known := read(store, run.task_id)
	if known != .Ok {return .Broken, known}
	if !requested {
		if run.store_lost {return .Broken, .Ok}
		recorded := finish_dispatch(store, run.dispatch_id, run.task_id, run.running_version, run.succeeded,
			run.answer if run.succeeded else "")
		if recorded == .Ok {return .Completed if run.succeeded else .Failed, .Ok}
		// A cancel may commit between the last read and the finish.
		requested, known = read(store, run.task_id)
		if known != .Ok {return .Broken, known}
		if !requested {return .Broken if recorded == .Store_Failed else .Failed, recorded}
	}
	if fenced := fence_cancelled_dispatch(store, run.dispatch_id, run.task_id); fenced != .Ok {
		return .Broken if run.store_lost || fenced == .Store_Failed else .Failed, fenced
	}
	return .Broken if run.store_lost else .Cancelled, .Ok
}
