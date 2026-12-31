package specialisthost

import sp "../specialist"
import "core:time"

@(private)
TRACKER_ENROLLMENTS :: Extension{"specialist_tracker_enrollments", "table", `CREATE TABLE specialist_tracker_enrollments (
	task_id TEXT PRIMARY KEY, principal TEXT NOT NULL, owner TEXT NOT NULL, folder TEXT NOT NULL,
	host TEXT NOT NULL, account TEXT NOT NULL, tenant TEXT NOT NULL, policy TEXT NOT NULL,
	revision INTEGER NOT NULL, initial_version INTEGER NOT NULL, high_water INTEGER NOT NULL)`}

@(private)
TRACKER_EVENTS :: Extension{"specialist_tracker_events", "table", `CREATE TABLE specialist_tracker_events (
	seq INTEGER PRIMARY KEY, event_id TEXT NOT NULL UNIQUE, task_id TEXT NOT NULL,
	version INTEGER NOT NULL, operation TEXT NOT NULL, lifecycle TEXT NOT NULL, payload TEXT NOT NULL,
	state TEXT NOT NULL, generation INTEGER NOT NULL DEFAULT 0, intent TEXT UNIQUE, receipt TEXT, payload_digest TEXT,
	UNIQUE(task_id,seq))`}

@(private)
TRACKER_APPROVALS :: Extension{"specialist_tracker_approvals", "table", `CREATE TABLE specialist_tracker_approvals (
	intent TEXT PRIMARY KEY, seq INTEGER NOT NULL, confirmation TEXT NOT NULL, fingerprint TEXT NOT NULL,
	issued INTEGER NOT NULL, expires INTEGER NOT NULL, approved INTEGER NOT NULL, observed INTEGER NOT NULL,
	state TEXT NOT NULL)`}

@(private)
TRACKER_MAPPINGS :: Extension{"specialist_tracker_mappings", "table", `CREATE TABLE specialist_tracker_mappings (
	task_id TEXT PRIMARY KEY, host TEXT NOT NULL, tenant TEXT NOT NULL, folder TEXT NOT NULL,
	remote_id TEXT NOT NULL, create_event TEXT NOT NULL UNIQUE, UNIQUE(host,tenant,remote_id))`}

@(private)
TRACKER_CAPTURE :: Extension{"specialist_tracker_capture", "trigger", `CREATE TRIGGER specialist_tracker_capture AFTER INSERT ON specialist_outbox
BEGIN
	INSERT INTO specialist_tracker_events(seq,event_id,task_id,version,operation,lifecycle,payload,state)
	SELECT NEW.seq,'tracker-'||lower(hex(randomblob(16))),NEW.task_id,
	       json_extract(NEW.payload,'$.version'),NEW.operation,json_extract(NEW.payload,'$.state'),NEW.payload,
	       CASE WHEN NEW.destination=e.principal AND json_extract(NEW.payload,'$.owner')=e.owner
	             AND json_extract(NEW.payload,'$.version')-1=COALESCE(p.version,e.initial_version)
	             AND (CASE WHEN p.seq IS NULL THEN NEW.operation='ownership'
	                       ELSE NEW.operation<>'ownership' AND p.state<>'quarantined' END)
	            THEN 'pending' ELSE 'quarantined' END
	FROM specialist_tracker_enrollments e
	LEFT JOIN specialist_tracker_events p ON p.seq=(
		SELECT max(seq) FROM specialist_tracker_events WHERE task_id=NEW.task_id)
	WHERE e.task_id=NEW.task_id AND NEW.seq>e.high_water;
END`}

@(private)
TRACKER_KEEP_EVENT :: Extension{"specialist_tracker_keep_event", "trigger", `CREATE TRIGGER specialist_tracker_keep_event BEFORE DELETE ON specialist_tracker_events
WHEN OLD.state <> 'delivered' BEGIN SELECT RAISE(ABORT,'unresolved tracker evidence'); END`}

@(private)
TRACKER_KEEP_SOURCE :: Extension{"specialist_tracker_keep_source", "trigger", `CREATE TRIGGER specialist_tracker_keep_source BEFORE DELETE ON specialist_outbox
WHEN EXISTS(SELECT 1 FROM specialist_tracker_events WHERE seq=OLD.seq AND state<>'delivered')
BEGIN SELECT RAISE(ABORT,'unresolved tracker evidence'); END`}

