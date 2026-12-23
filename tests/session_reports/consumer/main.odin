package main

// Independent consumer of the pure report decisions.

import sr "../../../odin/sessionreport"
import "core:os"

main :: proc() {
	status, ok := sr.execution_status(.Closed_Uncertain, .None, .Failed)
	if !ok || status != .Running {os.exit(1)}
	if sr.session_status(.None, false, true) != .Suspended {os.exit(1)}
	if sr.stale(true, 1, true, 1000) || !sr.stale(true, 1, true, 1001) {os.exit(1)}
	ids: [2]u64
	n := 0
	if !sr.sorted_insert(ids[:], &n, 10) || !sr.sorted_insert(ids[:], &n, 2) || ids != ([2]u64{2, 10}) {os.exit(1)}
}
