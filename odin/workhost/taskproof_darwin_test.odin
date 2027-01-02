#+test
#+build darwin
package workhost

import "core:mem"
import "core:mem/virtual"
import "core:strings"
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
taskproof_signed_suspension :: proc(t: ^testing.T, database: string, arena: mem.Allocator) -> (Task_Run_Successor_Request, bool) {
	host: Task_Run_Host
	if !testing.expect(t, task_run_host_start(&host, .Foreground), "start the foreground suspension host") {return {}, false}
	defer task_run_host_join(&host)
	job := fixture_submit(t, &host, database)
	if job == nil {return {}, false}
	result := task_run_job_wait(&host, job)
	task_run_host_join(&host)
	defer task_run_job_destroy(job, arena)
	receipt := result.receipt
	if !testing.expectf(t, result.confirmed && result.code == tc.EXIT_SUSPENDED,
		"foreground suspension: confirmed=%v exit=%d message=%q diagnostic=%q",
		result.confirmed, result.code, result.message, result.diagnostic) {return {}, false}
	if !testing.expectf(t, job.run.signed_suspension && receipt.status == .Suspended &&
		receipt.task_state == "waiting" && receipt.handover != "",
		"signed report: signed=%v status=%v state=%q handover=%q",
		job.run.signed_suspension, receipt.status, receipt.task_state, receipt.handover) {return {}, false}

	// Like the foreground CLI, take the task and session IDs from the admitted owner.
	// The owner and report strings borrow the job arena, which is destroyed on return.
	owner := &job.run.owner
	if !testing.expectf(t, owner.task == "task-1" && owner.attempt != "" && owner.session != "",
		"suspension owner: task=%q attempt=%q session=%q", owner.task, owner.attempt, owner.session) {return {}, false}
	task, task_err := strings.clone(owner.task, arena)
	source, source_err := strings.clone(owner.session, arena)
	handover, handover_err := strings.clone(receipt.handover, arena)
	if !testing.expectf(t, task_err == nil && source_err == nil && handover_err == nil,
		"copy suspension IDs: task=%v session=%v handover=%v", task_err, source_err, handover_err) {return {}, false}
	return {database, task, source, handover}, true
}

