package specialisthost

// Matrix intake and delivery transactions: the position moves with its jobs, and
// one outbox row is one send. Every decision comes from odin/specialist. Texts
// live in the temporary allocator. See docs/migration/noko-matrix.md.

import "base:runtime"
import sp "../specialist"
import "core:crypto/sha2"
import "core:fmt"
import "core:strings"
import "core:time"

MATRIX_ROUTE_BATCH :: 200
MATRIX_EXPIRE_LIMIT :: 200
@(private = "file")
MATRIX_STALE_SECONDS :: 60
@(private = "file")
MATRIX_STATUS_LIMIT :: "20"

@(private = "file")
NOT_CANCELLED :: "No visible task was cancelled. Use /cancel <taskId>."

// The account and room whose rows one service may send.
Matrix_Scope :: struct {
	account, room: string,
}

// One accepted message. Everything is borrowed.
Matrix_Event :: struct {
	id, task_id, actor, thread, body: string,
	route:                            sp.Matrix_Route,
}

Matrix_Page :: struct {
	key:     string, // name of the position
	old:     string, // the stored position that the request saw
	has_old: bool,
	next:    string,
	events:  []Matrix_Event,
}

// Temporary allocator.
Matrix_Send :: struct {
	seq, generation:              i64,
	event_id, txn, thread, text:  string,
}

// "matrix-" and 48 hex digits of SHA-256(event_id), or "" when it could not be
// built whole. Temporary allocator.
matrix_task_id :: proc(event_id: string) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)event_id)
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	return prefixed_hex("matrix-", hex_text(digest[:24]), 48)
}

// "" when it could not be built whole. Temporary allocator.
matrix_position_key :: proc(base, user, room: string) -> string {
	return prefixed_hex("matrix:", deterministic_id({base, user, room}), DIGEST_HEX)
}

@(private)
status_text :: proc(store: ^Store, principal: string) -> (string, Status) {
	lines, ok := query_texts(store.db,
		"SELECT t.task_id || ': ' || t.state || COALESCE(' (' || a.phase || CASE WHEN a.reason='' THEN '' ELSE ': ' || a.reason END || ')','') FROM specialist_tasks t LEFT JOIN specialist_classifications a ON a.task_id=t.task_id JOIN specialist_intake_metadata m ON m.task_id=t.task_id WHERE t.principal=?1 AND m.route='work' ORDER BY t.created_at DESC,t.rowid DESC LIMIT " + MATRIX_STATUS_LIMIT,
		principal)
	if !ok {return "", .Store_Failed}
	if len(lines) == 0 {return "No visible tasks.", .Ok}
	text, unmade := strings.join(lines[:], "\n", context.temp_allocator)
	// Each row includes a state, so an empty join means it lacked storage.
	if unmade != nil || text == "" {return "", .Store_Failed}
	return text, .Ok
}

// A missing target, a foreign task and a refused transition answer alike.
@(private = "file")
cancel_text :: proc(store: ^Store, principal, body: string) -> (string, Status) {
	target := sp.matrix_cancel_target(body)
	if target == "" {return NOT_CANCELLED, .Ok}
	row, ok := query(store.db,
		"SELECT t.principal,m.route FROM specialist_tasks t JOIN specialist_intake_metadata m ON m.task_id=t.task_id WHERE t.task_id=?1",
		2, target)
	if !ok {return "", .Store_Failed}
	if !row.found || row.texts[0] != principal || row.texts[1] != sp.matrix_route_name(.Work) {return NOT_CANCELLED, .Ok}
	#partial switch status := cancel_locked(store, target); status {
	case .Ok:
		text, unmade := strings.concatenate({"Cancellation requested for ", target, "."}, context.temp_allocator)
		if unmade != nil {return "", .Store_Failed}
		return text, .Ok
	case .Invalid_Transition, .Not_Found:
		return NOT_CANCELLED, .Ok
	case:
		return "", status
	}
}

