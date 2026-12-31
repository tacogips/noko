#+build darwin
package interrupt

import "core:fmt"
import tc "../../../../odin/taskcommand"
import tr "../../../../odin/taskreconcile"
import local "../../../../odin/taskreconcile/local"

@(private = "file")
ACTORS := [2]struct {
	session, attempt, decision, claim, credential, token: string,
}{
	{"session-1", "attempt-1", "decision-1", "claim-1",
		"0123456789abcdefghijklmnopqrstuv", "0123456789abcdefghijklmnopqrstuw"},
	{"session-2", "attempt-2", "decision-2", "claim-2",
		"1123456789abcdefghijklmnopqrstuv", "1123456789abcdefghijklmnopqrstuw"},
}

// Public key from a published Ed25519 test vector. The replay never signs.
@(private = "file")
REPORT_KEY :: [32]u8{
	0xd7, 0x5a, 0x98, 0x01, 0x82, 0xb1, 0x0a, 0xb7, 0xd5, 0x4b, 0xfe, 0xd3, 0xc9, 0x64, 0x07, 0x3a,
	0x0e, 0xe1, 0x72, 0xf3, 0xda, 0xa6, 0x23, 0x25, 0xaf, 0x02, 0x1a, 0x68, 0xf7, 0x07, 0x51, 0x1a,
}

@(private = "file")
PROGRESS :: `{"executionId":"prefix","backend":"local","stepId":"one","status":"completed","acceptedOutput":{"value":1}}`

@(private = "file")
LATE :: `{"executionId":"late","backend":"local","stepId":"one","status":"completed","acceptedOutput":{"value":2}}`

@(private)
drive :: proc(f: ^Fixture, input: Input) -> (Reply, string) {
	minimum, maximum :: i64(0), i64(100 * MS)
	if input.wall < minimum || input.wall > maximum || input.tick < minimum || input.tick > maximum ||
	   input.stored < 0 || input.stored > 100 {
		return {}, "outside Interrupt replay clock domain"
	}
	if (input.op == "admit" || input.op == "deliver") && (input.actor < 1 || input.actor > 2) {
		return {}, "actor must be 1 or 2"
	}
	db, at := string(f.database), instant(input.wall)
	owner := f.owner
	if f.lost {owner.digest = "lost owner credential"}
	switch input.op {
	case "init":
		return {}, ""
	case "configure":
		return {}, configure(f, input)
	case "admit":
		return admit(f, input.actor)
	case "deliver":
		actor := ACTORS[input.actor-1]
		failure := local.run_deliver(db, owner, actor.credential, actor.token, at)
		if failure != "" {return native_reply("", failure)}
		if f.mode != "overtaken" {
			// The fixture executor is synchronous and enters only once after
			// successful delivery. Its pending result is held until stop.
			if record_error := local.run_record(db, owner, {session = owner.session, status = .Running}, at); record_error != "" {
				return {}, record_error
			}
			f.entries += 1
			f.active = true
		}
		return {"Delivered", ""}, ""
	case "renew":
		return native_reply("Renewed", local.run_renew(db, owner, owner.ttl_nanos, at,
			queued = f.last.registration == "queued"))
	case "sample", "progress", "nested":
		return checkpoint(f, input, owner)
	case "late":
		failure := local.run_record(db, owner, {session = owner.session, status = .Running, payload = LATE}, at)
		return native_reply("Checked", failure)
	case "stop":
		failure := local.run_mark_stopped(db, owner, at)
		if failure == "" {f.stopped, f.active = true, false}
		return native_reply("Stopped", failure)
	case "cancel_pending":
		return native_reply("Pending", local.decide_task(db, {choice = .Cancel, task = owner.task,
			expected = u64(f.last.world.version), principal = "replay", decision_id = "cancel"}, instant(f.last.world.wall)))
	case "cancel":
		failure := local.run_cancel(db, owner, at)
		if failure == "" {f.active = false}
		return native_reply("Committed", failure)
	case "lose":
		// Withdraw delivery of the original credential from the fixture.
		// Persisted lease and registration stay available to recovery.
		f.lost = true
		return {"Lost", ""}, ""
	case "reconcile":
		recovery_at := instant(f.last.world.expiry + 2 * MS)
		ids, failure := local.scan(db, recovery_at)
		if failure != "" {return {}, failure}
		if len(ids) != 1 || ids[0] != owner.session {return {}, "expired owner was not independently discovered"}
		failure = local.apply(db, ids, recovery_at)
		if failure == "" {f.active = false}
		for code in tr.Refusal {
			if code != .None && failure == tr.refusal_message(code) {
				return {"Refused", fmt.tprintf("%v", code)}, ""
			}
		}
		return native_reply("Fenced", failure)
	case "settle":
		return settle(f, owner, input)
	case "reopen":
		// All production operations close their connections. The next durable
		// projection opens the private file again, including on repeat reads.
		return {"Observed", ""}, ""
	}
	return {}, "unknown Interrupt operation"
}

