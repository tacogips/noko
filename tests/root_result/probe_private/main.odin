package main

// Every name here is internal to runhost. The build must refuse each one with
// a not exported diagnostic. A missing import cannot pass for a refusal.

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.root_result_stage
	_ = runhost.Staged_Result{}
	_ = runhost.wipe_staged
	_ = runhost.session_result_main
	_ = runhost.root_result_recheck
	_ = runhost.Result_Trace{}
	_ = runhost.trace_reader
	_ = runhost.result_reader
	_ = runhost.session_read_final_check
	_ = runhost.native_result_write
}
