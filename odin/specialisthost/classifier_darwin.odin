package specialisthost

import sp "../specialist"
import "core:time"

@(private)
CLASSIFIER_TABLE :: "specialist_classifications"
@(private)
CLASSIFIER_DDL :: "CREATE TABLE specialist_classifications (continuation_id TEXT PRIMARY KEY NOT NULL, task_id TEXT UNIQUE NOT NULL, principal TEXT NOT NULL, body_hash TEXT NOT NULL, task_version INTEGER NOT NULL, policy TEXT NOT NULL DEFAULT '', catalog TEXT NOT NULL DEFAULT '', holder TEXT NOT NULL DEFAULT '', generation INTEGER NOT NULL DEFAULT 0, phase TEXT NOT NULL CHECK(phase IN ('pending','reserved','held','selected','status','routing_clarification','needs_clarification','unclaimed','cancelled')), reason TEXT NOT NULL DEFAULT '', selected_id TEXT, selection_pin TEXT, original_payload TEXT NOT NULL, selected_payload TEXT, source_access TEXT NOT NULL DEFAULT '', restriction TEXT NOT NULL DEFAULT '')"

// Pending intake is recorded in the transaction that authenticates the event
// and advances the Matrix cursor. Older unrouted work goes through the same
// operation after the coordinator acquires the scope's service lease.
@(private)
classifier_mark :: proc(db: rawptr, task, event: string) -> Status {
	n, ok := execute(db, "INSERT INTO specialist_classifications(continuation_id,task_id,principal,body_hash,task_version,phase,original_payload) SELECT c.id,t.task_id,t.principal,hex(t.request_hash),t.version,'pending',c.payload FROM specialist_tasks t JOIN specialist_continuations c ON c.task_id=t.task_id WHERE t.task_id=?1 AND c.id=?2 ON CONFLICT(continuation_id) DO NOTHING", task, event)
	if !ok {return .Store_Failed}
	return .Ok if n == 1 else .Conflict
}

Classifier_Work :: struct {
	task, event, principal, body, body_hash, payload: string,
	version: i64,
}

@(private = "file")
WORK_JOIN :: " FROM specialist_tasks t JOIN specialist_intake_metadata m ON m.task_id=t.task_id JOIN specialist_continuations c ON c.task_id=t.task_id AND c.id=m.source_event_id LEFT JOIN specialist_classifications a ON a.task_id=t.task_id WHERE m.account_id=?1 AND m.room_id=?2 AND m.route='work' AND t.state='queued' AND t.owner IS NULL AND CASE WHEN json_valid(c.payload) THEN json_type(c.payload)='object' AND json_type(c.payload,'$.workflow') IS NULL AND json_extract(c.payload,'$.route')='work' AND json_type(c.payload,'$.body')='text' ELSE 0 END AND NOT EXISTS(SELECT 1 FROM specialist_task_catalog_bindings b WHERE b.task_id=t.task_id) AND NOT EXISTS(SELECT 1 FROM specialist_dispatches d WHERE d.task_id=t.task_id) AND NOT EXISTS(SELECT 1 FROM specialist_continuations other WHERE other.task_id=t.task_id AND other.id<>c.id)"

@(private = "file")
WORK_FIELDS :: "SELECT t.task_id,c.id,t.principal,hex(t.request_hash),c.payload,t.version"

@(private = "file")
PENDING :: " AND (a.task_id IS NULL OR (a.phase='pending' AND a.continuation_id=c.id AND a.principal=t.principal AND a.body_hash=hex(t.request_hash) AND a.task_version=t.version AND a.original_payload=c.payload))"

// Copies one row and closes its statement. A caller owns its cursor across
// turns. Holds and other settled attempts never count against this limit.
classifier_next :: proc(store: ^Store, scope: Matrix_Scope, after: string) -> (Classifier_Work, bool, Status) {
	row, ok := query(store.db, WORK_FIELDS + WORK_JOIN + PENDING + " AND t.task_id>?3 ORDER BY t.task_id LIMIT 1",
		6, scope.account, scope.room, after)
	if !ok {return {}, false, .Store_Failed}
	return {task = row.texts[0], event = row.texts[1], principal = row.texts[2], body_hash = row.texts[3], payload = row.texts[4], version = row.integers[5]}, row.found, .Ok
}

