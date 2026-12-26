#+build darwin
package meshserve

// The phases of a claimed task in mesh.sqlite. Every procedure is one
// transaction: it reads the phase, asks run_step and updates only a row still
// in that phase, so a terminal task never changes and a result is queued once.
// Returned strings live in the temporary allocator.

import store "../meshstore"
import "../specialistcli"
import "core:crypto/hash"
import "core:fmt"
import "core:strings"

// One stored task with its run, if any.
@(private)
Task_Row :: struct {
	task_id, topic:                 string,
	phase:                          Phase,
	attempt_id:                     i64,
	drone_id, terminal_status:      string, // "" when there is none
	reason:                         string,
	output_bytes, output_total:     i64,
}

// A claimed task and the drone it named.
@(private)
Unsettled :: struct {
	task_id, drone_id: string,
	cancelling:        bool,
}

// Not_Found is the zero value.
Cancel_Outcome :: enum u8 {
	Not_Found,
	Ack, // a pending task ended
	Pending, // a running task was asked to stop
	Already_Terminal,
}

when ODIN_TEST {
	// A column that holds this text reads as missing, as after a failed
	// conversion. No product build has it.
	@(private, thread_local)
	column_lost: string
}

// A copy of the text of a column. SQLite returns no pointer for NULL and when it
// is out of memory, so neither is taken for "": a query that allows NULL says
// what stands for it.
@(private)
column :: proc(stmt: rawptr, col: i32, allocator := context.temp_allocator) -> (string, bool) {
	data := ([^]u8)(sqlite3_column_text(stmt, col))
	size := int(sqlite3_column_bytes(stmt, col))
	when ODIN_TEST {
		if column_lost != "" && data != nil && size == len(column_lost) && string(data[:size]) == column_lost {data = nil}
	}
	if data == nil || size < 0 {return "", false}
	if size == 0 {return "", true}
	out, err := strings.clone(string(data[:size]), allocator)
	return out, err == nil
}

// The phase of a task. found is false for an unknown id.
@(private)
read_phase :: proc(db: rawptr, task_id: string) -> (phase: Phase, found: bool, err: store.Error) {
	stmt := prepare(db, "SELECT status FROM sub_tasks WHERE task_id = ?1", {task_id}) or_return
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == 101 {return .Pending, false, .None}
	if rc != 100 {return .Pending, false, rc_error(rc)}
	text, copied := column(stmt, 0)
	if !copied {return .Pending, false, .Out_Of_Memory}
	parsed, ok := phase_parse(text)
	if !ok {return .Pending, false, .Corrupt}
	return parsed, true, .None
}

// Move a task from `from` when run_step allows it. changed is false, with no
// write, when the row is no longer in that phase.
@(private)
move :: proc(db: rawptr, task_id: string, from: Phase, event: Run_Event) -> (next: Phase, changed: bool, err: store.Error) {
	to, ok := run_step(from, event)
	if !ok {return from, false, .None}
	run(db, "UPDATE sub_tasks SET status = ?1 WHERE task_id = ?2 AND status = ?3", phase_name(to), task_id, phase_name(from)) or_return
	return to, sqlite3_changes(db) == 1, .None
}

// Bounds the literal text, the numbers and the digest of one JSON text here.
@(private)
JSON_FIXED :: 512

// A builder whose one checked allocation holds the largest form of a JSON text
// that quotes texts, so no later write grows it and none can be lost.
@(private)
json_builder :: proc(texts: ..string) -> (b: strings.Builder, ok: bool) {
	size := JSON_FIXED
	for text in texts {size += specialistcli.quoted_len(text)}
	made, err := strings.builder_make_len_cap(0, size, context.temp_allocator)
	return made, err == nil
}

// The SHA-256 of an answer, in lower case hex.
@(private)
Digest_Hex :: [64]u8

when ODIN_TEST {
	// Counts the digests of this thread. No product build has it.
	@(private, thread_local)
	digests_taken: int
}

@(private)
answer_digest :: proc(answer: string) -> (out: Digest_Hex) {
	when ODIN_TEST {digests_taken += 1}
	raw: [32]u8
	hash.hash_string_to_buffer(.SHA256, answer, raw[:])
	digits := "0123456789abcdef"
	for c, i in raw {
		out[2 * i] = digits[c >> 4]
		out[2 * i + 1] = digits[c & 0xf]
	}
	return
}