@(private)
TRACKER_FREEZE_EVENT :: Extension{"specialist_tracker_freeze_event", "trigger", `CREATE TRIGGER specialist_tracker_freeze_event
BEFORE UPDATE OF seq,event_id,task_id,version,operation,lifecycle,payload ON specialist_tracker_events
BEGIN SELECT RAISE(ABORT,'immutable tracker event'); END`}

@(private)
TRACKER_KEEP_APPROVAL :: Extension{"specialist_tracker_keep_approval", "trigger", `CREATE TRIGGER specialist_tracker_keep_approval
BEFORE DELETE ON specialist_tracker_approvals
BEGIN SELECT RAISE(ABORT,'tracker approval evidence'); END`}

// All strings returned by this package's tracker reads borrow the temporary
// allocator. Host code retains it through a synchronous request and settlement.
Tracker_Scope :: struct {
	task, principal, folder, host, account, tenant, policy: string,
	revision: i64,
}

Tracker_Event :: struct {
	seq, version, generation: i64,
	id, operation, lifecycle, payload, state, remote: string,
	intent, confirmation, fingerprint: string,
	issued, expires, approved, observed: i64,
}

Tracker_Approval :: struct {
	intent, confirmation, fingerprint: string,
	issued, expires, approved: i64,
}

@(private)
tracker_write_begin :: proc(store: ^Store, lease: Lease_Claim) -> Status {
	db := store.db
	// Tracker claims, approvals and mapping receipts survive a power cut.
	if _, ok := execute(db, "PRAGMA synchronous=FULL"); !ok {return .Store_Failed}
	if _, ok := execute(db, "PRAGMA fullfsync=ON"); !ok {return .Store_Failed}
	if !begin(db) {return .Store_Failed}
	if held := tracker_lease_status(store, lease); held != .Ok {return finish(db, held)}
	return .Ok
}

// Tracker settlement checks expiry as well as holder and generation.
tracker_lease_status :: proc(store: ^Store, lease: Lease_Claim) -> Status {
	if lease.name == "" || lease.holder == "" || lease.generation <= 0 {return .Lease_Held}
	row, ok := query(store.db, "SELECT stale_after FROM specialist_service_leases WHERE name=?1 AND holder=?2 AND generation=?3", 1,
		lease.name, lease.holder, lease.generation)
	if !ok {return .Store_Failed}
	now := stamp(time.now())
	return .Ok if row.found && row.texts[0] >= string(now[:]) else .Lease_Held
}

tracker_enroll :: proc(store: ^Store, lease: Lease_Claim, s: Tracker_Scope, expected: i64,
                        data: rawptr, verify_now: proc(rawptr) -> i64) -> Status {
	if _, fits := sp.next_version(expected); !fits {return .Version_Conflict}
	if verify_now == nil {return .Invalid_Transition}
	if status := tracker_write_begin(store, lease); status != .Ok {return status}
	db := store.db
	task, read := query(db, `SELECT principal,version FROM specialist_tasks t
		WHERE task_id=?1 AND owner IS NULL AND state='queued'
		AND NOT EXISTS(SELECT 1 FROM specialist_outbox WHERE task_id=?1 AND operation='ownership')
		AND NOT EXISTS(SELECT 1 FROM specialist_tracker_enrollments WHERE task_id=?1)
		AND NOT EXISTS(SELECT 1 FROM specialist_tracker_mappings WHERE task_id=?1)`, 2, s.task)
	if !read {return finish(db, .Store_Failed)}
	if !task.found || task.texts[0] != s.principal {return finish(db, .Conflict)}
	if task.integers[1] != expected {return finish(db, .Version_Conflict)}
	if verify_now(data) < 0 {return finish(db, .Delivery_Fence)}
	n, ok := execute(db, `INSERT INTO specialist_tracker_enrollments
		SELECT ?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,COALESCE(max(seq),0) FROM specialist_outbox`,
		s.task, s.principal, sp.RUNNER_OWNER, s.folder, s.host, s.account, s.tenant, s.policy, s.revision, expected)
	return finish(db, .Ok if ok && n == 1 else .Store_Failed)
}

tracker_scope_status :: proc(store: ^Store, s: Tracker_Scope) -> Status {
	row, ok := query(store.db, `SELECT policy=?2 AND revision=?3 AND principal=?4 AND owner=?5 AND folder=?6
		AND host=?7 AND account=?8 AND tenant=?9 FROM specialist_tracker_enrollments WHERE task_id=?1`, 1,
		s.task, s.policy, s.revision, s.principal, sp.RUNNER_OWNER, s.folder, s.host, s.account, s.tenant)
	if !ok {return .Store_Failed}
	if !row.found {return .Not_Found}
	return .Ok if row.integers[0] == 1 else .Conflict
}