// One event of an accepted page, inside the page transaction. fresh is false
// for a known event, which changes nothing.
@(private = "file")
accept_event :: proc(store: ^Store, scope: Matrix_Scope, event: Matrix_Event, classify: bool) -> (fresh: bool, status: Status) {
	db := store.db
	// An id that was not built is no id: a second one would pass for known.
	if event.task_id == "" {return false, .Store_Failed}
	known, ok := query(db,
		"SELECT (SELECT count(*) FROM specialist_tasks WHERE task_id=?1)+(SELECT count(*) FROM specialist_continuations WHERE id=?2)",
		1, event.task_id, event.id)
	if !ok || !known.found {return false, .Store_Failed}
	if known.integers[0] > 0 {return false, .Ok}
	route := sp.matrix_route_name(event.route)
	// The recipient trigger reads the metadata, so it comes first.
	noted, noted_ok := execute(db, "INSERT INTO specialist_intake_metadata(task_id,account_id,actor_id,room_id,thread_id,route,source_event_id) VALUES(?1,?2,?3,?4,?5,?6,?7)",
		event.task_id, scope.account, event.actor, scope.room, event.thread, route, event.id)
	if !noted_ok || noted != 1 {return false, .Store_Failed}
	principal := deterministic_id({scope.account, event.actor, scope.room, event.thread})
	if len(principal) != DIGEST_HEX {return false, .Store_Failed}
	digest := request_hash(principal, event.body)
	now := stamp(time.now())
	control := event.route != .Work
	// A control request is not a job: it is stored as cancelled.
	state := sp.state_name(.Cancelled) if control else sp.state_name(.Queued)
	version := i64(1) if control else i64(0)
	tasks, tasks_ok := execute(db, "INSERT INTO specialist_tasks(task_id,principal,request_hash,state,version,created_at,event_at) VALUES(?1,?2,?3,?4,?5,?6,?6)",
		event.task_id, principal, digest[:], state, version, now)
	if !tasks_ok || tasks != 1 {return false, .Store_Failed}
	next, next_ok := execute(db, "INSERT INTO specialist_continuations(id,task_id,payload) VALUES(?1,?2,json_object('body',?3,'route',?4))",
		event.id, event.task_id, event.body, route)
	if !next_ok || next != 1 {return false, .Store_Failed}
	if !control {
		if classify {
			if marked := classifier_mark(db, event.task_id, event.id); marked != .Ok {return false, marked}
		}
		return true, .Ok
	}
	text: string
	failed: Status
	if event.route == .Status {
		text, failed = status_text(store, principal)
	} else {
		text, failed = cancel_text(store, principal, event.body)
	}
	if failed != .Ok {return false, failed}
	answered, answered_ok := execute(db, "UPDATE specialist_outbox SET operation='control',payload=json_object('message',?2) WHERE seq=(SELECT max(seq) FROM specialist_outbox WHERE task_id=?1)",
		event.task_id, text)
	if !answered_ok || answered != 1 {return false, .Store_Failed}
	return true, .Ok
}

// Messages and position are one transaction. .Conflict means that the position
// moved since the request; nothing is written then. The ids of new events are
// appended to accepted after the commit (temporary allocator texts). Room for
// them is reserved before the commit: a committed job is always reported.
matrix_accept :: proc(store: ^Store, scope: Matrix_Scope, page: Matrix_Page, accepted: ^[dynamic]string, classify := false) -> Status {
	db := store.db
	if !begin(db) {return .Store_Failed}
	stored, ok := query(db, "SELECT cursor FROM specialist_provider_cursors WHERE provider=?1", 1, page.key)
	if !ok {return finish(db, .Store_Failed)}
	if !sp.matrix_page_admit(stored.found, page.has_old, stored.texts[0] == page.old) {return finish(db, .Conflict)}
	fresh := make([dynamic]string, context.temp_allocator)
	for event in page.events {
		added, status := accept_event(store, scope, event, classify)
		if status != .Ok {return finish(db, status)}
		if !added {continue}
		if _, failed := append(&fresh, event.id); failed != nil {return finish(db, .Store_Failed)}
	}
	saved, saved_ok := execute(db, "INSERT INTO specialist_provider_cursors(provider,cursor) VALUES(?1,?2) ON CONFLICT(provider) DO UPDATE SET cursor=excluded.cursor",
		page.key, page.next)
	if !saved_ok || saved != 1 {return finish(db, .Store_Failed)}
	if reserve(accepted, len(accepted) + len(fresh)) != nil {return finish(db, .Store_Failed)}
	status := finish(db, .Ok)
	if status == .Ok {append(accepted, ..fresh[:])}
	return status
}

