// The boundary to the process that runs agents. This package names no agent:
// odin/meshagent supplies the procedures.
package meshserve

import "core:mem"

// Borrowed for the call of start.
Run_Task :: struct {
	task_id, drone_id, topic, payload: string,
}

// What start did. The zero value: no drone row exists.
Launch_Result :: enum u8 {
	Not_Recorded,
	Recorded_Failure, // the row exists and says the drone never ran
	Started,
}

// What the drone store says about one drone. The zero value proves nothing.
Drone_View :: enum u8 {
	Unknown,
	Absent,
	Live,
	Settled,
}

// A settled drone. The strings are owned by allocator.
Run_Result :: struct {
	state, reason, answer: string,
	total:                 i64, // bytes before the cut
	allocator:             mem.Allocator,
}

run_result_release :: proc(r: ^Run_Result) {
	if r.allocator.procedure != nil {
		delete(r.state, r.allocator)
		delete(r.reason, r.allocator)
		delete(r.answer, r.allocator)
	}
	r^ = {}
}

Runner :: struct {
	ctx:        rawptr,
	max_drones: int,
	topic_ok:   proc(ctx: rawptr, topic: string) -> bool,
	start:      proc(ctx: rawptr, task: Run_Task) -> Launch_Result,
	// Drives every running drone. live counts them, finished is true when one ended.
	tick:       proc(ctx: rawptr, stop: bool) -> (live: int, finished: bool),
	cancel:     proc(ctx: rawptr, drone_id: string),
	inspect:    proc(ctx: rawptr, drone_id: string, out: ^Run_Result) -> Drone_View,
	// Optional. true proves that this runner drives the drone and that its store
	// says it runs. It reads only; false proves nothing and nil knows nothing.
	witness:    proc(ctx: rawptr, drone_id: string) -> bool,
}

// Opens the runner for an admitted store. open reports its own failure and
// leaves nothing to close when exit is not zero; else close runs once.
Agent_Host :: struct {
	ctx:   rawptr,
	open:  proc(ctx: rawptr, root: string, err_fd: i32) -> (runner: Runner, exit: int),
	close: proc(ctx: rawptr), // stops and joins every drone, then releases
}