@(private = "file")
classifier_current :: proc(db: rawptr, scope: Matrix_Scope, work: Classifier_Work, pending: bool) -> Status {
	// The current principal must still be the exact Matrix identity tuple.
	meta, ok := query(db, "SELECT actor_id,thread_id FROM specialist_intake_metadata WHERE task_id=?1 AND source_event_id=?2", 2, work.task, work.event)
	if !ok {return .Store_Failed}
	if !meta.found {return .Conflict}
	principal := deterministic_id({scope.account, meta.texts[0], scope.room, meta.texts[1]})
	if len(principal) != DIGEST_HEX {return .Store_Failed}
	if principal != work.principal || !same_request(work.body_hash, request_hash(principal, work.body)) {return .Conflict}
	CHECK :: " AND t.task_id=?3 AND c.id=?4 AND t.principal=?5 AND hex(t.request_hash)=?6 AND c.payload=?7 AND t.version=?8 AND json_extract(c.payload,'$.body')=?9"
	sql: cstring = WORK_FIELDS + WORK_JOIN + CHECK
	if pending {sql = WORK_FIELDS + WORK_JOIN + CHECK + PENDING}
	row, read := query(db, sql, 6, scope.account, scope.room, work.task, work.event, work.principal, work.body_hash, work.payload, work.version, work.body)
	if !read {return .Store_Failed}
	return .Ok if row.found else .Conflict
}

@(private)
classifier_lease :: proc(db: rawptr, lease: Lease_Claim) -> Status {
	if lease.name == "" || lease.holder == "" || lease.generation <= 0 {return .Lease_Held}
	row, ok := query(db, "SELECT 1 FROM specialist_service_leases WHERE name=?1 AND holder=?2 AND generation=?3 AND stale_after>?4",
		1, lease.name, lease.holder, lease.generation, stamp(time.now()))
	if !ok {return .Store_Failed}
	return .Ok if row.found else .Lease_Held
}

// Marks pre-existing work before catalog/provider preflight. Known pending
// rows take the same eligibility check, including cancellation and body hash.
classifier_bind :: proc(store: ^Store, scope: Matrix_Scope, work: Classifier_Work, lease: Lease_Claim) -> Status {
	db := store.db
	if !begin(db) {return .Store_Failed}
	if held := classifier_lease(db, lease); held != .Ok {return finish(db, held)}
	if current := classifier_current(db, scope, work, true); current != .Ok {return finish(db, current)}
	marked := classifier_mark(db, work.task, work.event)
	return finish(db, .Ok if marked == .Conflict else marked)
}

Classifier_Authority :: struct {
	policy, catalog: string,
}

classifier_reserve :: proc(store: ^Store, scope: Matrix_Scope, work: Classifier_Work, lease: Lease_Claim, authority: Classifier_Authority, source_access: string) -> Status {
	db := store.db
	if !begin(db) {return .Store_Failed}
	if held := classifier_lease(db, lease); held != .Ok {return finish(db, held)}
	if current := classifier_current(db, scope, work, true); current != .Ok {return finish(db, current)}
	n, ok := execute(db, "UPDATE specialist_classifications SET phase='reserved',policy=?2,catalog=?3,holder=?4,generation=?5,source_access=?6,restriction='no-tools' WHERE continuation_id=?1 AND phase='pending'",
		work.event, authority.policy, authority.catalog, lease.holder, lease.generation, source_access)
	return finish(db, .Store_Failed if !ok else .Ok if n == 1 else .Conflict)
}

Classifier_Reason :: enum {None, Admission, Provider, Invalid_Result, Authority_Changed, Indeterminate, Interrupted}

