#+build darwin
package reconcilestore

import tr ".."
import tc "../../taskcommand"

// The caller advances its ordinal only after a committed execution payload,
// across the root and all children. A lease renewal does not count as progress.
// The measurements are monotonic elapsed milliseconds for this job and ordinal.
Run_Guard_Measurement :: struct {
	ordinal: u64,
	wall_ms, idle_ms: tc.Count_Fact,
}

Run_Guard_Progress :: struct {
	ordinal: u64,
	created, last_progress: tr.Instant,
}

// A checkpoint returns this value by copy. Pass it back only after physically
// stopping the executor and marking the owner stopped. The writer matches
// progress and custody again and computes the terminal reason itself.
Run_Guard_Observation :: struct {
	progress: Run_Guard_Progress,
	measurement: Run_Guard_Measurement,
	attempt, session: string, // borrowed from the owner through settlement
	fence: i64,
	observed_at: tr.Instant,
	interrupt: bool,
	missing: bool,
}

@(private)
pin_run_policy_progress :: proc(db: ^Db, owner: Run_Owner, decision: string) -> bool {
	if decision == "" && !owner.policy.active {return true}
	buf: [tr.TIMESTAMP_BYTES]u8
	exact := tr.format_rfc3339(owner.created, .Auto, &buf)
	if exact == "" {return false}
	if owner.policy.active {
		run(db, `UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.createdAt',?2,'$.updatedAt',?2)
			WHERE session_id=?1 AND root_session_id=?1 AND parent_session_id IS NULL`, {owner.session, exact}, 1) or_return
	}
	return run(db, `UPDATE work_evidence SET payload_json=json_patch(payload_json,
		json_object('startDecisionId',NULLIF(?4,''),'policyProgress',CASE WHEN ?5=1
			THEN json_object('ordinal',0,'created',?6,'last',?6) END))
		WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.attemptId') IS ?3
		AND json_extract(payload_json,'$.kind') IS 'workflow'`,
		{owner.task, owner.session, owner.attempt, decision, i64(owner.policy.active), exact}, 1)
}

@(private)
advance_run_policy_progress :: proc(db: ^Db, owner: Run_Owner, now: tr.Instant) -> bool {
	buf: [tr.TIMESTAMP_BYTES]u8
	exact := tr.format_rfc3339(now, .Auto, &buf)
	if exact == "" {return false}
	progress := read_run_guard_progress(db, owner) or_return
	if tr.before(now, progress.last_progress) {return false}
	return run(db, `UPDATE work_evidence SET payload_json=json_set(payload_json,
			'$.policyProgress.ordinal',json_extract(payload_json,'$.policyProgress.ordinal')+1,
			'$.policyProgress.last',?4)
		WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.attemptId') IS ?3
		AND json_extract(payload_json,'$.kind') IS 'workflow'
		AND json_type(payload_json,'$.policyInterrupt') IS NULL
		AND json_type(payload_json,'$.policyProgress.ordinal') IS 'integer'
		AND json_extract(payload_json,'$.policyProgress.ordinal') BETWEEN 0 AND ?5`,
		{owner.task, owner.session, owner.attempt, exact, i64(tc.MAX_STEP_VISITS - 1)}, 1)
}

@(private)
read_run_guard_progress :: proc(db: ^Db, owner: Run_Owner) -> (out_result: Run_Guard_Progress, success: bool) {
	payload := one_text(db, `SELECT json_extract(payload_json,'$.policyProgress') FROM work_evidence
		WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.attemptId') IS ?3
		AND json_extract(payload_json,'$.kind') IS 'workflow'`, {owner.task, owner.session, owner.attempt}) or_return
	value := tc.json_parse(payload, db.allocator) or_return
	ordinal := tc.json_get(value, "ordinal") or_return
	if ordinal.kind != .Number {return {}, false}
	number := tc.version_of(ordinal.text) or_return
	if number > tc.MAX_STEP_VISITS {return {}, false}
	created := tc.json_string(value, "created") or_return
	last := tc.json_string(value, "last") or_return
	created_at := tr.parse_rfc3339(created) or_return
	last_at := tr.parse_rfc3339(last) or_return
	if tr.before(last_at, created_at) || created_at != owner.created {return {}, false}
	return {ordinal = number, created = created_at, last_progress = last_at}, true
}