@(private = "file")
configure :: proc(f: ^Fixture, input: Input) -> string {
	if f.mode != "" {return "fixture already configured"}
	hard, ttl := 100, 100
	switch input.mode {
	case "clock": ttl = 50
	case "hard", "report": hard = 50
	case "overtaken": hard = 51
	case "idle", "nested", "race":
	case: return "unknown Interrupt fixture mode"
	}
	switch input.actionName {
	case "fail", "askDirector", "warn":
	case: return "unknown guard action"
	}
	backend := "codex" if !input.localBackend else "local"
	escalation := "true" if input.escalation else "false"
	root := "nested-root" if input.mode == "nested" else "w"
	sql := fmt.tprintf(`UPDATE work_tasks SET payload_json=json_set(payload_json,
		'$.plan.workflow.name','%s',
		'$.guard',json_object('onViolation','%s',
			'lease',json_object('ttlMs',%d,'heartbeatMs',10),
			'budget',json_object('maxAttempts',1,'maxWallClockMs',%d),
			'inactivity',json_object('stallTimeoutMs',50,'monitorIntervalMs',10,'heartbeatBackends',json_array('%s'))),
		'$.director.humanEscalation',json_object('escalateOnGuardViolation',json('%s')))
		WHERE id='interrupt'`, root, input.actionName, ttl, hard, backend, escalation)
	failure := execute(f, sql)
	if failure == "" {f.mode = input.mode}
	return failure
}

@(private = "file")
admit :: proc(f: ^Fixture, n: i64) -> (Reply, string) {
	actor := ACTORS[n-1]
	db := string(f.database)
	root := "nested-root" if f.mode == "nested" else "w"
	pins, allocation := make(map[string]local.Run_Workflow_Pin, 2, context.allocator)
	if allocation != nil {return {}, "workflow pin allocation failed"}
	for name in ([]string{"w", "nested-root"}) {
		if name == "nested-root" && root != name {continue}
		pin, found, failure := local.run_workflow_pin(db, name, .Any)
		if !found || failure != "" {return {}, fmt.tprintf("fixture workflow pin unavailable: %s", failure)}
		if _, err := map_insert(&pins, name, pin); err != nil {return {}, "workflow pin insertion failed"}
	}
	lease, valid := tc.lease_policy(f.last.task)
	if !valid {return {}, "invalid preflight lease policy"}
	request := local.Run_Request{
		task = "interrupt", workflow = root, session = actor.session, attempt = actor.attempt,
		decision = actor.decision, claim = actor.claim, credential = actor.credential, launch_token = actor.token,
		expected_version = f.last.world.version, ttl_nanos = lease.ttl_nanos, heartbeat_nanos = lease.heartbeat_nanos,
		prepared_task = f.last.task, workflows = pins, ticket = u64(n), slot = int(n-1),
		mode = .Foreground, report_key = REPORT_KEY,
	}
	winner, message, disposition := local.run_admit_registered(db, request, instant(0), {})
	if disposition == .Committed {
		if message != "" || winner.session != actor.session {return {}, "inconsistent committed registration"}
		f.owner = winner
		return {"Admitted", ""}, ""
	}
	if disposition != .Rolled_Back {return {}, fmt.tprintf("unconfirmed registration: %s", message)}
	return native_reply("", message)
}

