#+test
#+build darwin
package workhost

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:sync"
import "core:testing"
import "core:time"
import tc "../taskcommand"
import tr "../taskreconcile"
import trl "../taskreconcile/local"

@(private = "file")
TASKPROOF_WORKFLOW :: `INSERT INTO workflows VALUES('custody',
	'{"id":"custody","nodes":[
	{"id":"prefix","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"value":7}}},
	{"id":"ask","kind":"plugin","pluginId":"noko/handover-request","version":"1",
	 "config":{"reason":"userInputRequired","resumeStepId":"next","question":{"id":"q","text":"continue?"}}},
	{"id":"next","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"effect":"{{value}}"}}}],
	"steps":[{"id":"prefix","nodeId":"prefix","transitions":[{"toStepId":"ask"}]},
	{"id":"ask","nodeId":"ask","transitions":[{"toStepId":"next"}]},{"id":"next","nodeId":"next"}]}',
	'{}','digest-custody','user',NULL,1,1)`

@(private = "file")
taskproof_register_workflow :: proc(t: ^testing.T, database: string) -> bool {
	db := fixture_open(t, database, 6)
	if db == nil {return false}
	defer testing.expect_value(t, fixture_close_sqlite(db), i32(0))
	_, inserted := fixture_exec(db, TASKPROOF_WORKFLOW)
	return testing.expect(t, inserted, "register the offline suspension workflow")
}

@(private = "file")
taskproof_signed_suspension :: proc(t: ^testing.T, database: string) -> (trl.Run_Receipt, bool) {
	host: Task_Run_Host
	if !testing.expect(t, task_run_host_start(&host, .Foreground)) {return {}, false}
	defer task_run_host_join(&host)
	job := fixture_submit(t, &host, database)
	if job == nil {return {}, false}
	defer task_run_job_destroy(job, context.allocator)
	result := task_run_job_wait(&host, job)
	task_run_host_join(&host)
	receipt := result.receipt
	valid := testing.expect(t, result.confirmed && result.code == tc.EXIT_SUSPENDED,
		fmt.tprintf("%s %s", result.message, result.diagnostic)) &&
		testing.expect(t, receipt.status == .Suspended && receipt.task_state == "waiting" &&
			receipt.session != "" && receipt.handover != "")
	return receipt, valid
}

@(test)
taskproof_expired_slot_consumed :: proc(t: ^testing.T) {
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	context.allocator = arena
	database, directory := fixture_db(t)
	defer fixture_cleanup(t, directory)
	if database == "" {return}
	if !fixture_task(t, database, `{"onViolation":"fail","lease":{"ttlMs":60000,"heartbeatMs":1000}}`,
		"custody", false) || !taskproof_register_workflow(t, database) {return}
	receipt, signed := taskproof_signed_suspension(t, database)
	if !signed {return}
	answer := trl.answer_task(database, {
		task = receipt.task, question = "q", value = "{}", principal = "fixture",
		unique = "taskproof", question_given = true, source = .Json,
	}, task_run_now(), arena)
	if !testing.expect_value(t, answer, "") {return}

	request := Task_Run_Successor_Request{database, receipt.task, receipt.session, receipt.handover}
	source, failure := trl.run_successor_source(database, request.task, request.source, request.handover, arena)
	if !testing.expect_value(t, failure, "") {return}
	store, pinned := trl.work_store_identity(database, arena)
	if !testing.expect(t, pinned && store != {}) {return}

	// On the same observer connection, data_version changes if another connection commits.
	observer := fixture_open(t, database, 1)
	if observer == nil {return}
	defer testing.expect_value(t, fixture_close_sqlite(observer), i32(0))
	baseline, read := fixture_exec(observer, "PRAGMA data_version", query = true)
	if !testing.expect(t, read) {return}

	// Both reservations stay private and unpublished. No worker owns this host.
	host := Task_Run_Host{
		mode = .Composed,
		decider = {issuer = "taskproof-fixture", decide = proc(_: rawptr, _: trl.Run_Successor_Proposal,
			commitment: [32]u8) -> Task_Run_Successor_Decision {return {true, commitment}}},
	}
	copy(host.instance[:], "0123456789abcdef0123456789abcdef")
	defer task_run_host_close(&host)

	for expire in ([?]bool{true, false}) {
		ticket, reserved := tc.custody_reserve(&host.custody)
		if !testing.expect(t, reserved) {return}
		job := Task_Run_Job{admission = {store = store, version = source.version, fence = source.fence,
			gate = {enter = proc(_: rawptr) -> bool {return true}}}}
		approval := &host.slots[ticket.slot].approval
		defer {
			task_run_successor_wipe(approval)
			mem.zero_explicit(&job.credential, len(job.credential))
			mem.zero_explicit(&job.launch_token, len(job.launch_token))
			testing.expect(t, tc.custody_finish_admission(&host.custody, ticket, .Rolled_Back))
		}
		prepared := task_run_prepare_successor(&host, request, ticket, &job, arena)
		if !testing.expect_value(t, prepared, "") {return}
		proposal, grant := job.commitment, job.grant
		if !testing.expect(t, task_run_admission_live(&job) && !host.closing &&
			tc.custody_can_commit(&host.custody, ticket)) ||
		   !testing.expect(t, job.approval_window > 0 && !task_run_successor_expired(&job)) ||
		   !testing.expect(t, approval.job == &job && approval.expected == grant && grant != {} &&
			job.launch_token != {} && proposal == trl.run_successor_commitment(&job.proposal)) {return}

		gate := Task_Run_Commit{host = &host, ticket = ticket, job = &job}
		defer if gate.held {sync.mutex_unlock(&host.admission)}
		started := job.approval_started
		if expire {
			job.approval_started = time.tick_add(started, -job.approval_window)
			if !testing.expect(t, time.tick_since(job.approval_started) >= job.approval_window) {return}
		}
		now := task_run_now()
		if !testing.expect(t, !tr.before(now, job.proposal.issued) && tr.before(now, job.proposal.expires)) {return}
		entered := task_run_enter_successor_commit(&gate, proposal, grant)
		entry_matched := testing.expect_value(t, entered, !expire)
		lock_matched := testing.expect_value(t, gate.held, !expire)
		testing.expect_value(t, approval^, Task_Run_Successor_Approval{})
		testing.expect_value(t, job.launch_token, [32]u8{})
		current, checked := fixture_exec(observer, "PRAGMA data_version", query = true)
		testing.expect(t, checked)
		testing.expect_value(t, current, baseline)
		if !entry_matched || !lock_matched {return}

		if expire {
			job.approval_started = started
			if !testing.expect(t, !task_run_successor_expired(&job)) {return}
			if !testing.expect(t, sync.mutex_try_lock(&host.admission), "refusal releases admission") {return}
			sync.mutex_unlock(&host.admission)
			testing.expect(t, !task_run_enter_successor_commit(&gate, proposal, grant), "retry of the consumed approval")
			testing.expect(t, !gate.held)
			testing.expect_value(t, approval^, Task_Run_Successor_Approval{})
			testing.expect_value(t, job.launch_token, [32]u8{})
			current, checked = fixture_exec(observer, "PRAGMA data_version", query = true)
			testing.expect(t, checked)
			testing.expect_value(t, current, baseline)
		}
	}
}