@(private)
run_guard_unlatched :: proc(db: ^Db, owner: Run_Owner) -> bool {
	if owner.successor != nil {return true}
	stored := one_text(db, "SELECT payload_json FROM work_tasks WHERE id=?1", {owner.task}) or_return
	task := tc.json_parse(stored, db.allocator) or_return
	policy := tc.run_policy(task) or_return
	if policy != owner.policy {return false}
	if !policy.active {return true}
	allowed := one_integer(db, `SELECT json_type(payload_json,'$.policyInterrupt') IS NULL FROM work_evidence
		WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.attemptId') IS ?3
		AND json_extract(payload_json,'$.kind') IS 'workflow'`, {owner.task, owner.session, owner.attempt}) or_return
	return allowed == 1
}

// Keep the exact u64 measurements using SQLite signed integer bit patterns.
@(private = "file")
guard_interrupt_pin :: proc(db: ^Db, sample: Run_Guard_Measurement, at: tr.Instant) -> (string, bool) {
	buf: [tr.TIMESTAMP_BYTES]u8
	stamp := tr.format_rfc3339(at, .Auto, &buf)
	if stamp == "" || sample.ordinal > tc.MAX_STEP_VISITS {return "", false}
	return one_text(db, `SELECT json_object('at',?1,'ordinal',?2,
		'wallKnown',?3,'wallBits',?4,'idleKnown',?5,'idleBits',?6)`,
		{stamp, i64(sample.ordinal), i64(sample.wall_ms.known), i64(sample.wall_ms.value),
			i64(sample.idle_ms.known), i64(sample.idle_ms.value)})
}

@(private = "file")
pin_guard_interrupt :: proc(db: ^Db, owner: Run_Owner, sample: Run_Guard_Measurement, at: tr.Instant) -> bool {
	pin := guard_interrupt_pin(db, sample, at) or_return
	return run(db, `UPDATE work_evidence SET payload_json=json_set(payload_json,'$.policyInterrupt',json(?4))
		WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.attemptId') IS ?3
		AND json_extract(payload_json,'$.kind') IS 'workflow' AND json_type(payload_json,'$.policyInterrupt') IS NULL`,
		{owner.task, owner.session, owner.attempt, pin}, 1)
}

@(private)
merge_guard_clock :: proc(measured, persisted: tc.Count_Fact) -> tc.Count_Fact {
	return {known = measured.known && persisted.known, value = max(measured.value, persisted.value)}
}

@(private)
live_guard_facts :: proc(db: ^Db, owner: Run_Owner, task: tc.Json, progress: Run_Guard_Progress, sample: Run_Guard_Measurement,
                         now: tr.Instant, prior: tc.Policy_Usage) -> (out_result: tc.Policy_Assessment, success: bool) {
	policy := tc.run_policy(task) or_return
	if !policy.active || policy != owner.policy || sample.ordinal != progress.ordinal {return {}, false}
	input := tc.Acceptance_Input{task_id = owner.task, task = task}
	input.live = {
		prior = prior,
		current = {
			tokens = {known = true}, // the admitted in-process operations have no provider
			wall_ms = merge_guard_clock(sample.wall_ms, elapsed_ms(now, progress.created)),
			proposals = {known = true},
		},
		idle_ms = merge_guard_clock(sample.idle_ms, elapsed_ms(now, progress.last_progress)),
	}
	if policy.max_proposals.enabled {
		decisions := tc.Acceptance_Input{task_id = owner.task, task = task, prior_count = {known = true}}
		policy_decisions(db, owner.task, owner.session, &decisions) or_return
		counted := tc.assess_run(decisions, .Candidate, db.allocator)
		if counted.validity != .Valid {return {}, false}
		input.live.current.proposals = counted.prior.proposals
	}
	return tc.assess_run(input, .Live, db.allocator), true
}

// Check after confirmed delivery for every guarded boundary. This call can
// retain a warning or open a zero-execution Running root for a queue-time
// interruption. With record supplied, an allowed ordinary progress record is
// committed in the same transaction as the checkpoint. The returned ordinal
// is the one assessed, before this optional record advanced it.
run_guard_checkpoint :: proc(database: string, owner: Run_Owner, sample: Run_Guard_Measurement,
                             fallback_now: tr.Instant, allocator := context.allocator, record: ^Run_Record = nil) -> (Run_Guard_Observation, string, tc.Run_Refusal) {
	if owner.successor != nil || !owner.policy.active {return {}, POLICY_EVIDENCE_UNVERIFIED, .None}
	w := Writer{db = {allocator = allocator}}
	observation, failure, refusal := guard_checkpoint_in_tx(&w, database, owner, sample, fallback_now, record)
	if !writer_end_checked(&w) {return {}, "task guard checkpoint could not be confirmed", .None}
	return observation, failure, refusal
}

