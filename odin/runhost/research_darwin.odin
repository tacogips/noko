#+build darwin
package runhost

import kn "../knowledge"
import sr "../sessionreport"
import "core:crypto/sha2"

// Confirm using the session report reader and return a bounded projection.
// Paths, raw bindings and run output never leave this package.
research_run_read :: proc(root: string, id: u64, buffer: []u8) -> (run_id, inode, revision: u64, head, fingerprint: [32]u8, size: int, ok: bool) {
	owner, reason := session_report_read(root, id, context.allocator)
	if reason != .None {return}
	defer session_report_release(&owner)
	if len(owner.runs) != 1 || len(owner.stamps) != 1 {return}
	run := &owner.runs[0]
	stamp := &owner.stamps[0]
	if run.id != id || stamp.id != id || stamp.host_inode == 0 || stamp.revision == 0 || run.status != .Completed {return}

	b := Builder{buf = buffer, ok = true}
	bput(&b, `{"runId":"`)
	bput_u64(&b, id)
	bput(&b, `","revision":"`)
	bput_u64(&b, stamp.revision)
	bput(&b, `","workflowId":`)
	if !research_identifier(&b, run.workflow_id) {return}
	bput(&b, `,"status":"completed","steps":[`)
	for execution, i in run.executions {
		if i != 0 {bput(&b, ",")}
		bput(&b, `{"status":"`)
		bput(&b, sr.execution_status_name(execution.status))
		bput(&b, `","stepId":`)
		if !research_identifier(&b, execution.step_id) {return}
		bput(&b, "}")
	}
	bput(&b, "]}")
	if !b.ok {return}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, stamp.binding[:])
	sha2.final(&hash, fingerprint[:])
	return id, stamp.host_inode, stamp.revision, stamp.digest, fingerprint, b.n, true
}

@(private)
research_identifier :: proc(b: ^Builder, id: string) -> bool {
	if !b.ok || id == "" {return false}
	clean, reason := kn.markdown_prepare(id, context.allocator)
	if reason != .None {return false}
	defer delete(clean)
	bput_json(b, clean)
	return b.ok
}