// One result record for the enrolled main node, with Rust's ResultParams.
@(private)
queue_result :: proc(db: rawptr, task_id, target, status, digest: string, byte_len: int) -> store.Error {
	steps := status == "Completed" || status == "Truncated" ? 1 : 0
	b, reserved := json_builder(task_id, task_id, status)
	if !reserved {return .Out_Of_Memory}
	strings.write_string(&b, `{"task_id":`)
	specialistcli.write_string(&b, task_id)
	strings.write_string(&b, `,"attempt_id":1,"receipt":{"status":`)
	specialistcli.write_string(&b, status)
	fmt.sbprintf(&b, `,"exit_code":null,"steps_completed":%d,"artifact_count":0},"output":{{"purpose":"output","task_id":`, steps)
	specialistcli.write_string(&b, task_id)
	strings.write_string(&b, `,"attempt_id":1,"sha256":"`)
	strings.write_string(&b, digest)
	fmt.sbprintf(&b, `","byte_len":%d,"media_type":"text/plain"}},"patch":null,"epoch":0}}`, byte_len)
	key, kerr := strings.concatenate({"sub-result:", task_id}, context.temp_allocator)
	if kerr != nil {return .Out_Of_Memory}
	return run(db, "INSERT INTO outbox(message_key, target_env, payload) VALUES(?1, ?2, CAST(?3 AS BLOB))", key, target, strings.to_string(b))
}

// The run row of a claimed task. An empty status is stored as NULL.
@(private)
put_run :: proc(db: rawptr, task_id, drone_id, status, reason, digest: string, bytes, total, now: i64) -> store.Error {
	return run(db, "INSERT OR REPLACE INTO sub_runs VALUES(?1, 1, ?2, NULLIF(?3, ''), ?4, ?5, ?6, ?7, ?8)", task_id, drone_id, status, reason, bytes, total, digest, now)
}

// The live term is implied by status = 'pending' and lets SQLite use the live
// index, whose order is (status, created_at, rowid).
@(private)
CLAIM_OLDEST :: "SELECT task_id, topic, payload FROM sub_tasks WHERE status <> 'terminal' AND status = 'pending' ORDER BY created_at, rowid LIMIT 1"

// The same live term, then the two claimed phases, oldest first.
@(private)
UNSETTLED :: "SELECT t.task_id, COALESCE(r.drone_id, ''), t.status FROM sub_tasks t LEFT JOIN sub_runs r ON r.task_id = t.task_id WHERE t.status <> 'terminal' AND t.status IN ('running', 'cancelling') ORDER BY t.created_at, t.rowid"

// Claim the oldest pending task for a new drone, in one transaction.
@(private)
claim_oldest :: proc(root, drone_id: string, now: i64) -> (task: Sub_Task, found: bool, err: store.Error) {
	db := open_db(root) or_return
	defer close_db(db)
	{
		stmt := prepare(db, CLAIM_OLDEST, nil) or_return
		defer sqlite3_finalize(stmt)
		rc := sqlite3_step(stmt)
		if rc == 101 {return {}, false, .None}
		if rc != 100 {return {}, false, rc_error(rc)}
		id, a := column(stmt, 0)
		topic, b := column(stmt, 1)
		payload, c := column(stmt, 2)
		if !a || !b || !c {return {}, false, .Out_Of_Memory}
		task = {id, topic, payload}
	}
	claim_row(db, task.task_id, drone_id, now) or_return
	commit_task(db) or_return
	return task, true, .None
}

// Claim one named pending task.
@(private)
claim_task :: proc(root, task_id, drone_id: string, now: i64) -> (claimed: bool, err: store.Error) {
	db := open_db(root) or_return
	defer close_db(db)
	phase, found := read_phase(db, task_id) or_return
	if !found || phase != .Pending {return false, .None}
	claim_row(db, task_id, drone_id, now) or_return
	commit_task(db) or_return
	return true, .None
}

@(private)
claim_row :: proc(db: rawptr, task_id, drone_id: string, now: i64) -> store.Error {
	_, changed := move(db, task_id, .Pending, .Claim) or_return
	if !changed {return .Corrupt}
	return put_run(db, task_id, drone_id, "", "", "", 0, 0, now)
}

// Every running or cancelling task, oldest first.
@(private)
unsettled :: proc(root: string) -> (tasks: []Unsettled, err: store.Error) {
	db := open_db(root) or_return
	defer close_db(db)
	stmt := prepare(db, UNSETTLED, nil) or_return
	defer sqlite3_finalize(stmt)
	out := make([dynamic]Unsettled, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {break}
		if rc != 100 {return nil, rc_error(rc)}
		id, a := column(stmt, 0)
		drone, b := column(stmt, 1)
		phase, c := column(stmt, 2)
		if !a || !b || !c {return nil, .Out_Of_Memory}
		if _, aerr := append(&out, Unsettled{id, drone, phase == phase_name(.Cancelling)}); aerr != nil {
			return nil, .Out_Of_Memory
		}
	}
	return out[:], .None
}

