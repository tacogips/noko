#+test
#+build darwin
package workhost

import "core:fmt"
import "core:mem/virtual"
import "core:sync"
import "core:testing"
import "core:time"
import tc "../taskcommand"
import tr "../taskreconcile"
import trl "../taskreconcile/local"

TEST_EPOCH :: i64(1_800_000_000_000_000_000)
TEST_WAIT :: 5 * time.Second
fixture_clock_lock: sync.Mutex
fixture_ms: i64

fixture_wall :: proc() -> tr.Instant {
	return tr.from_unix_nanos(TEST_EPOCH + sync.atomic_load(&fixture_ms) * i64(time.Millisecond))
}

fixture_tick :: proc() -> time.Tick {
	return time.tick_add({}, time.Duration(sync.atomic_load(&fixture_ms)) * time.Millisecond)
}

Guard_Barrier :: struct {
	mutex: sync.Mutex,
	changed: sync.Cond,
	entries, outputs, hold_entry, hold_output: int,
	second_entry_ms, stopped_ms: i64,
	hold_stopped, held, released, expired: bool,
}

fixture_hold :: proc(barrier: ^Guard_Barrier) {
	barrier.held = true
	sync.cond_broadcast(&barrier.changed)
	since := time.tick_now()
	for !barrier.released {
		remaining := TEST_WAIT - time.tick_since(since)
		if remaining <= 0 {
			barrier.expired = true
			return
		}
		_ = sync.cond_wait_with_timeout(&barrier.changed, &barrier.mutex, remaining)
	}
}

fixture_entry :: proc(data: rawptr, value: Task_Run_Entry) {
	barrier := cast(^Guard_Barrier)data
	sync.mutex_lock(&barrier.mutex)
	defer sync.mutex_unlock(&barrier.mutex)
	barrier.entries += 1
	if barrier.entries == 2 && barrier.second_entry_ms != 0 {sync.atomic_store(&fixture_ms, barrier.second_entry_ms)}
	if barrier.entries == barrier.hold_entry {fixture_hold(barrier)}
}

fixture_notify :: proc(data: rawptr, task, boundary: string) {
	if boundary != "result-ready" && boundary != "executor-stopped" {return}
	barrier := cast(^Guard_Barrier)data
	sync.mutex_lock(&barrier.mutex)
	defer sync.mutex_unlock(&barrier.mutex)
	if boundary == "executor-stopped" {
		if barrier.stopped_ms != 0 {sync.atomic_store(&fixture_ms, barrier.stopped_ms)}
		if barrier.hold_stopped {fixture_hold(barrier)}
	} else {
		barrier.outputs += 1
		if barrier.outputs == barrier.hold_output {fixture_hold(barrier)}
	}
}

fixture_await :: proc(barrier: ^Guard_Barrier) -> bool {
	sync.mutex_lock(&barrier.mutex)
	defer sync.mutex_unlock(&barrier.mutex)
	since := time.tick_now()
	for !barrier.held {
		remaining := TEST_WAIT - time.tick_since(since)
		if remaining <= 0 {return false}
		_ = sync.cond_wait_with_timeout(&barrier.changed, &barrier.mutex, remaining)
	}
	return !barrier.expired
}

fixture_release :: proc(barrier: ^Guard_Barrier) {
	sync.mutex_lock(&barrier.mutex)
	barrier.released = true
	sync.cond_broadcast(&barrier.changed)
	sync.mutex_unlock(&barrier.mutex)
}

