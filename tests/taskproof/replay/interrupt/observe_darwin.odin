#+build darwin
package interrupt

import tc "../../../../odin/taskcommand"
import local "../../../../odin/taskreconcile/local"

@(private)
Observed :: struct {
	world: State,
	registration: string,
	task: tc.Json,
	policy: tc.Run_Policy,
}

@(private = "file")
DURABLE :: `WITH
	reg AS (SELECT payload_json AS p FROM work_evidence WHERE json_extract(payload_json,'$.kind')='workflow'),
	published AS (SELECT payload_json AS p FROM work_evidence WHERE json_extract(payload_json,'$.kind')='sessionOutcome'),
	owner_loss AS (SELECT payload_json AS p FROM work_evidence WHERE json_extract(payload_json,'$.kind')='ownerLoss'),
	root AS (SELECT header_json AS h FROM workflow_runtime_snapshots WHERE parent_session_id IS NULL)
	SELECT json_object(
		'task',json(t.payload_json),'state',t.state,'version',t.version,'fence',t.fence,
		'attempts',(SELECT count(*) FROM work_attempts),
		'actor',coalesce((SELECT CASE attempt_id WHEN 'attempt-1' THEN 1 WHEN 'attempt-2' THEN 2 ELSE -1 END FROM work_attempts),0),
		'expires',coalesce((SELECT expires_at FROM work_leases),''),
		'lease',coalesce((SELECT state FROM work_leases),''),
		'claims',(SELECT count(*) FROM workflow_session_claims),
		'claim',coalesce((SELECT phase FROM workflow_session_claims),''),
		'registration',coalesce((SELECT json_extract(p,'$.registration') FROM reg),''),
		'ordinal',coalesce((SELECT json_extract(p,'$.policyProgress.ordinal') FROM reg),0),
		'anchor',coalesce((SELECT json_extract(p,'$.policyProgress.last') FROM reg),''),
		'executions',(SELECT count(*) FROM workflow_runtime_executions),
		'prefixRows',(SELECT count(*) FROM workflow_runtime_executions e
			JOIN workflow_runtime_payloads p ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256
			WHERE e.ordinal=0 AND (e.session_id=e.root_session_id OR e.session_id='prefix-child')
			AND json_extract(CAST(p.payload AS TEXT),'$.executionId')='prefix'
			AND json_extract(CAST(p.payload AS TEXT),'$.status')='completed'
			AND json_extract(CAST(p.payload AS TEXT),'$.acceptedOutput.value')=1),
		'pin',json(coalesce((SELECT json_extract(p,'$.policyInterrupt') FROM reg),'{}')),
		'warning',(SELECT count(*) FROM work_evidence e JOIN work_attempts a USING(task_id,session_id)
			WHERE json_extract(e.payload_json,'$.kind')='guardViolation'
			AND json_extract(e.payload_json,'$.attemptId')=a.attempt_id
			AND json_extract(e.payload_json,'$.code')='inactivity'),
		'pendingCancel',(SELECT count(*) FROM work_cancellations WHERE pending=1),
		'ownerLoss',(SELECT count(*) FROM owner_loss),
		'publications',(SELECT count(*) FROM published),
		'reports',(SELECT count(*) FROM root WHERE json_extract(h,'$.status')='completed'),
		'status',coalesce((SELECT json_extract(h,'$.status') FROM root),''),
		'failure',coalesce((SELECT json_extract(h,'$.failureKind') FROM root),''),
		'publishedStatus',coalesce((SELECT json_extract(p,'$.sessionStatus') FROM published),''),
		'attemptStatus',coalesce((SELECT json_extract(payload_json,'$.outcome.sessionStatus') FROM work_attempts),''),
		'attemptFailure',coalesce((SELECT json_extract(payload_json,'$.outcome.failureKind') FROM work_attempts),''),
		'stops',(SELECT count(*) FROM work_decisions WHERE json_extract(payload_json,'$.kind.kind')='stop'),
		'boundStops',(SELECT count(*) FROM work_decisions d WHERE json_extract(d.payload_json,'$.kind.kind')='stop'
			AND json_extract(d.payload_json,'$.producer')='system' AND EXISTS(
				SELECT 1 FROM json_each(d.payload_json,'$.caused_by') c JOIN work_evidence e ON e.id=c.value
				WHERE e.task_id=d.task_id AND e.session_id=d.session_id AND json_extract(e.payload_json,'$.kind')='guardViolation')))
	FROM work_tasks t WHERE id='interrupt'`

@(private = "file")
num :: proc(obj: tc.Json, key: string) -> (number: i64, ok: bool) {
	value := tc.json_get(obj, key) or_return
	if value.kind != .Number {return 0, false}
	return tc.counter_of(value)
}