// The tasks that are not terminal, from one read snapshot. Zero proves there is
// nothing to reconcile or claim; an error proves nothing.
@(private)
open_count :: proc(root: string) -> (n: i64, err: store.Error) {
	db := open_read(root) or_return
	defer close_db(db)
	return number(db, LIVE_COUNT)
}

@(private)
task_get :: proc(root, task_id: string) -> (row: Task_Row, found: bool, err: store.Error) {
	db := open_db(root) or_return
	defer close_db(db)
	stmt := prepare(db, "SELECT t.task_id, t.topic, t.status, COALESCE(r.attempt_id, 1), COALESCE(r.drone_id, ''), COALESCE(r.terminal_status, ''), COALESCE(r.reason, ''), COALESCE(r.output_bytes, 0), COALESCE(r.output_total, 0) FROM sub_tasks t LEFT JOIN sub_runs r ON r.task_id = t.task_id WHERE t.task_id = ?1", {task_id}) or_return
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == 101 {return {}, false, .None}
	if rc != 100 {return {}, false, rc_error(rc)}
	id, a := column(stmt, 0)
	topic, b := column(stmt, 1)
	status, c := column(stmt, 2)
	drone, d := column(stmt, 4)
	terminal, e := column(stmt, 5)
	reason, f := column(stmt, 6)
	if !a || !b || !c || !d || !e || !f {return {}, false, .Out_Of_Memory}
	phase, ok := phase_parse(status)
	if !ok {return {}, false, .Corrupt}
	row = {
		task_id = id, topic = topic, phase = phase, attempt_id = sqlite3_column_int64(stmt, 3),
		drone_id = drone, terminal_status = terminal, reason = reason,
		output_bytes = sqlite3_column_int64(stmt, 7), output_total = sqlite3_column_int64(stmt, 8),
	}
	return row, true, .None
}

// Cancel one task. A pending task ends with no result record, as in Rust: its
// caller has the acknowledgement. drone_id names the drone to stop, else "".
@(private)
cancel_task :: proc(root, task_id: string, now: i64) -> (outcome: Cancel_Outcome, drone_id: string, err: store.Error) {
	db := open_db(root) or_return
	defer close_db(db)
	phase, found := read_phase(db, task_id) or_return
	if !found {return .Not_Found, "", .None}
	next, changed := move(db, task_id, phase, .Cancel) or_return
	if !changed {return .Already_Terminal, "", .None}
	if next == .Terminal {
		digest := answer_digest("")
		put_run(db, task_id, "", "Cancelled", "cancelled", string(digest[:]), 0, 0, now) or_return
		commit_task(db) or_return
		return .Ack, "", .None
	}
	stmt := prepare(db, "SELECT drone_id FROM sub_runs WHERE task_id = ?1", {task_id}) or_return
	rc := sqlite3_step(stmt)
	drone, copied := "", true
	if rc == 100 {drone, copied = column(stmt, 0)}
	sqlite3_finalize(stmt)
	if rc != 100 && rc != 101 {return .Not_Found, "", rc_error(rc)}
	if !copied {return .Not_Found, "", .Out_Of_Memory}
	commit_task(db) or_return
	return .Pending, drone, .None
}

// No drone row exists for a claimed task, so it was never launched. A running
// task returns to pending; a cancelling one ends Cancelled with its result.
@(private)
not_launched :: proc(root, task_id, target: string, now: i64) -> store.Error {
	db := open_db(root) or_return
	defer close_db(db)
	phase, found := read_phase(db, task_id) or_return
	if !found {return .None}
	next, changed := move(db, task_id, phase, .Not_Launched) or_return
	if !changed {return .None}
	if next == .Terminal {
		digest := answer_digest("")
		put_run(db, task_id, "", "Cancelled", "cancelled", string(digest[:]), 0, 0, now) or_return
		queue_result(db, task_id, target, "Cancelled", string(digest[:]), 0) or_return
	} else {
		run(db, "DELETE FROM sub_runs WHERE task_id = ?1", task_id) or_return
	}
	return commit_task(db)
}

// End a claimed task with what its drone says and queue its result, once. The
// result borrows nothing after return.
@(private)
settle_task :: proc(root, task_id, target, drone_id: string, result: Run_Result, now: i64) -> store.Error {
	db := open_db(root) or_return
	defer close_db(db)
	phase, found := read_phase(db, task_id) or_return
	if !found {return .None}
	_, changed := move(db, task_id, phase, .Settle) or_return
	if !changed {return .None}
	digest := answer_digest(result.answer)
	put_run(db, task_id, drone_id, result.state, result.reason, string(digest[:]), i64(len(result.answer)), result.total, now) or_return
	queue_result(db, task_id, target, result.state, string(digest[:]), len(result.answer)) or_return
	return commit_task(db)
}
