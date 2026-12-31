#+build darwin
package interrupt

import local "../../../../odin/taskreconcile/local"

@(private = "file")
ROLLBACK_TRIGGER :: `CREATE TRIGGER taskproof_rollback BEFORE INSERT ON work_evidence
	WHEN json_extract(NEW.payload_json,'$.kind')='sessionOutcome'
	BEGIN SELECT RAISE(ABORT,'taskproof final write cut'); END`

@(private = "file")
CHANGE_PREFIX :: `INSERT INTO workflow_runtime_snapshots
	SELECT 'changed-prefix',root_session_id,session_id,
		json_set(header_json,'$.sessionId','changed-prefix','$.parentSessionId',session_id)
	FROM workflow_runtime_snapshots WHERE parent_session_id IS NULL;
	INSERT INTO workflow_runtime_executions
	SELECT 'changed-prefix',0,root_session_id,'missing-payload-digest'
	FROM workflow_runtime_snapshots WHERE session_id='changed-prefix';`

@(private = "file")
RESTORE_PREFIX :: `DELETE FROM workflow_runtime_executions WHERE session_id='changed-prefix';
	DELETE FROM workflow_runtime_snapshots WHERE session_id='changed-prefix';`

@(private)
settle :: proc(f: ^Fixture, owner: local.Run_Owner, input: Input) -> (Reply, string) {
	switch input.cut {
	case "commit", "report", "rollback", "lost_reply":
	case: return {}, "unknown settlement cut"
	}
	guard: ^local.Run_Guard_Observation
	final: ^local.Run_Record
	captured := f.checkpoint
	record := local.Run_Record{session = owner.session, status = .Completed}
	changed_prefix := false
	if input.binding != "none" {
		if captured.interrupt {
			guard = &captured
			switch input.binding {
			case "current":
			case "ordinal": captured.progress.ordinal += 1
			case "session": captured.session = "different-session"
			case "attempt": captured.attempt = "different-attempt"
			case "fence": captured.fence += 1
			case "pin": captured.measurement.wall_ms.value += 1
			case "prefix": changed_prefix = true
			case: return {}, "unknown settlement binding"
			}
		} else if f.mode == "report" || (f.warned && input.cut == "report") {
			if input.binding != "current" {return {}, "unsupported final report binding mutation"}
			final = &record
		} else if input.binding != "current" {
			return {}, "unknown settlement binding"
		}
	}
	before, read_problem := durable_image(f)
	if read_problem != "" {return {}, read_problem}
	if changed_prefix {
		if failure := execute(f, CHANGE_PREFIX); failure != "" {return {}, failure}
	}
	if input.cut == "rollback" {
		if failure := execute(f, ROLLBACK_TRIGGER); failure != "" {return {}, failure}
	}
	receipt, failure, refusal := local.run_settle(string(f.database), owner, instant(input.wall),
		final_record = final, guard = guard)
	if changed_prefix {
		if problem := execute(f, RESTORE_PREFIX); problem != "" {return {}, problem}
	}
	if input.cut == "rollback" {
		if problem := execute(f, "DROP TRIGGER taskproof_rollback"); problem != "" {return {}, problem}
	}
	if failure != "" {
		after, image_error := durable_image(f)
		if image_error != "" {return {}, image_error}
		if before != after || receipt != {} {return {}, "refused settlement changed the durable transaction image"}
		if input.cut == "rollback" && failure == "work store error: taskproof final write cut" && refusal == .None {
			return {"Rolled_Back", ""}, ""
		}
		return native_reply("", failure, refusal)
	}
	f.active = false
	if input.cut == "lost_reply" {
		// The transport boundary drops a successful response. Observation
		// proceeds exclusively through fresh database reads.
		return {"Unknown", ""}, ""
	}
	durable, problem := observe(f)
	if problem != "" {return {}, problem}
	out := durable.world.outcome
	if out.status != fmt_status(receipt.status) || out.failure != receipt.failure ||
	   out.state != receipt.task_state || receipt.task != owner.task ||
	   receipt.attempt != owner.attempt || receipt.session != owner.session {
		return {}, "writer receipt differs from the reopened outcome"
	}
	return {"Committed", ""}, ""
}