classifier_reason :: proc(reason: Classifier_Reason) -> string {
	switch reason {
	case .None: return ""
	case .Admission: return "admission_refused"
	case .Provider: return "classifier_failed"
	case .Invalid_Result: return "invalid_classifier_result"
	case .Authority_Changed: return "classifier_authority_changed"
	case .Indeterminate: return "classifier_attempt_indeterminate"
	case .Interrupted: return "classifier_interrupted"
	}
	return ""
}

Classifier_Result :: struct {
	outcome: sp.Classifier_Outcome,
	refusal: Classifier_Reason,
	id, workflow, pin: string,
}

// Completes exactly the reserved attempt (or holds a refused preflight).
// Cancellation and lease loss win. The original body is read from the
// continuation in SQL, and the response can supply only a candidate ID.
classifier_finish :: proc(store: ^Store, scope: Matrix_Scope, work: Classifier_Work, lease: Lease_Claim, authority: Classifier_Authority, result: Classifier_Result, pending := false) -> Status {
	db := store.db
	if !begin(db) {return .Store_Failed}
	if held := classifier_lease(db, lease); held != .Ok {return finish(db, held)}
	if current := classifier_current(db, scope, work, pending); current != .Ok {return finish(db, current)}
	if pending && result.refusal == .None {return finish(db, .Conflict)}
	phase, reply := "held", ""
	if result.refusal == .None {
		switch result.outcome {
		case .Selected:
			if result.id == "" || result.workflow == "" || len(result.pin) != DIGEST_HEX {return finish(db, .Conflict)}
			phase = "selected"
		case .Status:
			phase = "status"
			scope_text, read := status_text(store, work.principal)
			if read != .Ok {return finish(db, read)}
			reply = scope_text
		case .Needs_Clarification:
			phase, reply = "needs_clarification", "Please clarify what you need help with."
		case .Routing_Clarification:
			phase, reply = "routing_clarification", "Please clarify whether you want task status or new work."
		case .Unclaimed:
			phase, reply = "unclaimed", "No specialist claimed this request."
		}
	}
	n, ok := execute(db, "UPDATE specialist_classifications SET phase=?2,reason=?3,selected_id=NULLIF(?4,''),selection_pin=NULLIF(?5,''),selected_payload=CASE WHEN ?2='selected' THEN json_object('body',json_extract(original_payload,'$.body'),'workflow',?6) END WHERE continuation_id=?1 AND task_id=?7 AND principal=?8 AND body_hash=?9 AND task_version=?10 AND original_payload=?11 AND ((?12=1 AND phase='pending') OR (?12=0 AND phase='reserved' AND holder=?13 AND generation=?14 AND policy=?15 AND catalog=?16))",
		work.event, phase, classifier_reason(result.refusal), result.id, result.pin, result.workflow,
		work.task, work.principal, work.body_hash, work.version, work.payload, i64(1 if pending else 0), lease.holder, lease.generation, authority.policy, authority.catalog)
	if !ok || n != 1 {return finish(db, .Store_Failed if !ok else .Conflict)}
	if phase == "selected" {
		saved, wrote := execute(db, "UPDATE specialist_continuations SET payload=(SELECT selected_payload FROM specialist_classifications WHERE continuation_id=?1) WHERE id=?1 AND task_id=?2 AND payload=?3", work.event, work.task, work.payload)
		if !wrote || saved != 1 {return finish(db, .Store_Failed)}
	}
	if reply != "" {
		saved, wrote := execute(db, "INSERT INTO specialist_outbox(task_id,destination,payload,created_at,operation) VALUES(?1,?2,json_object('message',?3),?4,'control')",
			work.task, work.principal, reply, stamp(time.now()))
		if !wrote || saved != 1 {return finish(db, .Store_Failed)}
	}
	return finish(db, .Ok)
}

