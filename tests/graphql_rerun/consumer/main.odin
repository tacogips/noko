package main

// An independent consumer of the public guarded rerun API. It imports only
// runhost and uses what an outside operator host may use: the typed request,
// the guard values, the typed outcomes and the confirmed lineage reader.
// Nothing is opened. Compiling is the check, and running it prints one line.

import "core:fmt"
import runhost "../../../odin/runhost"

refuse :: proc(ctx: rawptr, o: runhost.Rerun_Observed) -> bool {
	return false
}

main :: proc() {
	grant := [?]string{"--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home"}
	req, ok := runhost.rerun_request("7", "8", "/tmp/store-x", "review", grant[:])
	if !ok || req.parent != 7 || req.child != 8 { panic("request") }
	guard := runhost.Rerun_Guard{admit = refuse}
	res := runhost.rerun_execute(runhost.Derive_Request{}, &guard, runhost.Platform{}, context.allocator)
	if res.outcome != runhost.Rerun_Outcome.Failed || res.published { panic("outcome") }
	body, read := runhost.rerun_lineage_json("relative", 8, context.allocator)
	if read || body != nil { panic("lineage") }
	fmt.println("graphql rerun consumer ok")
}