// Gives the queued Matrix jobs of this account and room the workflow of the
// running service. routing is a canonical object with body "". At most
// MATRIX_ROUTE_BATCH jobs per call; their continuation ids are returned in id
// order.
matrix_route_waiting :: proc(store: ^Store, scope: Matrix_Scope, routing: string) -> ([dynamic]string, Status) {
	db := store.db
	if !begin(db) {return nil, .Store_Failed}
	ids, ok := query_texts(db,
		"SELECT c.id FROM specialist_continuations c JOIN specialist_tasks t ON t.task_id=c.task_id JOIN specialist_intake_metadata m ON m.task_id=t.task_id WHERE t.state='queued' AND m.route='work' AND m.account_id=?1 AND m.room_id=?2 AND NOT EXISTS(SELECT 1 FROM specialist_classifications a WHERE a.task_id=t.task_id) AND CASE WHEN json_valid(c.payload) THEN COALESCE(json_extract(c.payload,'$.route')='work',0) ELSE 0 END ORDER BY c.id LIMIT 200",
		scope.account, scope.room)
	if !ok {return nil, finish(db, .Store_Failed)}
	for id in ids {
		changed, done := execute(db, "UPDATE specialist_continuations SET payload=json_set(?2,'$.body',json_extract(payload,'$.body')) WHERE id=?1",
			id, routing)
		if !done || changed != 1 {return nil, finish(db, .Store_Failed)}
	}
	status := finish(db, .Ok)
	if status != .Ok {return nil, status}
	return ids, .Ok
}

// The oldest unfinished row of each task is its head; a row behind it waits.
// The state names stay literals, or SQLite ignores the partial indexes.
@(private = "file")
HEAD_QUERY :: "SELECT o.seq FROM specialist_outbox o WHERE o.room_id=?1 AND o.account_id=?2 AND o.room_id IS NOT NULL AND o.state NOT IN ('delivered','permanent_failure') AND NOT EXISTS(SELECT 1 FROM specialist_outbox p WHERE p.task_id=o.task_id AND p.seq<o.seq AND p.room_id IS NOT NULL AND p.state NOT IN ('delivered','permanent_failure')) AND (o.state='pending' OR (o.state='retryable_failure' AND o.next_retry_at<=?3) OR (o.state='delivering' AND o.stale_after<?3)) ORDER BY o.seq LIMIT 1"

// Reads only, so an idle service takes no write lock.
matrix_send_waiting :: proc(store: ^Store, scope: Matrix_Scope) -> (waiting: bool, status: Status) {
	row, ok := query(store.db, HEAD_QUERY, 1, scope.room, scope.account, stamp(time.now()))
	if !ok {return false, .Store_Failed}
	return row.found, .Ok
}

// Seconds since the first attempt whose result may be unknown.
@(private = "file")
first_sent :: proc(db: rawptr, seq: i64, now: Stamp) -> (age: i64, latched, found, ok: bool) {
	row := query(db, "SELECT CAST(strftime('%s',?2) AS INTEGER)-CAST(strftime('%s',first_sent_at) AS INTEGER),latched FROM specialist_matrix_sends WHERE seq=?1",
		2, seq, now) or_return
	if row.found && row.null[0] {return 0, false, false, false}
	return row.integers[0], row.integers[1] != 0, row.found, true
}

