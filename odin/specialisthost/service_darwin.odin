package specialisthost

// Store operations of the continuous serve and of cancel settlement. All texts
// live in the temporary allocator. See docs/migration/noko-specialist-serve.md.

import sp "../specialist"
import "core:time"

// The listings of the two job looks. Tests read their plans.
@(private)
SETTLE_CANDIDATES :: "SELECT t.task_id FROM specialist_tasks t INDEXED BY specialist_tasks_state WHERE t.state=?1 AND NOT EXISTS(SELECT 1 FROM specialist_dispatches d WHERE d.task_id=t.task_id AND d.state<>?2) AND t.version>=0 AND t.version<?4 ORDER BY t.task_id LIMIT ?3"
@(private)
NEXT_JOB :: "SELECT t.task_id,COALESCE(d.dispatch_id,t.task_id) FROM specialist_tasks t INDEXED BY specialist_tasks_state LEFT JOIN specialist_dispatches d ON d.task_id=t.task_id WHERE t.task_id>?1 AND t.state=?2 AND (t.owner IS NULL OR t.owner=?3) AND (d.state IS NULL OR d.state=?4) AND EXISTS(SELECT 1 FROM specialist_continuations c WHERE c.task_id=t.task_id AND CASE WHEN json_valid(c.payload) THEN json_type(c.payload,'$.workflow')='text' ELSE 0 END) ORDER BY t.task_id LIMIT 1"

// Moves cancelled tasks that never started to cancelled. Each task has its own
// transaction and its facts are read again under the write lock. A failure keeps
// the tasks already settled. limit bounds one call; a negative limit means no
// bound. The listing leaves out tasks whose version has no successor, so they
// never take a place in the limit.
settle_cancelled :: proc(store: ^Store, limit: i64 = -1) -> (settled: i64, status: Status) {
	ids, listed := query_texts(store.db,
		SETTLE_CANDIDATES,
		sp.state_name(.Cancel_Requested), sp.dispatch_state_name(.Prepared), limit, i64(max(i64)))
	if !listed {return 0, .Store_Failed}
	for id in ids {
		moved, failed := settle_one(store, id)
		if failed != .Ok {return settled, failed}
		if moved {settled += 1}
	}
	return settled, .Ok
}

// The row is read again under the write lock. One that another process moved
// after the listing is left as it is, and that commit changes the mark. This is
// not an error of the caller.
@(private = "file")
settle_one :: proc(store: ^Store, task_id: string) -> (bool, Status) {
	db := store.db
	if !begin(db) {return false, .Store_Failed}
	task, read := task_read(store, task_id)
	if read != .Ok {return false, finish(db, read)}
	started, counted := query(db, "SELECT count(*) FROM specialist_dispatches WHERE task_id=?1 AND state<>?2", 1,
		task_id, sp.dispatch_state_name(.Prepared))
	if !counted || !started.found {return false, finish(db, .Store_Failed)}
	state, _ := sp.parse_state(task.state)
	next, fits := sp.next_version(task.version)
	if !sp.cancel_settle_admit(state, started.integers[0] > 0) || !fits {
		_ = finish(db, .Invalid_Transition)
		return false, .Ok
	}
	_, released := execute(db, "UPDATE specialist_dispatches SET state=?2 WHERE task_id=?1 AND state=?3",
		task_id, sp.dispatch_state_name(.Completed), sp.dispatch_state_name(.Prepared))
	moved, moved_ok := execute(db, "UPDATE specialist_tasks SET state=?3,version=?4,event_at=?5 WHERE task_id=?1 AND version=?2",
		task_id, task.version, sp.state_name(.Cancelled), next, stamp(time.now()))
	if !released || !moved_ok || moved != 1 {return false, finish(db, .Store_Failed)}
	_, classified := execute(db, "UPDATE specialist_classifications SET phase='cancelled',reason='' WHERE task_id=?1 AND phase IN ('pending','reserved')", task_id)
	if !classified {return false, finish(db, .Store_Failed)}
	status := finish(db, .Ok)
	return status == .Ok, status
}

Queued_Job :: struct {
	task_id, dispatch_id: string,
}

// The first startable queued task after the given task id, in id order. Task ids
// are never empty, so "" starts at the front.
next_dispatchable :: proc(store: ^Store, after: string) -> (job: Queued_Job, found: bool, status: Status) {
	row, ok := query(store.db,
		NEXT_JOB,
		2, after, sp.state_name(.Queued), sp.RUNNER_OWNER, sp.dispatch_state_name(.Prepared))
	if !ok {return {}, false, .Store_Failed}
	if !row.found {return {}, false, .Ok}
	return Queued_Job{row.texts[0], row.texts[1]}, true, .Ok
}

// Changes when another connection commits. Commits of this connection do not
// count.
change_mark :: proc(store: ^Store) -> (mark: i64, status: Status) {
	row, ok := query(store.db, "PRAGMA data_version", 1)
	if !ok || !row.found {return 0, .Store_Failed}
	return row.integers[0], .Ok
}