@(private = "file")
guard_checkpoint_in_tx :: proc(w: ^Writer, database: string, owner: Run_Owner, sample: Run_Guard_Measurement,
                               fallback_now: tr.Instant, record: ^Run_Record) -> (Run_Guard_Observation, string, tc.Run_Refusal) {
	if failure := writer_begin(w, database); failure != "" {return {}, failure, .None}
	db := &w.db
	now := run_clock(owner.clock, fallback_now)
	seen, checked := observe_owner(db, owner, now)
	if !checked {return {}, db_message(db), .None}
	stop := tc.lease_stop(seen.lease) if seen.running else tc.Run_Refusal.Lease_Lost
	if stop != .None {return {}, tc.run_refusal_message(stop), stop}
	if !match_run_registration(db, w.located, owner, "delivered") {
		return {}, REGISTRATION_UNVERIFIED, .None
	}
	progress, read := read_run_guard_progress(db, owner)
	task, parsed := tc.json_parse(seen.row.payload, db.allocator)
	if !read || !parsed || !run_guard_unlatched(db, owner) {return {}, POLICY_EVIDENCE_UNVERIFIED, .None}
	assessment, assessed := live_guard_facts(db, owner, task, progress, sample, now, owner.prior_usage)
	if !assessed || assessment.validity != .Valid {return {}, POLICY_EVIDENCE_UNVERIFIED, .None}
	facts := tc.Settle_Facts{running = seen.running, lease = seen.lease, status = .Running, version = seen.row.version, fence = seen.row.fence}
	decision := tc.settle_live_guard(facts, assessment)
	if refusal := decision.settlement.refusal; refusal != .None && refusal != .Not_Terminal {
		return {}, tc.run_refusal_message(refusal), refusal
	}
	interrupt := decision.settlement.refusal == .None && decision.failure_kind != ""
	if interrupt {
		session, verified := load_session(db, owner.session)
		if !verified || session.root != owner.session {return {}, SESSION_UNVERIFIED, .None}
		if session.status == "created" && progress.ordinal == 0 && len(session.payloads) == 0 {
			if failure := record_in_tx(db, owner, {session = owner.session, status = .Running}, now); failure != "" {
				return {}, failure, .None
			}
		} else if session.status != "running" {
			return {}, SESSION_UNVERIFIED, .None
		}
		if !pin_guard_interrupt(db, owner, sample, now) {return {}, db_message(db), .None}
	} else if assessment.policy.action == .Warn && len(assessment.violations) != 0 {
		if !write_guard_assessment(db, owner, assessment, progress.ordinal, stamp_of(db, now), false, true) {
			return {}, db_message(db), .None
		}
	}
	if !interrupt && record != nil {
		if record.session == owner.session && (record.status == .Completed || record.status == .Failed) {
			return {}, "root result requires settlement", .None
		}
		if failure := record_in_tx(db, owner, record^, now); failure != "" {return {}, failure, .None}
	}
	lease, readable := lease_facts(db, owner, run_clock(owner.clock, now))
	if !readable {return {}, db_message(db), .None}
	if fresh_stop := tc.lease_stop(lease); fresh_stop != .None {return {}, tc.run_refusal_message(fresh_stop), fresh_stop}
	if failure := writer_commit(w); failure != "" {return {}, failure, .None}
	return {progress = progress, measurement = sample, attempt = owner.attempt, session = owner.session,
		fence = owner.fence, observed_at = now, interrupt = interrupt, missing = len(assessment.missing) != 0}, "", .None
}