@(test)
taskproof_expired_slot_consumed :: proc(t: ^testing.T) {
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	allocator := context.allocator
	context.allocator = arena
	defer context.allocator = allocator
	database, directory := fixture_db(t)
	defer fixture_cleanup(t, directory)
	if database == "" {return}
	if !fixture_task(t, database, `{"onViolation":"fail","lease":{"ttlMs":60000,"heartbeatMs":1000}}`,
		"custody", false) || !taskproof_register_workflow(t, database) {return}
	request, signed := taskproof_signed_suspension(t, database, arena)
	if !signed {return}
	answer := trl.answer_task(database, {
		task = request.task, question = "q", value = "{}", principal = "fixture",
		unique = "taskproof", question_given = true, source = .Json,
	}, task_run_now(), arena)
	if !testing.expectf(t, answer == "", "answer the signed suspension: %s", answer) {return}

	source, failure := trl.run_successor_source(database, request.task, request.source, request.handover, arena)
	if !testing.expectf(t, failure == "", "verify the answered successor source: %s", failure) {return}
	store, pinned := trl.work_store_identity(database, arena)
	if !testing.expect(t, pinned && store != {}, "pin the private work store") {return}

	// On the same observer connection, data_version changes if another connection commits.
	observer := fixture_open(t, database, 1)
	if observer == nil {return}
	defer testing.expect_value(t, fixture_close_sqlite(observer), i32(0))
	baseline, read := fixture_exec(observer, "PRAGMA data_version", query = true)
	if !testing.expect(t, read, "read the baseline SQLite data_version") {return}

	// Both reservations stay private and unpublished. No worker owns this host.
	host := Task_Run_Host{
		mode = .Composed,
		decider = {issuer = "taskproof-fixture", decide = proc(_: rawptr, _: trl.Run_Successor_Proposal,
			commitment: [32]u8) -> Task_Run_Successor_Decision {return {true, commitment}}},
	}
	copy(host.instance[:], "0123456789abcdef0123456789abcdef")
	defer task_run_host_close(&host)

	for expire in ([?]bool{true, false}) {
		control := "expired approval" if expire else "fresh approval"
		ticket, reserved := tc.custody_reserve(&host.custody)
		if !testing.expectf(t, reserved, "%s: reserve a private slot", control) {return}
		job := Task_Run_Job{admission = {store = store, version = source.version, fence = source.fence,
			gate = {enter = proc(_: rawptr) -> bool {return true}}}}
		approval := &host.slots[ticket.slot].approval
		defer {
			task_run_successor_wipe(approval)
			mem.zero_explicit(&job.credential, len(job.credential))
			mem.zero_explicit(&job.launch_token, len(job.launch_token))
			testing.expectf(t, tc.custody_finish_admission(&host.custody, ticket, .Rolled_Back),
				"%s: roll back the private reservation", control)
		}
		prepared := task_run_prepare_successor(&host, request, ticket, &job, arena)
		if !testing.expectf(t, prepared == "", "%s: prepare through the decider: %s", control, prepared) {return}
		proposal, grant := job.commitment, job.grant
		if !testing.expectf(t, task_run_admission_live(&job) && !host.closing &&
			tc.custody_can_commit(&host.custody, ticket), "%s: admission is live and the open host can commit the ticket", control) ||
		   !testing.expectf(t, job.approval_window > 0 && !task_run_successor_expired(&job),
				"%s: approval starts live with a positive window (%v)", control, job.approval_window) ||
		   !testing.expectf(t, approval.job == &job && approval.expected == grant && grant != {} &&
			job.launch_token != {} && proposal == trl.run_successor_commitment(&job.proposal),
				"%s: slot, proposal, grant and launch token match the prepared job", control) {return}

		gate := Task_Run_Commit{host = &host, ticket = ticket, job = &job}
		defer if gate.held {sync.mutex_unlock(&host.admission)}
		started := job.approval_started
		if expire {
			job.approval_started = time.tick_add(started, -job.approval_window)
			if !testing.expect(t, time.tick_since(job.approval_started) >= job.approval_window,
				"expired approval: the monotonic window has elapsed") {return}
		}
		now := task_run_now()
		if !testing.expectf(t, !tr.before(now, job.proposal.issued) && tr.before(now, job.proposal.expires),
			"%s: wall clock remains inside the proposal interval", control) {return}
		entered := task_run_enter_successor_commit(&gate, proposal, grant)
		entry_matched := testing.expectf(t, entered == !expire, "%s: gate entry was %v", control, entered)
		lock_matched := testing.expectf(t, gate.held == !expire, "%s: admission lock held was %v", control, gate.held)
		testing.expectf(t, approval^ == {}, "%s: gate clears the slot approval", control)
		testing.expectf(t, job.launch_token == {}, "%s: gate wipes the launch token", control)
		current, checked := fixture_exec(observer, "PRAGMA data_version", query = true)
		testing.expectf(t, checked && current == baseline, "%s: SQLite data_version read=%v baseline=%d current=%d",
			control, checked, baseline, current)
		if !entry_matched || !lock_matched {return}

		if expire {
			job.approval_started = started
			if !testing.expect(t, !task_run_successor_expired(&job), "retry: restoring the tick makes the deadline live") {return}
			if !testing.expect(t, sync.mutex_try_lock(&host.admission), "refusal releases admission") {return}
			sync.mutex_unlock(&host.admission)
			testing.expect(t, !task_run_enter_successor_commit(&gate, proposal, grant), "retry of the consumed approval")
			testing.expect(t, !gate.held, "retry leaves the admission lock unheld")
			testing.expect(t, approval^ == {}, "retry leaves the approval cleared")
			testing.expect(t, job.launch_token == {}, "retry leaves the launch token wiped")
			current, checked = fixture_exec(observer, "PRAGMA data_version", query = true)
			testing.expectf(t, checked && current == baseline, "retry: SQLite data_version read=%v baseline=%d current=%d",
				checked, baseline, current)
		}
	}
}
