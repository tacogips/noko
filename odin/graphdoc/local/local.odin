#+build darwin
// The name is distinct from odin/flowplan/local. Odin uses it as the symbol
// prefix, so two packages named local cannot link into one program.
package graphdoc_local

// The production reader of the runtime profile: the confirmed receipt of
// `noko session status`. It never lists, repairs or resumes. This adapter
// carries the runhost closure that odin/graphdoc must not.

import graphdoc ".."
import runhost "../../runhost"
import ss "../../sessionstatus"

read_confirmed :: proc(ctx: rawptr, root: string, id: u64) -> (ss.Session_Status, bool) {
	receipt, reason := runhost.session_read(root, id)
	if reason != .None { return {}, false }
	return runhost.session_status(receipt), true
}

// A runtime grant over one private store and session. `root` is borrowed.
runtime_target :: proc(root: string, session_id: u64) -> graphdoc.Runtime_Target {
	return {root = root, session_id = session_id, read = read_confirmed}
}