@(private)
revalidate_live_guard :: proc(db: ^Db, owner: Run_Owner, row: Task_Row, observation: Run_Guard_Observation,
                              now: tr.Instant, unwind_sample: ^Run_Guard_Measurement) -> (out_result: tc.Policy_Assessment, success: bool) {
	if !observation.interrupt || observation.session != owner.session || observation.attempt != owner.attempt ||
	   observation.fence != owner.fence || tr.before(now, observation.observed_at) {return {}, false}
	progress := read_run_guard_progress(db, owner) or_return
	if observation.progress != progress || tr.before(observation.observed_at, progress.last_progress) {return {}, false}
	pin := guard_interrupt_pin(db, observation.measurement, observation.observed_at) or_return
	matched := one_integer(db, `SELECT json_extract(payload_json,'$.policyInterrupt') IS ?4 FROM work_evidence
		WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.attemptId') IS ?3
		AND json_extract(payload_json,'$.kind') IS 'workflow'`, {owner.task, owner.session, owner.attempt, pin}) or_return
	if matched != 1 || !verify_guard_prefix(db, owner, progress.ordinal, MAX_DESCENDANTS + 1) {return {}, false}
	task := tc.json_parse(row.payload, db.allocator) or_return
	attempt, found := latest_attempt(db, owner.task) or_return
	if !found || attempt.id != owner.attempt || attempt.session != owner.session ||
	   attempt.generation != owner.generation {return {}, false}
	_ = policy_attempt(db, owner.task, attempt) or_return
	input := task_policy_facts(db, owner.task, task, owner.session, {}, .Live) or_return
	if owner.policy.max_proposals.enabled {
		policy_decisions(db, owner.task, owner.session, &input, exclude = true) or_return
	}
	candidate := tc.assess_run(input, .Candidate, db.allocator)
	if candidate.validity != .Valid {return {}, false}
	prior := candidate.prior
	// Verify the same observation could interrupt at its captured time before
	// permitting a harder cause reached during unwind to take precedence.
	first := live_guard_facts(db, owner, task, progress, observation.measurement, observation.observed_at, prior) or_return
	if first.validity != .Valid || (!first.hard_limit && len(first.violations) == 0) {return {}, false}
	if !first.hard_limit && first.policy.action == .Warn {return {}, false}
	sample, matched_unwind := guard_unwind_measurement(observation, unwind_sample)
	if !matched_unwind {return {}, false}
	current := live_guard_facts(db, owner, task, progress, sample, now, prior) or_return
	return current, current.validity == .Valid
}

@(private)
guard_unwind_measurement :: proc(observation: Run_Guard_Observation, unwind: ^Run_Guard_Measurement) -> (Run_Guard_Measurement, bool) {
	sample := observation.measurement
	if unwind != nil {
		if unwind.ordinal != sample.ordinal {return {}, false}
		sample.wall_ms = merge_guard_clock(sample.wall_ms, unwind.wall_ms)
		sample.idle_ms = merge_guard_clock(sample.idle_ms, unwind.idle_ms)
	}
	return sample, true
}

@(private)
pin_guard_wall_usage :: proc(db: ^Db, owner: Run_Owner, elapsed: tc.Count_Fact) -> bool {
	return run(db, `UPDATE work_evidence SET payload_json=json_set(payload_json,
			'$.policyWallUsage',json_array(?4,printf('%llu',?5)))
		WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.attemptId') IS ?3
		AND json_extract(payload_json,'$.kind') IS 'workflow'
		AND json_type(payload_json,'$.policyWallUsage') IS NULL`,
		{owner.task, owner.session, owner.attempt, i64(elapsed.known), i64(elapsed.value)}, 1)
}

@(private)
stored_guard_wall_usage :: proc(db: ^Db, task, session, attempt: string, facts: ^tc.Session_Facts) -> bool {
	rows := text_rows(db, `SELECT json_extract(payload_json,'$.policyWallUsage') FROM work_evidence
		WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.kind') IS 'workflow'
		AND json_extract(payload_json,'$.attemptId') IS ?3
		AND json_type(payload_json,'$.policyWallUsage') IS NOT NULL`, {task, session, attempt}, 1) or_return
	if len(rows) == 0 {return true}
	value := tc.json_parse(rows[0], db.allocator) or_return
	if value.kind != .Array || len(value.items) != 2 {return false}
	known := tc.counter_of(value.items[0]) or_return
	if value.items[1].kind != .String || known > 1 {return false}
	elapsed := tc.version_of(value.items[1].text) or_return
	facts.timed, facts.duration_ms = known == 1, elapsed
	return true
}

@(private)
verify_guard_prefix :: proc(db: ^Db, owner: Run_Owner, expected: u64, session_limit := tc.MAX_STEP_VISITS + 1) -> bool {
	sessions := text_rows(db, "SELECT session_id FROM workflow_runtime_snapshots WHERE root_session_id=?1 ORDER BY session_id",
		{owner.session}, session_limit) or_return
	if len(sessions) == 0 {return false}
	root_found := false
	total: u64
	for id in sessions {
		session := load_session(db, id, int(expected - total)) or_return
		if session.root != owner.session {return false}
		total += u64(len(session.payloads))
		if id == owner.session {
			bound := one_integer(db, `SELECT parent_session_id IS NULL AND json_extract(header_json,'$.parentSessionId') IS NULL
				FROM workflow_runtime_snapshots WHERE session_id=?1`, {id}) or_return
			root_found = bound == 1
		}
	}
	return root_found && total == expected
}
