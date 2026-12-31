#+test
#+build darwin
package authority

import "core:crypto/ed25519"
import "core:mem"
import "core:testing"
import "core:strings"
import "core:time"

import tc "../../../../odin/taskcommand"
import tr "../../../../odin/taskreconcile"
import local "../../../../odin/taskreconcile/local"
import work "../../../../odin/workhost"

@(test)
authority_stale_human_decision_after_foreground_rerun :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	context.temp_allocator = mem.dynamic_arena_allocator(&arena)
	s: Store
	opened := store_open(&s, context.temp_allocator)
	defer testing.expect(t, store_close(&s), "remove private store")
	if !testing.expect(t, opened && seed_workflow(&s, "human")) {return}

	host: work.Task_Run_Host
	counts: Native_Observations
	if !testing.expect(t, work.task_run_host_start(&host, .Foreground, {data = &counts, entry = count_entry})) {return}
	defer work.task_run_host_join(&host)
	first, ok := foreground(&host, &s)
	if !testing.expect(t, ok && first.confirmed && first.receipt.task_state == "needsDecision") {return}
	counts.entries = 0

	decision := local.Decide_Input{task = "task", principal = "fixture-human", decision_id = "human-rerun",
		expected = 3, choice = .Rerun}
	if !testing.expect_value(t, local.decide_task(s.path, decision, real_wall(), s.allocator), "") {return}
	second, done := foreground(&host, &s)
	if !testing.expect(t, done && second.confirmed && second.receipt.status == .Completed &&
		second.receipt.task_state == "needsDecision" && second.receipt.session != first.receipt.session) {return}
	testing.expect_value(t, counts.entries, 1)
	testing.expect_value(t, local.decide_task(s.path, decision, real_wall(), s.allocator), tc.refusal_message(.Version_Conflict))
	counters, read := read_sql(&s, "SELECT state || ':' || version || ':' || fence FROM work_tasks WHERE id='task'")
	testing.expect(t, read)
	testing.expect_value(t, counters, "needsDecision:6:4")
	duplicate, checked := foreground(&host, &s)
	testing.expect(t, checked && !duplicate.confirmed)
	testing.expect_value(t, counts.entries, 1)
	decisions, counted := read_sql(&s, "SELECT group_concat(kind,',') FROM (SELECT json_extract(payload_json,'$.kind.kind') AS kind FROM work_decisions ORDER BY rowid)")
	testing.expect(t, counted)
	testing.expect_value(t, decisions, "start,rerun")
}

@(private)
foreground :: proc(host: ^work.Task_Run_Host, s: ^Store) -> (observed: work.Task_Run_Result, ok: bool) {
	rows, failure := local.read_tasks(s.path, "task", s.allocator)
	if failure != "" || len(rows) != 1 {return {}, false}
	task := tc.json_parse(rows[0], s.allocator) or_return
	job, message := work.task_run_host_dispatch(host, work.Task_Run_Start_Request{s.path, "task", task}, s.allocator)
	if job == nil || message != "" {return {}, false}
	defer work.task_run_job_destroy(job, s.allocator)
	out := work.task_run_job_wait(host, job)
	// Only copy the fields the regression uses before freeing the job.
	session, read := read_sql(s, "SELECT session_id FROM work_attempts ORDER BY generation DESC LIMIT 1")
	if !read {return {}, false}
	state, state_allocation := strings.clone(out.receipt.task_state, s.allocator)
	if state_allocation != nil {return {}, false}
	return {confirmed = out.confirmed, receipt = {session = session, task_state = state, status = out.receipt.status}}, true
}

@(private)
Native_Observations :: struct {
	entries, sinks, approvals: int,
	first_is_next, committed_sink: bool,
}

@(private)
real_wall :: proc() -> tr.Instant {
	return tr.from_unix_nanos(time.time_to_unix_nano(time.now()))
}

@(private)
count_entry :: proc(data: rawptr, entry: work.Task_Run_Entry) {
	value := cast(^Native_Observations)data
	if value.entries == 0 {value.first_is_next = entry.step == "next"}
	value.entries += 1
}

@(private)
approve :: proc(data: rawptr, _: local.Run_Successor_Proposal, commitment: [32]u8) -> work.Task_Run_Successor_Decision {
	value := cast(^Native_Observations)data
	value.approvals += 1
	return {true, commitment}
}

@(private)
count_sink :: proc(data: rawptr, result: work.Task_Run_Result) {
	value := cast(^Native_Observations)data
	value.sinks += 1
	value.committed_sink = result.confirmed && result.receipt.status == .Completed &&
		result.receipt.task_state == "succeeded" && result.code == tc.EXIT_SUCCESS
}

@(test)
authority_real_successor_dispatch_and_observation :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	context.temp_allocator = mem.dynamic_arena_allocator(&arena)
	s: Store
	opened := store_open(&s, context.temp_allocator)
	defer testing.expect(t, store_close(&s), "remove private store")
	if !testing.expect(t, opened && seed_workflow(&s, "single")) {return}

	private_key: ed25519.Private_Key
	defer ed25519.private_key_clear(&private_key)
	wall = real_wall()
	prior, admitted := admit_predecessor(&s, &private_key)
	if !testing.expect(t, admitted && make_pending(&s, prior, &private_key)) {return}
	receipt, state, failure := local.run_report_suspended(s.path, PREDECESSOR, clock, s.allocator)
	if !testing.expect(t, failure == "" && state == .Published && receipt.handover == HANDOVER) {return}
	if !testing.expect_value(t, answer(&s), "") {return}
	// Applying the answer moves the task to scheduled. The pending report
	// API no longer recognizes that row as the waiting report receipt.
	_, after_answer, refused := local.run_report_suspended(s.path, PREDECESSOR, clock, s.allocator)
	testing.expect(t, after_answer == .Refused && refused == "task suspended report could not be verified")

	host: work.Task_Run_Host
	counts: Native_Observations
	if !testing.expect(t, work.task_run_host_start(&host, .Composed,
		{data = &counts, entry = count_entry}, decider = {data = &counts, issuer = "fixture-issuer", decide = approve})) {
		return
	}
	defer work.task_run_host_join(&host)
	testing.expect(t, work.invoke(&host, {work.Task_Run_Successor_Request{s.path, "task", PREDECESSOR, HANDOVER}, &counts, count_sink}))
	testing.expect_value(t, counts.approvals, 1)
	testing.expect_value(t, counts.entries, 1)
	testing.expect_value(t, counts.sinks, 1)
	testing.expect(t, counts.first_is_next && counts.committed_sink)

	for _ in 0..<2 {
		observed, verified := local.run_observe_successor(s.path, "task", PREDECESSOR, HANDOVER, s.allocator)
		testing.expect(t, verified && observed.status == .Completed)
	}
	testing.expect_value(t, counts.sinks, 1)
	effect, read := read_sql(&s, `SELECT CAST(json_extract(CAST(p.payload AS TEXT),'$.acceptedOutput.effect') AS TEXT)
		FROM work_attempts a JOIN workflow_runtime_executions e USING(session_id)
		JOIN workflow_runtime_payloads p ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256
		WHERE a.generation=2 AND e.ordinal=0`)
	testing.expect(t, read)
	testing.expect_value(t, effect, "7")
}