// Status includes approval expiry and uncertainty without returning the payload,
// the confirmation secret, or credentials.
tracker_status :: proc(store: ^Store, s: Tracker_Scope) -> ([dynamic]string, Status) {
	if status := tracker_scope_status(store, s); status != .Ok {return nil, status}
	rows, ok := query_texts(store.db, `SELECT json_object('eventId',e.event_id,'sequence',e.seq,'version',e.version,
		'operation',e.operation,'state',e.state,'expires',a.expires,'approvalState',a.state,'receipt',e.receipt)
		FROM specialist_tracker_events e LEFT JOIN specialist_tracker_approvals a ON a.intent=COALESCE(e.intent,(
			SELECT intent FROM specialist_tracker_approvals WHERE seq=e.seq ORDER BY rowid DESC LIMIT 1))
		WHERE e.task_id=?1 ORDER BY e.seq`, s.task)
	return rows, .Ok if ok else .Store_Failed
}

tracker_head :: proc(store: ^Store, s: Tracker_Scope) -> (Tracker_Event, Status) {
	if status := tracker_scope_status(store, s); status != .Ok {return {}, status}
	// Read the head, mapping, and approval in one SQLite snapshot. A rival
	// approval or serve may commit between separate SELECTs on this connection.
	stmt, prepared := prepare(store.db, `SELECT e.seq,e.version,e.generation,a.issued,a.expires,a.approved,a.observed,
		e.event_id,e.operation,e.state,e.lifecycle,e.payload,e.intent,m.remote_id,a.confirmation,a.fingerprint,e.payload_digest
		FROM specialist_tracker_events e
		LEFT JOIN specialist_tracker_mappings m
		ON m.task_id=e.task_id AND m.host=?2 AND m.tenant=?3 AND m.folder=?4
		LEFT JOIN specialist_tracker_approvals a ON a.intent=e.intent AND a.seq=e.seq AND a.state=e.state
		WHERE e.task_id=?1 AND e.state<>'delivered' ORDER BY e.seq LIMIT 1`, {s.task, s.host, s.tenant, s.folder})
	if !prepared {return {}, .Store_Failed}
	defer _ = finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {return {}, .Ok}
	if rc != SQLITE_ROW {return {}, .Store_Failed}
	e := Tracker_Event{
		seq = sqlite3_column_int64(stmt, 0), version = sqlite3_column_int64(stmt, 1), generation = sqlite3_column_int64(stmt, 2),
		issued = sqlite3_column_int64(stmt, 3), expires = sqlite3_column_int64(stmt, 4),
		approved = sqlite3_column_int64(stmt, 5), observed = sqlite3_column_int64(stmt, 6),
	}
	for field, i in ([?]^string{&e.id, &e.operation, &e.state, &e.lifecycle, &e.payload,
	                            &e.intent, &e.remote, &e.confirmation, &e.fingerprint}) {
		col := i32(i + 7)
		if sqlite3_column_type(stmt, col) == SQLITE_NULL {continue}
		value, copied := column_copy(stmt, col)
		if !copied {return {}, .Store_Failed}
		field^ = value
	}
	if sqlite3_column_type(stmt, 16) != SQLITE_NULL {
		digest, copied := column_copy(stmt, 16)
		if !copied {return {}, .Store_Failed}
		if !same_request(digest, request_hash("wrike-tracker-payload", e.payload)) {return {}, .Foreign_Store}
	}
	if e.intent != "" && sqlite3_column_type(stmt, 3) == SQLITE_NULL {return {}, .Store_Failed}
	return e, .Ok
}

@(private)
tracker_same_head :: proc(store: ^Store, scope: Tracker_Scope, expected: Tracker_Event) -> Status {
	current, status := tracker_head(store, scope)
	if status != .Ok {return status}
	return .Ok if current == expected && expected.seq > 0 else .Delivery_Fence
}