fixture_result :: proc(t: ^testing.T, database: string, result: Task_Run_Result, status: tc.Session_Status,
                      failure, task_state: string, executions, violations, stops: i64) {
	testing.expect(t, result.confirmed, fmt.tprintf("%s %s", result.message, result.diagnostic))
	testing.expect_value(t, result.message, "")
	testing.expect_value(t, result.diagnostic, "")
	testing.expect_value(t, result.receipt.status, status)
	testing.expect_value(t, result.receipt.task_state, task_state)
	testing.expect_value(t, result.receipt.failure, failure)
	testing.expect_value(t, result.receipt.handover, "")
	testing.expect_value(t, result.code, 1 if status == .Failed else 0)
	testing.expect_value(t, result.receipt.task, "task-1")
	testing.expect(t, result.receipt.attempt != "" && result.receipt.session != "")

	for _ in 0 ..< 2 {
		stored, reason, read := trl.run_session_state(database, result.receipt.session)
		testing.expect_value(t, read, "")
		testing.expect_value(t, stored, status)
		testing.expect_value(t, reason, failure)
		testing.expect_value(t, fixture_read(t, database, "SELECT count(*) FROM workflow_runtime_executions"), executions)
		testing.expect_value(t, fixture_read(t, database, "SELECT count(*) FROM work_attempts"), 1)
		testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM work_attempts a
			JOIN work_tasks t ON t.id=a.task_id WHERE t.version=3 AND t.fence=2 AND a.superseded_by_fence=2
				AND a.state='reconciled' AND a.launch_phase='settled' AND json_extract(a.payload_json,'$.launch.phase')='settled'`), 1)
		testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM work_attempts a
			JOIN workflow_runtime_snapshots s ON s.session_id=a.session_id WHERE
				json_extract(a.payload_json,'$.outcome.sessionStatus') IS json_extract(s.header_json,'$.status')
				AND json_extract(a.payload_json,'$.outcome.failureKind') IS json_extract(s.header_json,'$.failureKind')`), 1)
		testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM workflow_runtime_snapshots
			WHERE json_extract(header_json,'$.status')='running'`), 0)
		testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM work_leases l
			JOIN workflow_session_claims c ON c.session_id=l.session_id
			WHERE l.state='released' AND l.credential_digest IS NULL AND c.phase='released'`), 1)
		testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM work_evidence
			WHERE json_extract(payload_json,'$.kind')='sessionOutcome'`), 1)
		testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM work_evidence
			WHERE json_extract(payload_json,'$.kind')='guardViolation'`), violations)
		testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM work_evidence
			WHERE json_extract(payload_json,'$.kind')='ownerLoss'`), 0)
		testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM work_decisions
			WHERE json_extract(payload_json,'$.producer')='system'
				AND json_extract(payload_json,'$.kind.kind')='stop'
				AND json_extract(payload_json,'$.kind.violation')='terminal guard violation'
				AND json_array_length(payload_json,'$.caused_by')>0`), stops)
		testing.expect_value(t, fixture_read(t, database, "SELECT count(*) FROM work_decision_applications"), 0)
		testing.expect_value(t, fixture_read(t, database, "SELECT count(*) FROM work_pending_reservations"), 0)
	}
}

Guard_Case :: struct {
	action, limits, workflow: string,
	escalation: bool,
	hold_entry, hold_output: int,
	at_ms: i64,
	status: tc.Session_Status,
	failure, task_state: string,
	entries: int,
	executions, violations, stops: i64,
}

WALL_LIMIT :: `"budget":{"maxWallClockMs":50,"maxTotalTokens":100}`
IDLE_LIMIT :: `"inactivity":{"stallTimeoutMs":50,"monitorIntervalMs":10,"heartbeatBackends":["local"]}`