@(private)
observe :: proc(f: ^Fixture) -> (Observed, string) {
	raw, failure := query(f, DURABLE)
	if failure != "" {return {}, failure}
	json, parsed := tc.json_parse(raw)
	if !parsed {return {}, "invalid SQL observation"}
	out, ok := project(f, json)
	if !ok {return {}, "incomplete or inconsistent SQL observation"}
	return out, ""
}

@(private = "file")
project :: proc(f: ^Fixture, json: tc.Json) -> (out: Observed, ok: bool) {
	w := &out.world
	// SQL emits an object of typed values. A missing projection key is an error.
	out.task = tc.json_get(json, "task") or_return
	out.policy = tc.run_policy(out.task) or_return
	w.stage = "init"
	out.registration = tc.json_string(json, "registration") or_return
	if out.policy.active {
		w.stage, w.mode = "ready", f.mode
		guard := tc.json_get(out.task, "guard") or_return
		w.actionName = tc.json_string(guard, "onViolation") or_return
		director := tc.json_get(out.task, "director") or_return
		human := tc.json_get(director, "humanEscalation") or_return
		flag := tc.json_get(human, "escalateOnGuardViolation") or_return
		if flag.kind != .Bool {return}
		w.escalation, w.localBackend = flag.boolean, out.policy.monitors_local
	}
	w.attempts = num(json, "attempts") or_return
	w.owner = num(json, "actor") or_return
	w.version = num(json, "version") or_return
	w.fence = num(json, "fence") or_return
	w.ordinal = num(json, "ordinal") or_return
	executions := num(json, "executions") or_return
	prefix_rows := num(json, "prefixRows") or_return
	w.expiry = offset_of(tc.json_string(json, "expires") or_return) or_return
	w.anchorWall = offset_of(tc.json_string(json, "anchor") or_return) or_return
	w.publications = num(json, "publications") or_return
	w.accepted = num(json, "reports") or_return
	lease := tc.json_string(json, "lease") or_return
	claims := num(json, "claims") or_return
	claim := tc.json_string(json, "claim") or_return
	status := tc.json_string(json, "status") or_return
	failure := tc.json_string(json, "failure") or_return
	published := tc.json_string(json, "publishedStatus") or_return
	attempt_status := tc.json_string(json, "attemptStatus") or_return
	attempt_failure := tc.json_string(json, "attemptFailure") or_return
	task_state := tc.json_string(json, "state") or_return
	stops := num(json, "stops") or_return
	bound_stops := num(json, "boundStops") or_return
	w.ownerLoss = (num(json, "ownerLoss") or_return) == 1
	w.cancelled = (num(json, "pendingCancel") or_return) == 1 || status == "cancelled"
	w.stopped = out.registration == "stopped" || f.stopped
	w.lost = f.lost
	w.entries, w.pending = f.entries, f.active
	w.wall, w.tick = f.clock.wall, f.clock.tick
	w.pollWall, w.pollTick, w.polled = f.clock.poll_wall, f.clock.poll_tick, f.clock.polled
	w.anchorTick = f.clock.anchor_tick
	w.wallSound, w.tickSound = true, true
	w.elapsed, w.idle = i64(f.clock.wall_ms.value), i64(f.clock.idle_ms.value)
	w.known = !w.polled || (f.clock.wall_ms.known && f.clock.idle_ms.known)
	w.warning = (num(json, "warning") or_return) > 0 && out.policy.action == .Warn && f.warned
	pin := tc.json_get(json, "pin") or_return
	if len(pin.items) != 0 {
		w.pin.ordinal = num(pin, "ordinal") or_return
		w.pin.wall = num(pin, "wallBits") or_return
		w.pin.idle = num(pin, "idleBits") or_return
		w.pin.at = offset_of(tc.json_string(pin, "at") or_return) or_return
		w.pin.cause = f.captured_cause
		wall_known := num(pin, "wallKnown") or_return
		idle_known := num(pin, "idleKnown") or_return
		if !f.checkpoint.interrupt ||
		   instant(w.pin.at) != f.checkpoint.observed_at ||
		   w.pin.ordinal != i64(f.checkpoint.measurement.ordinal) ||
		   w.pin.wall != i64(f.checkpoint.measurement.wall_ms.value) ||
		   w.pin.idle != i64(f.checkpoint.measurement.idle_ms.value) ||
		   wall_known != i64(f.checkpoint.measurement.wall_ms.known) ||
		   idle_known != i64(f.checkpoint.measurement.idle_ms.known) {return}
	} else if f.checkpoint.interrupt {
		return
	}
	if w.ordinal != executions || executions != prefix_rows || stops != bound_stops {return}
	switch out.registration {
	case "":
		if w.attempts != 0 || claims != 0 || task_state != "ready" {return}
	case "queued", "delivered", "stopped":
		if w.attempts != 1 || claims != 1 || task_state != "running" ||
		   lease != "active" || claim != "active" || w.publications != 0 {return}
		w.stage = out.registration
		if out.registration == "delivered" {
			w.stage = "latched" if len(pin.items) > 0 else "running"
		}
	case "settled", "cancelled":
		if lease != "released" || claim != "released" || w.publications != 1 ||
		   status != published || status != attempt_status {return}
		// Owned cancellation uses a durable cancellation failure marker. Its
		// modeled failure field is reserved for execution/guard failures.
		if status == "cancelled" {
			if failure != "cancelled" || attempt_failure != failure {return}
			failure = ""
		} else if failure != attempt_failure {return}
		s, valid := tc.session_status_of(status)
		if !valid {return}
		w.stage = "closed"
		w.outcome = {fmt_status(s), task_state, failure, i64(tc.run_exit_code(s, failure, false, false, false)), stops}
	case "fenced":
		if !w.ownerLoss || w.publications != 0 || stops != 0 || status != "failed" ||
		   failure != `{"unknown":"leaseLost"}` || lease != "fenced" || claim != "released" {return}
		w.stage = "orphaned"
	case:
		return
	}
	if w.attempts != 0 {
		status_check, failure_check, read_error := local.run_session_state(string(f.database), f.owner.session)
		if read_error != "" {return {}, false}
		stored_status, _ := tc.session_status_of(status)
		native_failure := "cancelled" if out.registration == "cancelled" else failure
		if status_check != stored_status || failure_check != native_failure {return}
	}
	return out, true
}