// A successful approval releases its control lease in the same commit. On
// failure the caller still owns cleanup of the separately acquired lease.
tracker_approve :: proc(store: ^Store, lease: Lease_Claim, scope: Tracker_Scope, expected: Tracker_Event, a: Tracker_Approval,
                         data: rawptr, verify_now: proc(rawptr) -> i64) -> Status {
	if expected.state != "pending" || a.intent == "" || a.confirmation == "" || a.fingerprint == "" ||
	   a.issued < 0 || a.issued > max(i64)-sp.TRACKER_TTL || a.expires != a.issued+sp.TRACKER_TTL ||
	   a.approved < a.issued || a.approved >= a.expires || verify_now == nil {return .Invalid_Transition}
	if status := tracker_write_begin(store, lease); status != .Ok {return status}
	db := store.db
	if status := tracker_same_head(store, scope, expected); status != .Ok {return finish(db, status)}
	now := verify_now(data)
	if now < a.approved || now >= a.expires {return finish(db, .Delivery_Fence)}
	n, ok := execute(db, `INSERT OR IGNORE INTO specialist_tracker_approvals
		VALUES(?1,?2,?3,?4,?5,?6,?7,?7,'approved')`,
		a.intent, expected.seq, a.confirmation, a.fingerprint, a.issued, a.expires, now)
	if !ok || n != 1 {return finish(db, .Conflict)}
	payload_digest := request_hash("wrike-tracker-payload", expected.payload)
	changed, saved := execute(db, "UPDATE specialist_tracker_events SET state='approved',intent=?2,payload_digest=hex(?3) WHERE seq=?1",
		expected.seq, a.intent, payload_digest[:])
	if !saved || changed != 1 {return finish(db, .Store_Failed)}
	if status := tracker_lease_status(store, lease); status != .Ok {return finish(db, status)}
	released, cleared := execute(db, `UPDATE specialist_service_leases SET holder=NULL
		WHERE name=?1 AND holder=?2 AND generation=?3`, lease.name, lease.holder, lease.generation)
	return finish(db, .Ok if cleared && released == 1 else .Store_Failed)
}

@(private)
tracker_move :: proc(db: rawptr, e: Tracker_Event, state: string, retire: bool, generation, observed: i64) -> Status {
	if e.intent != "" {
		n, ok := execute(db, "UPDATE specialist_tracker_approvals SET state=?2,observed=?3 WHERE intent=?1 AND state=?4",
			e.intent, state, observed, e.state)
		if !ok || n != 1 {return .Store_Failed}
	}
	n, ok := execute(db, `UPDATE specialist_tracker_events SET state=?2,generation=?3,
		intent=CASE WHEN ?4=1 THEN NULL ELSE intent END WHERE seq=?1 AND state=?5 AND generation=?6`,
		e.seq, "pending" if retire else state, generation, i64(1 if retire else 0), e.state, e.generation)
	return .Ok if ok && n == 1 else .Delivery_Fence
}

tracker_claim :: proc(store: ^Store, lease: Lease_Claim, scope: Tracker_Scope, e: Tracker_Event, now: i64) -> Status {
	if e.state != "approved" || now < e.observed {return .Invalid_Transition}
	if status := tracker_write_begin(store, lease); status != .Ok {return status}
	db := store.db
	if status := tracker_same_head(store, scope, e); status != .Ok {return finish(db, status)}
	if now >= e.expires {return finish(db, tracker_move(db, e, "expired", true, lease.generation, now))}
	return finish(db, tracker_move(db, e, "claimed", false, lease.generation, now))
}

// The exclusive marker callback does filesystem IO only. The writer lock
// serializes it with takeover's absence check, while the prior claim remains
// durable even if the process dies inside the callback.
Tracker_Marker :: proc(data: rawptr) -> bool

tracker_consume :: proc(store: ^Store, lease: Lease_Claim, scope: Tracker_Scope, e: Tracker_Event,
                        now: i64, data: rawptr, mark: Tracker_Marker) -> bool {
	if e.state != "claimed" || e.generation != lease.generation || now < e.observed || now >= e.expires || mark == nil {
		return false
	}
	if tracker_write_begin(store, lease) != .Ok {return false}
	db := store.db
	status := tracker_same_head(store, scope, e)
	if status == .Ok {
		status = .Delivery_Fence
		if mark(data) {
			status = tracker_lease_status(store, lease)
			if status == .Ok {status = tracker_move(db, e, "delivering", false, lease.generation, now)}
		}
	}
	return finish(db, status) == .Ok
}

tracker_recover :: proc(store: ^Store, lease: Lease_Claim, scope: Tracker_Scope, e: Tracker_Event,
                        data: rawptr, absent: Tracker_Marker) -> Status {
	if e.state != "claimed" && e.state != "delivering" {return .Invalid_Transition}
	if status := tracker_write_begin(store, lease); status != .Ok {return status}
	db := store.db
	if status := tracker_same_head(store, scope, e); status != .Ok {return finish(db, status)}
	if e.generation >= lease.generation {return finish(db, .Delivery_Fence)}
	state := "uncertain"
	if e.state == "claimed" && absent != nil && absent(data) {state = "approved"}
	return finish(db, tracker_move(db, e, state, false, lease.generation, e.observed))
}