@(private)
native_reply :: proc(success, failure: string, refusal := tc.Run_Refusal.None) -> (Reply, string) {
	if refusal != .None && failure != tc.run_refusal_message(refusal) {return {}, failure}
	if failure == "" {return {success, ""}, ""}
	switch failure {
	case "task run custody could not be verified": return {"Refused", "Registration_Unverified"}, ""
	case "task policy evidence could not be verified": return {"Refused", "Guard_Evidence_Unavailable"}, ""
	}
	for code in tc.Run_Refusal {
		if failure == tc.run_refusal_message(code) {return {"Refused", fmt.tprintf("%v", code)}, ""}
	}
	return {}, failure
}

@(private = "file")
checkpoint :: proc(f: ^Fixture, input: Input, owner: local.Run_Owner) -> (Reply, string) {
	// The writer's public boundary accepts elapsed facts. For coincident
	// readings the fixture can supply a single exact duration. Independent
	// clocks and polling require the host's private guard sampler.
	if input.wall != input.tick || input.stored != 0 || input.wall < f.clock.wall ||
	   input.wall < f.last.world.anchorWall {
		return {}, "independent or regressing clocks require the production workhost sampler"
	}
	sample := local.Run_Guard_Measurement{
		ordinal = u64(f.last.world.ordinal),
		wall_ms = {known = true, value = u64(input.wall / MS)},
		idle_ms = {known = true, value = u64((input.wall - f.last.world.anchorWall) / MS)},
	}
	record := local.Run_Record{session = owner.session, status = .Running, payload = PROGRESS}
	write: ^local.Run_Record
	db, at := string(f.database), instant(input.wall)
	switch input.op {
	case "nested":
		// The nested witness commits into the descendant while its root
		// workflow evidence supplies the single shared progress ordinal.
		if failure := local.run_child(db, owner, "prefix-child", owner.session, "w", at); failure != "" {
			return native_reply("", failure)
		}
		record.session = "prefix-child"
		write = &record
	case "progress": write = &record
	}
	got, failure, refusal := local.run_guard_checkpoint(db, owner, sample, at, record = write)
	if failure != "" {return native_reply("", failure, refusal)}
	if got.session != owner.session || got.attempt != owner.attempt || got.fence != owner.fence ||
	   got.progress.created != owner.created || got.progress.last_progress != instant(f.last.world.anchorWall) ||
	   got.progress.ordinal != sample.ordinal || got.measurement != sample || got.observed_at != at {
		return {}, "guard checkpoint returned a different owner, prefix or sample"
	}
	f.clock.wall, f.clock.tick = input.wall, input.tick
	f.clock.polled, f.clock.poll_wall, f.clock.poll_tick = true, input.wall, input.tick
	f.clock.wall_ms, f.clock.idle_ms = got.measurement.wall_ms, got.measurement.idle_ms
	if got.interrupt {
		f.checkpoint = got
		facts := tc.Acceptance_Input{task_id = owner.task, task = f.last.task}
		facts.live = {prior = owner.prior_usage, idle_ms = got.measurement.idle_ms,
			current = {tokens = {known = true}, proposals = {known = true}, wall_ms = got.measurement.wall_ms}}
		assessment := tc.assess_run(facts, .Live)
		if assessment.validity != .Valid || len(assessment.violations) == 0 {return {}, "unclassified interrupt"}
		f.captured_cause = "hard" if assessment.hard_limit else "idle"
		return {"Interrupted", ""}, ""
	}
	if write != nil {
		f.clock.anchor_tick = input.tick
		f.clock.idle_ms = {known = true}
	}
	if owner.policy.action == .Warn {
		warning, read_error := query(f, `SELECT CAST(EXISTS(SELECT 1 FROM work_evidence
			WHERE json_extract(payload_json,'$.code')='inactivity') AS TEXT)`)
		if read_error != "" {return {}, read_error}
		f.warned = warning == "1"
	}
	return {"Checked", ""}, ""
}
