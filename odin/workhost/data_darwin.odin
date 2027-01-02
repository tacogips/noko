#+build darwin
package workhost

import "core:time"
import tc "../taskcommand"

task_run_selector_stop :: proc(raw: rawptr) -> bool {
	run := cast(^Task_Run)raw
	if run.selector_stopped || run.stop != .None {return true}
	if !task_run_check_signal(run) {return true}
	elapsed := time.tick_since(run.renewed)
	if elapsed < 0 || elapsed >= task_run_lease_window(run) {
		run.stop = .Lease_Lost
		return true
	}
	if elapsed >= time.Duration(run.policy.heartbeat_nanos) && !task_run_renew(run) {
		run.selector_stopped = true
		return true
	}
	return !task_run_guard_check(run, polling = true)
}

task_run_evaluate_data :: proc(run: ^Task_Run, node: tc.Node, variables: ^tc.Variables) -> (tc.Data_Result, bool) {
	// lifetime: this call is synchronous and both the poll and variables borrow
	// the command's live run. Evaluator scratch is freed before this returns.
	result, ok := tc.evaluate_data(node, variables, {ctx = run, check = task_run_selector_stop}, context.allocator, run.arena)
	if !task_run_checkpoint(run, true) || !ok {return {}, false}
	return result, true
}