// Claims the head inside the caller's transaction.
@(private = "file")
claim_send :: proc(db: rawptr, seq: i64) -> (send: Matrix_Send, status: Status) {
	digits: [32]u8
	event_id, unnamed := strings.clone(fmt.bprintf(digits[:], "outbox-%d", seq), context.temp_allocator)
	if unnamed != nil {return {}, .Store_Failed}
	row, ok := query(db,
		"SELECT generation,task_id,created_at,payload,thread_id,CASE WHEN json_valid(payload) AND json_type(payload,'$.message')='text' THEN json_extract(payload,'$.message') END FROM specialist_outbox WHERE seq=?1",
		6, seq)
	if !ok || !row.found {return {}, .Store_Failed}
	generation, fits := sp.next_version(row.integers[0])
	if !fits {return {}, .Store_Failed}
	now := time.now()
	changed, done := execute(db, "UPDATE specialist_outbox SET state='delivering',generation=?2,event_id=?3,stale_after=?4,next_retry_at=NULL WHERE seq=?1",
		seq, generation, event_id, stamp(time.time_add(now, MATRIX_STALE_SECONDS * time.Second)))
	if !done || changed != 1 {return {}, .Store_Failed}
	// Before the request, so that a crash keeps the time. A row that is already
	// there comes from an unknown or unsettled attempt and is latched.
	noted, noted_ok := execute(db, "INSERT INTO specialist_matrix_sends(seq,first_sent_at,latched) VALUES(?1,?2,0) ON CONFLICT(seq) DO UPDATE SET latched=1",
		seq, stamp(now))
	if !noted_ok || noted != 1 {return {}, .Store_Failed}
	txn := deterministic_id({event_id, row.texts[1], row.texts[2], row.texts[3]})
	if len(txn) != DIGEST_HEX {return {}, .Store_Failed}
	send = Matrix_Send {
		seq        = seq,
		generation = generation,
		event_id   = event_id,
		txn        = txn,
		thread     = row.texts[4],
		text       = row.texts[5],
	}
	if row.null[5] {
		facts, read := query(db,
			"SELECT json_extract(payload,'$.state'),json_extract(payload,'$.owner'),operation FROM specialist_outbox WHERE seq=?1 AND json_valid(payload)",
			3, seq)
		if !read || !facts.found {return {}, .Store_Failed}
		owner := "nobody" if facts.null[1] else facts.texts[1]
		unmade: runtime.Allocator_Error
		if facts.texts[2] == "ownership" {
			send.text, unmade = strings.concatenate({"task ", row.texts[1], " is owned by ", owner, " and ", facts.texts[0]}, context.temp_allocator)
		} else {
			send.text, unmade = strings.concatenate({"task ", row.texts[1], " is ", facts.texts[0]}, context.temp_allocator)
		}
		if unmade != nil {return {}, .Store_Failed}
	}
	return send, .Ok
}

// Claims the next send. A send whose resend window ran out becomes uncertain and
// the next head is taken; expired counts those.
matrix_send_begin :: proc(store: ^Store, scope: Matrix_Scope) -> (send: Matrix_Send, found: bool, expired: int, status: Status) {
	db := store.db
	if !begin(db) {return {}, false, 0, .Store_Failed}
	for _ in 0 ..< MATRIX_EXPIRE_LIMIT {
		now := stamp(time.now())
		head, ok := query(db, HEAD_QUERY, 1, scope.room, scope.account, now)
		if !ok {return {}, false, 0, finish(db, .Store_Failed)}
		if !head.found {break}
		seq := head.integers[0]
		age, _, has_first, read := first_sent(db, seq, now)
		if !read {return {}, false, 0, finish(db, .Store_Failed)}
		if !sp.matrix_send_admit(has_first, age) {
			changed, done := execute(db, "UPDATE specialist_outbox SET state='uncertain',next_retry_at=NULL,stale_after=NULL WHERE seq=?1", seq)
			removed, removed_ok := forget_send(db, seq)
			if !done || !removed_ok || changed != 1 || removed != 1 {return {}, false, 0, finish(db, .Store_Failed)}
			expired += 1
			continue
		}
		claimed, failed := claim_send(db, seq)
		if failed != .Ok {return {}, false, 0, finish(db, failed)}
		send, found = claimed, true
		break
	}
	status = finish(db, .Ok)
	if status != .Ok {return {}, false, 0, status}
	return send, found, expired, .Ok
}