fixture_guard_case :: proc(t: ^testing.T, which: Guard_Case, stopped_ms: i64 = 0, tick := fixture_tick, wall := fixture_wall) {
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	context.allocator = virtual.arena_allocator(&storage)
	database, directory := fixture_db(t)
	defer fixture_cleanup(t, directory)
	if database == "" {return}
	guard := fmt.tprintf(`{{"onViolation":"%s","lease":{{"ttlMs":60000,"heartbeatMs":1000}},%s}}`, which.action, which.limits)
	if !fixture_task(t, database, guard, which.workflow, which.escalation) {return}
	sync.atomic_store(&fixture_ms, 0)
	host: Task_Run_Host
	barrier := Guard_Barrier{hold_entry = which.hold_entry, hold_output = which.hold_output,
		second_entry_ms = 49, stopped_ms = stopped_ms}
	observer := Task_Run_Observer{data = &barrier, entry = fixture_entry, notify = fixture_notify}
	if !testing.expect(t, task_run_host_start(&host, .Foreground, observer, clock = {wall, tick})) {return}
	defer task_run_host_join(&host)
	job := fixture_submit(t, &host, database)
	if job == nil {return}

	held := fixture_await(&barrier)
	if held {
		// The observer blocks before any payload for this step can commit.
		sync.atomic_store(&fixture_ms, which.at_ms)
	}
	fixture_release(&barrier)
	result := task_run_job_wait(&host, job)
	defer task_run_job_destroy(job, context.allocator)
	task_run_host_join(&host)
	testing.expect(t, held, fmt.tprintf("%s %s", result.message, result.diagnostic))
	testing.expect_value(t, barrier.entries, which.entries)
	testing.expect(t, !barrier.expired)
	fixture_result(t, database, result, which.status, which.failure, which.task_state, which.executions, which.violations, which.stops)

	if which.limits == WALL_LIMIT {
		testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM workflow_runtime_payloads
			WHERE json_type(CAST(payload AS TEXT),'$.tokens')='integer' AND json_extract(CAST(payload AS TEXT),'$.tokens')=0`), which.executions)
	}
	if which.task_state == "needsDecision" && which.status == .Completed {
		refused := trl.decide_task(database, {task = "task-1", principal = "fixture", decision_id = "fixture-accept",
			expected = 3, choice = .Accept}, fixture_wall(), allocator = context.allocator)
		testing.expect_value(t, refused, tc.refusal_message(.Completion_Unmet))
		testing.expect_value(t, fixture_read(t, database, "SELECT version FROM work_tasks"), 3)
		testing.expect_value(t, fixture_read(t, database, "SELECT count(*) FROM work_decision_applications"), 0)
	}
}

@(test)
live_wall_budget_rejects_late_output_and_unwinds_nested_calls :: proc(t: ^testing.T) {
	sync.mutex_lock(&fixture_clock_lock)
	defer sync.mutex_unlock(&fixture_clock_lock)
	for which in ([?]Guard_Case{
		{"fail", WALL_LIMIT, "chain", true, 0, 2, 49, .Completed, "", "succeeded", 2, 2, 0, 0},
		{"fail", WALL_LIMIT, "chain", true, 0, 2, 50, .Failed, "budgetExceeded", "failed", 2, 1, 1, 1},
		{"warn", WALL_LIMIT, "chain", false, 2, 0, 50, .Failed, "budgetExceeded", "failed", 2, 1, 1, 1},
		{"askDirector", WALL_LIMIT, "caller", true, 0, 3, 50, .Failed, "budgetExceeded", "failed", 3, 2, 1, 1},
	}) {
		fixture_guard_case(t, which)
	}
}

@(test)
live_inactivity_keeps_warn_evidence_and_uses_action_for_disposition :: proc(t: ^testing.T) {
	sync.mutex_lock(&fixture_clock_lock)
	defer sync.mutex_unlock(&fixture_clock_lock)
	for escalation in ([?]bool{false, true}) {
		fixture_guard_case(t, {"fail", IDLE_LIMIT, "chain", escalation, 0, 2, 50, .Failed, "stalled", "failed", 2, 1, 1, 1})
		fixture_guard_case(t, {"askDirector", IDLE_LIMIT, "chain", escalation, 0, 2, 50, .Failed, "stalled", "needsDecision", 2, 1, 1, 0})
	}
	fixture_guard_case(t, {"askDirector", IDLE_LIMIT + `,"budget":{"maxWallClockMs":75}`,
		"chain", false, 0, 2, 50, .Failed, "budgetExceeded", "failed", 2, 1, 2, 1}, stopped_ms = 75)
	fixture_guard_case(t, {"warn", IDLE_LIMIT, "chain", false, 0, 2, 50, .Completed, "", "needsDecision", 2, 2, 1, 0})
	fixture_guard_case(t, {"fail", `"inactivity":{"stallTimeoutMs":50,"monitorIntervalMs":10,"heartbeatBackends":["codex"]}`,
		"chain", true, 0, 2, 50, .Completed, "", "succeeded", 2, 2, 0, 0})
}

@(test)
dequeued_wall_budget_settles_without_an_entry :: proc(t: ^testing.T) {
	sync.mutex_lock(&fixture_clock_lock)
	defer sync.mutex_unlock(&fixture_clock_lock)
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	context.allocator = virtual.arena_allocator(&storage)
	first, first_dir := fixture_db(t)
	defer fixture_cleanup(t, first_dir)
	second, second_dir := fixture_db(t)
	defer fixture_cleanup(t, second_dir)
	if first == "" || second == "" {return}
	if !fixture_task(t, first, `{"onViolation":"fail"}`, "chain", false) ||
	   !fixture_task(t, second, `{"onViolation":"fail","budget":{"maxWallClockMs":50}}`, "chain", true) {return}
	sync.atomic_store(&fixture_ms, 0)
	host: Task_Run_Host
	barrier := Guard_Barrier{hold_entry = 1}
	observer := Task_Run_Observer{data = &barrier, entry = fixture_entry, notify = fixture_notify}
	if !testing.expect(t, task_run_host_start(&host, .Composed, observer, clock = {fixture_wall, fixture_tick})) {return}
	defer task_run_host_join(&host)
	blocker := fixture_submit(t, &host, first)
	if blocker == nil {return}
	held := fixture_await(&barrier)
	queued := fixture_submit(t, &host, second)
	sync.atomic_store(&fixture_ms, 50)
	fixture_release(&barrier)
	blocker_result := task_run_job_wait(&host, blocker)
	defer task_run_job_destroy(blocker, context.allocator)
	testing.expect(t, held)
	testing.expect_value(t, blocker_result.code, 0)
	if queued == nil {
		task_run_host_join(&host)
		return
	}
	result := task_run_job_wait(&host, queued)
	defer task_run_job_destroy(queued, context.allocator)
	task_run_host_join(&host)
	testing.expect_value(t, barrier.entries, 2) // blocker only
	testing.expect(t, !barrier.expired)
	fixture_result(t, second, result, .Failed, "budgetExceeded", "failed", 0, 1, 1)
}


@(test)
writer_cancellation_and_lease_loss_win_over_live_guard :: proc(t: ^testing.T) {
	sync.mutex_lock(&fixture_clock_lock)
	defer sync.mutex_unlock(&fixture_clock_lock)
	allocator := context.allocator
	for cancel in ([?]bool{true, false}) {
		storage: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
		defer virtual.arena_destroy(&storage)
		context.allocator = virtual.arena_allocator(&storage)
		defer context.allocator = allocator
		database, directory := fixture_db(t)
		defer fixture_cleanup(t, directory)
		if database == "" || !fixture_task(t, database, `{"onViolation":"fail","lease":{"ttlMs":60000,"heartbeatMs":1000},"budget":{"maxWallClockMs":50}}`, "chain", true) {return}
		sync.atomic_store(&fixture_ms, 0)
		host: Task_Run_Host
		barrier := Guard_Barrier{hold_output = 2}
		observer := Task_Run_Observer{data = &barrier, entry = fixture_entry, notify = fixture_notify}
		if !testing.expect(t, task_run_host_start(&host, .Foreground, observer, clock = {fixture_wall, fixture_tick})) {return}
		defer task_run_host_join(&host)
		job := fixture_submit(t, &host, database)
		if job == nil {return}
		held := fixture_await(&barrier)
		if held && cancel {
			refused := trl.decide_task(database, {task = "task-1", principal = "fixture",
				expected = 2, choice = .Cancel}, fixture_wall())
			testing.expect_value(t, refused, "")
		}
		sync.atomic_store(&fixture_ms, 50 if cancel else 60_001)
		fixture_release(&barrier)
		result := task_run_job_wait(&host, job)
		defer task_run_job_destroy(job, context.allocator)
		task_run_host_join(&host)
		testing.expect(t, held)
		testing.expect_value(t, result.message, "task run cancelled" if cancel else "task lease lost")
		testing.expect_value(t, result.code, 1)
		testing.expect_value(t, result.receipt, trl.Run_Receipt{})
		testing.expect_value(t, fixture_read(t, database, "SELECT count(*) FROM workflow_runtime_executions"), 1)
		testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM work_evidence
			WHERE json_extract(payload_json,'$.kind') IN ('guardViolation','ownerLoss')`), 0)
		testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM work_decisions
			WHERE json_extract(payload_json,'$.kind.kind')='stop'`), 0)
	}
}

@(test)
wall_exhaustion_after_executor_stop_keeps_completed_receipt :: proc(t: ^testing.T) {
	sync.mutex_lock(&fixture_clock_lock)
	defer sync.mutex_unlock(&fixture_clock_lock)
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	context.allocator = virtual.arena_allocator(&storage)
	database, directory := fixture_db(t)
	defer fixture_cleanup(t, directory)
	if database == "" || !fixture_task(t, database, `{"onViolation":"warn","budget":{"maxWallClockMs":50}}`, "chain", false) {return}
	sync.atomic_store(&fixture_ms, 0)
	host: Task_Run_Host
	barrier := Guard_Barrier{hold_stopped = true}
	observer := Task_Run_Observer{data = &barrier, entry = fixture_entry, notify = fixture_notify}
	if !testing.expect(t, task_run_host_start(&host, .Foreground, observer, clock = {fixture_wall, fixture_tick})) {return}
	defer task_run_host_join(&host)
	job := fixture_submit(t, &host, database)
	if job == nil {return}
	held := fixture_await(&barrier)
	sync.atomic_store(&fixture_ms, 50)
	fixture_release(&barrier)
	result := task_run_job_wait(&host, job)
	defer task_run_job_destroy(job, context.allocator)
	task_run_host_join(&host)
	testing.expect(t, held)
	fixture_result(t, database, result, .Completed, "", "failed", 2, 1, 1)
}

fixture_regressing_tick :: proc() -> time.Tick {
	if sync.atomic_load(&fixture_ms) >= 50 {return {}}
	return fixture_tick()
}

@(test)
regressed_clock_cannot_clear_a_completed_guarded_report :: proc(t: ^testing.T) {
	sync.mutex_lock(&fixture_clock_lock)
	defer sync.mutex_unlock(&fixture_clock_lock)
	fixture_guard_case(t, {"warn", IDLE_LIMIT + `,"budget":{"maxWallClockMs":100}`,
		"chain", false, 0, 2, 49, .Completed, "", "needsDecision", 2, 2, 0, 0},
		stopped_ms = 50, tick = fixture_regressing_tick)
}

fixture_constant_wall :: proc() -> tr.Instant {
	return tr.from_unix_nanos(TEST_EPOCH)
}

@(test)
monotonic_wall_budget_binds_at_report_when_wall_clock_does_not_advance :: proc(t: ^testing.T) {
	sync.mutex_lock(&fixture_clock_lock)
	defer sync.mutex_unlock(&fixture_clock_lock)
	fixture_guard_case(t, {"warn", WALL_LIMIT, "chain", false, 0, 2, 49,
		.Completed, "", "failed", 2, 2, 1, 1}, stopped_ms = 50, wall = fixture_constant_wall)
}

@(test)
writer_counts_a_live_proposal_before_accepting_the_pending_result :: proc(t: ^testing.T) {
	sync.mutex_lock(&fixture_clock_lock)
	defer sync.mutex_unlock(&fixture_clock_lock)
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	context.allocator = virtual.arena_allocator(&storage)
	database, directory := fixture_db(t)
	defer fixture_cleanup(t, directory)
	if database == "" || !fixture_task(t, database, `{"onViolation":"warn","budget":{"maxProposals":1}}`, "chain", false) {return}
	sync.atomic_store(&fixture_ms, 0)
	host: Task_Run_Host
	barrier := Guard_Barrier{hold_output = 2}
	observer := Task_Run_Observer{data = &barrier, entry = fixture_entry, notify = fixture_notify}
	if !testing.expect(t, task_run_host_start(&host, .Foreground, observer, clock = {fixture_wall, fixture_tick})) {return}
	defer task_run_host_join(&host)
	job := fixture_submit(t, &host, database)
	if job == nil {return}
	held := fixture_await(&barrier)
	if held {
		handle := fixture_open(t, database, 2)
		if handle != nil {
			_, inserted := fixture_exec(handle, `INSERT INTO work_decisions(id,task_id,session_id,payload_json)
				SELECT 'proposal',task_id,session_id,json_object('id','proposal','task_id',task_id,'attempt_id',attempt_id,
					'producer','human','kind',json_object('kind','proposeWorkflowChange','proposal',json('{}')),
					'reason','fixture','caused_by',json('[]'),'created_at','2027-01-15T08:00:00Z')
				FROM work_attempts`)
			testing.expect(t, inserted)
			testing.expect_value(t, fixture_close_sqlite(handle), i32(0))
		}
	}
	fixture_release(&barrier)
	result := task_run_job_wait(&host, job)
	defer task_run_job_destroy(job, context.allocator)
	task_run_host_join(&host)
	testing.expect(t, held)
	testing.expect_value(t, barrier.entries, 2)
	fixture_result(t, database, result, .Failed, "budgetExceeded", "failed", 1, 1, 1)
	testing.expect_value(t, fixture_read(t, database, `SELECT count(*) FROM work_evidence
		WHERE json_extract(payload_json,'$.code')='proposalBudget'
		AND json_extract(payload_json,'$.progressOrdinal')=1`), 1)
}
