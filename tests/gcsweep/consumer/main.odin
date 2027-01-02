package main

// External consumer of the public sweep packages. Without a producer there is
// no authority, so an apply commits nothing.
import "core:fmt"
import "core:os"
import gs "../../../odin/gcsweep"
import gsl "../../../odin/gcsweep/local"

main :: proc() {
	policy, ok := gs.resolve({})
	request := gs.Commit_Request{mode = .Apply, selected = true}
	if !ok || gs.commit(request, nil) != .Unverified_Authority {os.exit(1)}
	inputs := [?]gs.Target_Input{{kind = .User, root = "synthetic", policy = policy, logs = .Missing}}
	report, built := gs.build(.Apply, inputs[:], {bound = true}, policy, 0)
	defer gs.report_destroy(&report)
	if !built || gs.report_failed(&report) {os.exit(1)}
	if gsl.directory_state("/nonexistent-gcsweep-base", {".noko"}) != .Unsafe {os.exit(1)}
	fmt.println("gcsweep consumer ok")
}