tracker_failure :: proc(store: ^Store, lease: Lease_Claim, scope: Tracker_Scope, e: Tracker_Event, state: string) -> Status {
	switch state {
	case "pre_send_failure":
		if e.state != "uncertain" && ((e.state != "claimed" && e.state != "delivering") || e.generation != lease.generation) {return .Delivery_Fence}
	case "uncertain":
		if e.state != "pending" && e.state != "approved" && ((e.state != "delivering" && e.state != "claimed") || e.generation != lease.generation) {return .Delivery_Fence}
	case "permanent_failure":
		if e.state != "pending" && e.state != "approved" && e.state != "uncertain" && (e.state != "delivering" || e.generation != lease.generation) {return .Delivery_Fence}
	case: return .Invalid_Transition
	}
	if status := tracker_write_begin(store, lease); status != .Ok {return status}
	if status := tracker_same_head(store, scope, e); status != .Ok {return finish(store.db, status)}
	return finish(store.db, tracker_move(store.db, e, state, state == "pre_send_failure", lease.generation, e.observed))
}

tracker_delivered :: proc(store: ^Store, lease: Lease_Claim, scope: Tracker_Scope, e: Tracker_Event, id: string) -> Status {
	if id == "" || e.intent == "" ||
	   (e.state != "uncertain" && (e.state != "delivering" || e.generation != lease.generation)) {return .Delivery_Fence}
	if status := tracker_write_begin(store, lease); status != .Ok {return status}
	db := store.db
	if status := tracker_same_head(store, scope, e); status != .Ok {return finish(db, status)}
	if e.operation == "ownership" {
		n, ok := execute(db, "INSERT OR IGNORE INTO specialist_tracker_mappings VALUES(?1,?2,?3,?4,?5,?6)",
			scope.task, scope.host, scope.tenant, scope.folder, id, e.id)
		if !ok {return finish(db, .Store_Failed)}
		if n != 1 {return finish(db, .Conflict)}
	} else if e.remote != id {return finish(db, .Delivery_Fence)}
	if status := tracker_move(db, e, "delivered", false, lease.generation, e.observed); status != .Ok {
		return finish(db, status)
	}
	n, ok := execute(db, "UPDATE specialist_tracker_events SET receipt=?2 WHERE seq=?1", e.seq, id)
	return finish(db, .Ok if ok && n == 1 else .Store_Failed)
}

// The control lease can retire only an unconsumed approval. A running serve
// can claim it first, in which case the head comparison fences this operation.
tracker_expire :: proc(store: ^Store, lease: Lease_Claim, scope: Tracker_Scope, e: Tracker_Event, now: i64) -> Status {
	if e.state != "approved" || now < e.expires || now < e.observed {return .Invalid_Transition}
	if status := tracker_write_begin(store, lease); status != .Ok {return status}
	if status := tracker_same_head(store, scope, e); status != .Ok {return finish(store.db, status)}
	return finish(store.db, tracker_move(store.db, e, "expired", true, e.generation, now))
}

tracker_dispatchable :: proc(store: ^Store, s: Tracker_Scope) -> (string, Status) {
	if status := tracker_scope_status(store, s); status != .Ok {return "", status}
	row, ok := query(store.db, `SELECT COALESCE(d.dispatch_id,t.task_id)
		FROM specialist_tasks t LEFT JOIN specialist_dispatches d ON d.task_id=t.task_id
		WHERE t.task_id=?1 AND t.principal=?2 AND t.state='queued' AND (t.owner IS NULL OR t.owner=?3)
		AND (d.state IS NULL OR d.state='prepared') AND EXISTS(SELECT 1 FROM specialist_continuations c
			WHERE c.task_id=t.task_id AND CASE WHEN json_valid(c.payload) THEN json_type(c.payload,'$.workflow')='text' ELSE 0 END)`,
		1, s.task, s.principal, sp.RUNNER_OWNER)
	return row.texts[0], .Ok if ok else .Store_Failed
}

tracker_settle_cancelled :: proc(store: ^Store, s: Tracker_Scope) -> Status {
	if status := tracker_scope_status(store, s); status != .Ok {return status}
	_, status := settle_one(store, s.task)
	return status
}