@(private)
fmt_status :: proc(status: tc.Session_Status) -> string {
	switch status {
	case .Created: return "Created"
	case .Running: return "Running"
	case .Suspended: return "Suspended"
	case .Completed: return "Completed"
	case .Failed: return "Failed"
	case .Cancelled: return "Cancelled"
	}
	return ""
}

// Independent before/after image for refused transactions and crash cuts.
// Columns retain the raw payloads and digests, including evidence the model
// projects into a single counter.
@(private)
durable_image :: proc(f: ^Fixture) -> (string, string) {
	return query(f, `SELECT json_array(
		(SELECT json_group_array(json_array(id,version,fence,state,payload_json)) FROM work_tasks ORDER BY id),
		(SELECT json_group_array(json_array(session_id,attempt_id,state,generation,launch_phase,superseded_by_fence,payload_json))
			FROM work_attempts ORDER BY session_id),
		(SELECT json_group_array(json_array(session_id,fence,state,credential_digest,expires_at)) FROM work_leases ORDER BY session_id),
		(SELECT json_group_array(json_array(session_id,generation,owner,phase,execution_id)) FROM workflow_session_claims ORDER BY session_id),
		(SELECT json_group_array(json_array(id,task_id,session_id,payload_json)) FROM work_evidence ORDER BY rowid),
		(SELECT json_group_array(json_array(id,task_id,session_id,payload_json)) FROM work_decisions ORDER BY rowid),
		(SELECT json_group_array(json_array(decision_id,payload_json)) FROM work_decision_applications ORDER BY decision_id),
		(SELECT json_group_array(json_array(id,task_id,session_id,payload_json)) FROM work_findings ORDER BY id),
		(SELECT json_group_array(json_array(session_id,pending,pending_handover,cancellation_kind)) FROM work_cancellations ORDER BY session_id),
		(SELECT json_group_array(json_array(session_id,root_session_id,parent_session_id,header_json)) FROM workflow_runtime_snapshots ORDER BY rowid),
		(SELECT json_group_array(json_array(session_id,ordinal,root_session_id,payload_sha256)) FROM workflow_runtime_executions ORDER BY rowid),
		(SELECT json_group_array(json_array(root_session_id,sha256,hex(payload))) FROM workflow_runtime_payloads ORDER BY rowid),
		(SELECT json_group_array(json_array(root_session_id,parent_sha256,child_sha256)) FROM workflow_runtime_payload_refs ORDER BY rowid),
		(SELECT json_group_array(json_array(invocation_key,root_session_id,payload_sha256,role)) FROM workflow_nested_invocation_refs ORDER BY rowid),
		(SELECT json_group_array(json_array(id,consumed,payload_json)) FROM work_pending_reservations ORDER BY id),
		(SELECT json_group_array(json_array(id,digest,status,payload_json)) FROM work_handovers ORDER BY id))`)
}