// A successor can fence a stranded reservation but cannot repeat it. Once
// intake/dispatch resumes, a cancelled or settled task stays out of both scans.
classifier_recover :: proc(store: ^Store, scope: Matrix_Scope, lease: Lease_Claim, recovered: ^int = nil) -> Status {
	db := store.db
	if !begin(db) {return .Store_Failed}
	if held := classifier_lease(db, lease); held != .Ok {return finish(db, held)}
	count, ok := execute(db, "UPDATE specialist_classifications SET phase='held',reason=?5 WHERE phase='reserved' AND (holder<>?3 OR generation<>?4) AND EXISTS(SELECT 1 FROM specialist_intake_metadata m WHERE m.task_id=specialist_classifications.task_id AND m.account_id=?1 AND m.room_id=?2 AND m.route='work' AND m.source_event_id=continuation_id)",
		scope.account, scope.room, lease.holder, lease.generation, classifier_reason(.Indeterminate))
	status := finish(db, .Ok if ok else .Store_Failed)
	if recovered != nil && status == .Ok {recovered^ = count}
	return status
}

Classifier_Selection :: struct {
	phase, reason, id, pin: string,
	authority: Classifier_Authority,
}

classifier_status :: proc(store: ^Store, task: string) -> (Classifier_Selection, Status) {
	// Read-only consumers can still open a store from before this extension.
	present, ok := query(store.db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='specialist_classifications' COLLATE NOCASE", 1)
	if !ok {return {}, .Store_Failed}
	if present.integers[0] == 0 {return {}, .Ok}
	row, read := query(store.db, "SELECT phase,reason,COALESCE(selected_id,''),COALESCE(selection_pin,''),policy,catalog FROM specialist_classifications WHERE task_id=?1", 6, task)
	if !read {return {}, .Store_Failed}
	return {row.texts[0], row.texts[1], row.texts[2], row.texts[3], {row.texts[4], row.texts[5]}}, .Ok
}

Classifier_Claim :: struct {
	scope: Matrix_Scope,
	selection: Classifier_Selection,
	payload: string,
}

@(private)
classifier_claim_check :: proc(store: ^Store, start: Dispatch_Start, lease: Lease_Claim, claim: Classifier_Claim) -> Status {
	// The extension is installed before any write-side dispatch call.
	row, ok := query(store.db, "SELECT phase FROM specialist_classifications WHERE task_id=?1", 1, start.task_id)
	if !ok {return .Store_Failed}
	if !row.found {return .Ok if claim.selection.phase == "" else .Conflict}
	if row.texts[0] != "selected" || claim.selection.phase != "selected" || claim.payload != start.payload || start.has_binding {return .Conflict}
	if held := classifier_lease(store.db, lease); held != .Ok {return held}
	selection := claim.selection
	found, read := query(store.db, "SELECT m.actor_id,m.thread_id,t.principal,a.body_hash,json_extract(c.payload,'$.body') FROM specialist_classifications a JOIN specialist_tasks t ON t.task_id=a.task_id JOIN specialist_intake_metadata m ON m.task_id=t.task_id JOIN specialist_continuations c ON c.id=a.continuation_id AND c.task_id=t.task_id WHERE t.task_id=?1 AND t.state='queued' AND t.owner IS NULL AND t.version=a.task_version AND t.principal=a.principal AND hex(t.request_hash)=a.body_hash AND m.source_event_id=a.continuation_id AND m.route='work' AND m.account_id=?2 AND m.room_id=?3 AND a.policy=?4 AND a.catalog=?5 AND a.selected_id=?6 AND a.selection_pin=?7 AND a.selected_payload=c.payload AND c.payload=?8 AND NOT EXISTS(SELECT 1 FROM specialist_continuations other WHERE other.task_id=t.task_id AND other.id<>c.id)",
		5, start.task_id, claim.scope.account, claim.scope.room, selection.authority.policy, selection.authority.catalog, selection.id, selection.pin, claim.payload)
	if !read {return .Store_Failed}
	if !found.found || found.null[4] {return .Conflict}
	principal := deterministic_id({claim.scope.account, found.texts[0], claim.scope.room, found.texts[1]})
	if len(principal) != DIGEST_HEX {return .Store_Failed}
	return .Ok if principal == found.texts[2] && same_request(found.texts[3], request_hash(principal, found.texts[4])) else .Conflict
}