// Settles the attempt of one generation. .Delivery_Fence means that the row is no
// longer delivering at that generation; nothing is written then. retry_ms is
// used when the row stays retryable.
matrix_send_settle :: proc(store: ^Store, seq, generation: i64, outcome: sp.Send_Outcome, receipt: string, retry_ms: i64) -> (sp.Send_Next, Status) {
	db := store.db
	if !begin(db) {return .Retry, .Store_Failed}
	row, ok := query(db, "SELECT state,generation FROM specialist_outbox WHERE seq=?1", 2, seq)
	if !ok {return .Retry, finish(db, .Store_Failed)}
	if !sp.matrix_settle_admit(row.found && row.texts[0] == "delivering", row.found && row.integers[1] == generation) {
		return .Retry, finish(db, .Delivery_Fence)
	}
	now := time.now()
	age, latched, found, read := first_sent(db, seq, stamp(now))
	// begin wrote the row of this attempt.
	if !read || !found {return .Retry, finish(db, .Store_Failed)}
	next, keep_first := sp.matrix_send_next(outcome, age, latched)
	changed: int
	done: bool
	switch next {
	case .Delivered:
		changed, done = execute(db, "UPDATE specialist_outbox SET state='delivered',remote_receipt_id=?2,next_retry_at=NULL,stale_after=NULL WHERE seq=?1",
			seq, receipt)
	case .Retry:
		// Rounded up, so that a wait is never shorter than asked.
		wait := clamp(retry_ms, 0, sp.BACKOFF_MAX_MS)
		seconds := (wait + 999) / 1000
		changed, done = execute(db, "UPDATE specialist_outbox SET state='retryable_failure',next_retry_at=?2,stale_after=NULL WHERE seq=?1",
			seq, stamp(time.time_add(now, time.Duration(seconds) * time.Second)))
	case .Permanent:
		changed, done = execute(db, "UPDATE specialist_outbox SET state='permanent_failure',next_retry_at=NULL,stale_after=NULL WHERE seq=?1", seq)
	case .Uncertain:
		changed, done = execute(db, "UPDATE specialist_outbox SET state='uncertain',next_retry_at=NULL,stale_after=NULL WHERE seq=?1", seq)
	}
	if !done || changed != 1 {return .Retry, finish(db, .Store_Failed)}
	if !keep_first {
		removed, removed_ok := forget_send(db, seq)
		if !removed_ok || removed != 1 {return .Retry, finish(db, .Store_Failed)}
	}
	status := finish(db, .Ok)
	return next, status
}

when ODIN_TEST {
	// What the lane tests see and steer of one send row. No product build has it.
	Test_Send_Row :: struct {
		state, receipt: string, // temporary allocator
		generation:     i64,
	}

	test_send_row :: proc(store: ^Store, seq: i64) -> (row: Test_Send_Row, ok: bool) {
		read := query(store.db, "SELECT state,COALESCE(remote_receipt_id,''),generation FROM specialist_outbox WHERE seq=?1", 3, seq) or_return
		return {read.texts[0], read.texts[1], read.integers[2]}, read.found
	}

	// Every waiting retry is due, without waiting for its time.
	test_retries_due :: proc(store: ^Store) -> bool {
		_, ok := execute(store.db, "UPDATE specialist_outbox SET next_retry_at='2000-01-01T00:00:00Z' WHERE state='retryable_failure'")
		return ok
	}
}
