#+build darwin
package runhost

import "core:crypto/sha2"
import tr "../taskreconcile"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

// A confirmed duplicate returns its real session ID and no custody. On
// .Unknown reopen and look up the exact binding. Never activate by lookup.
// The caller must keep the source head and receipt lock held during this call.
inbound_admit :: proc(store: ^Inbound_Store, binding: Inbound_Binding, gate: Inbound_Admission, at: tr.Instant, custody: ^Inbound_Custody) -> (Inbound_ID, Inbound_Status) {
	if custody.store != nil || !inbound_binding_valid(binding) || gate.reserve == nil || gate.current == nil || at.seconds < 0 ||
	   !inbound_current(store) || !gate.current(gate.user, binding) {return {}, .Denied}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return {}, .Unavailable}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	db, opened := inbound_connect(store, a)
	if opened != .Committed {return {}, opened}
	id, lock, status := inbound_admit_db(store, db, binding, gate, at, a)
	if sqlite3_close(db) != 0 {
		_ = inbound_close_fd(lock)
		return {}, .Unknown
	}
	if status == .Committed {
		custody^ = {store = store, lock = lock, id = id}
	} else if !inbound_close_fd(lock) {
		return {}, .Unknown
	}
	return id, status
}

@(private)
inbound_admit_db :: proc(store: ^Inbound_Store, db: rawptr, b: Inbound_Binding, gate: Inbound_Admission, at: tr.Instant, a: mem.Allocator) -> (Inbound_ID, i32, Inbound_Status) {
	encoded, valid := inbound_binding_json(db, b, a)
	if !valid || encoded == "" {return {}, -1, .Denied}
	prior, found := inbound_lookup(db, b, encoded, a)
	if found != .No_Effect {return prior, -1, found}
	id := inbound_new_id()
	reserved := gate.reserve(gate.user, id)
	#partial switch reserved {
	case .Committed:
	case .Busy, .Quota, .Denied: return {}, -1, reserved
	case: return {}, -1, .Unavailable
	}
	fd, locked := inbound_session_lock(store, id, true)
	if locked != .Committed {return {}, -1, locked}
	settled, status := inbound_admit_locked(store, db, id, fd, b, encoded, gate, at, a)
	if status != .Committed && status != .Unknown && !inbound_discard_lock(store, id, fd) {
		return {}, fd, .Unknown
	}
	return settled, fd, status
}

@(private)
inbound_admit_locked :: proc(store: ^Inbound_Store, db: rawptr, id: Inbound_ID, fd: i32,
	b: Inbound_Binding, encoded: string, gate: Inbound_Admission, at: tr.Instant, a: mem.Allocator) -> (Inbound_ID, Inbound_Status) {
	if !gate.current(gate.user, b) || !inbound_lock_current(store, id, fd) {return {}, .Denied}
	if !task_write(db, "BEGIN IMMEDIATE") {return {}, inbound_sql_status(db)}
	prior, found := inbound_lookup(db, b, encoded, a)
	if found != .No_Effect {return prior, inbound_end(store, db, false, found)}
	count, counted := inbound_claim_count(db, b.key.origin)
	if !counted || count < 0 || count > INBOUND_CLAIM_LIMIT || !inbound_prune(db, b.key.origin, at, count) {
		return {}, inbound_end(store, db, false, .Unavailable)
	}
	count, counted = inbound_claim_count(db, b.key.origin)
	if !counted || count < 0 {return {}, inbound_end(store, db, false, .Unavailable)}
	if count >= INBOUND_CLAIM_LIMIT {return {}, inbound_end(store, db, false, .Quota)}
	session := id
	written := inbound_publish(db, inbound_session_id(&session), b, encoded, at)
	after, verified := inbound_claim_count(db, b.key.origin)
	written = written && verified && after == count + 1
	if !written || !gate.current(gate.user, b) {
		return {}, inbound_end(store, db, false, .Unavailable if !written else .Denied)
	}
	// Retention and the neighbor insertion share this transaction and target.
	status := inbound_end(store, db, inbound_lock_current(store, id, fd), .Denied, .Admission, b.key)
	return id if status == .Committed else {}, status
}

@(private)
inbound_bound :: proc(db: rawptr, id: string, binding: Inbound_Binding, a: mem.Allocator) -> bool {
	encoded, valid := inbound_binding_json(db, binding, a)
	if !valid || encoded == "" {return false}
	found, status := inbound_lookup(db, binding, encoded, a, false)
	return status == .Duplicate && inbound_session_id(&found) == id
}

@(private)
inbound_history_room :: proc(run: ^Recovery_Run, payload: string, replace_last := false) -> bool {
	total := len(run.header) + len(payload) + 4096 // headers, digests and owner
	recorded := run.record.payloads
	if replace_last && len(recorded) != 0 {recorded = recorded[:len(recorded)-1]}
	for bytes in recorded {
		total += len(bytes) + 64
		if total > 64 * 1024 * 1024 {return false}
	}
	return total <= 64 * 1024 * 1024
}

@(private)
inbound_change_header :: proc(run: ^Recovery_Run, status, failure, next: string, at: tr.Instant, payload := "", replace_last := false) -> bool {
	prior := run.record.payloads
	if replace_last {
		if payload == "" || len(prior) == 0 {return false}
		prior = prior[:len(prior)-1]
	}
	if !inbound_history_room(run, payload, replace_last) || len(prior) > INBOUND_STEP_LIMIT ||
	   (payload != "" && len(prior) == INBOUND_STEP_LIMIT) {return false}
	old, valid := json_field(run.header, "updatedAt", run.a)
	if !valid {return false}
	last, parsed := tr.parse_rfc3339(old.text)
	if !parsed || tr.before(at, last) {return false}
	stamp: [tr.TIMESTAMP_BYTES]u8
	now := tr.format_rfc3339(at, .Auto, &stamp)
	if now == "" {return false}
	hash: sha2.Context_256
	sum: [32]u8
	witness: [64]u8
	sha2.init_256(&hash)
	sha2.update(&hash, {'['})
	for bytes, i in prior {
		if i > 0 {sha2.update(&hash, {','})}
		sha2.update(&hash, transmute([]u8)bytes)
	}
	count := len(prior)
	if payload != "" {
		if count > 0 {sha2.update(&hash, {','})}
		sha2.update(&hash, transmute([]u8)payload)
		count += 1
		digest := inbound_digest(payload)
		if !task_write(run.db, "INSERT OR IGNORE INTO workflow_runtime_payloads(root_session_id,sha256,payload) VALUES(?1,?2,?3)", {run.id,string(digest[:]),transmute([]u8)payload}) {return false}
		matching :: cstring(`SELECT count(*) FROM workflow_runtime_payloads WHERE root_session_id=?1 AND sha256=?2 AND payload=?3`)
		exists := task_count(run.db, matching, {run.id,string(digest[:]),transmute([]u8)payload}) or_return
		if exists != 1 {return false}
		if replace_last {
			previous := inbound_digest(run.record.payloads[len(prior)])
			if !task_write(run.db, `UPDATE workflow_runtime_executions SET payload_sha256=?3
				WHERE session_id=?1 AND ordinal=?2 AND root_session_id=?1 AND payload_sha256=?4`,
				{run.id,i64(count-1),string(digest[:]),string(previous[:])}, 1) {return false}
		} else if !task_write(run.db, "INSERT INTO workflow_runtime_executions(session_id,ordinal,root_session_id,payload_sha256) VALUES(?1,?2,?1,?3)",
			{run.id,i64(count-1),string(digest[:])}, 1) {return false}
	}
	sha2.update(&hash, {']'})
	sha2.final(&hash, sum[:])
	inbound_hex_into(sum[:], witness[:])
	return task_write(run.db, `UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.status',?3,
		'$.failureKind',NULLIF(?4,''),'$.currentStepId',COALESCE(NULLIF(?5,''),json_extract(header_json,'$.currentStepId')),
		'$.updatedAt',?6,'$._rielaExecutionCount',?7,'$._rielaExecutionWitness',?8)
		WHERE session_id=?1 AND header_json=?2`, {run.id,run.header,status,failure,next,now,i64(count),string(witness[:])}, 1)
}

Inbound_Step :: struct {
	step, node: string,
	input, output: string, // compact JSON objects
}

@(private)
inbound_payload :: proc(run: ^Recovery_Run, step: Inbound_Step, at: tr.Instant, failure := "") -> (value: string, ok: bool) {
	if !inbound_id_text(step.step) || !inbound_id_text(step.node) ||
	   len(step.input) > INBOUND_VALUE_LIMIT || len(step.output) > INBOUND_VALUE_LIMIT {return "", false}
	stamp: [tr.TIMESTAMP_BYTES]u8
	now := tr.format_rfc3339(at, .Auto, &stamp)
	compact := inbound_value(run.db, "SELECT json(?1) WHERE json_valid(?1) AND json_type(?1)='object'", {step.output}, run.a) or_return
	if compact == "" {return "", false}
	digest := inbound_digest(compact)
	return inbound_value(run.db, `SELECT json_object('executionId',?1||':'||?2||'.1','stepId',?2,'nodeId',?3,
		'status',CASE WHEN ?8='' THEN 'completed' ELSE 'failed' END,'backend','local','attempt',1,
		'startedAt',?4,'completedAt',?4,'acceptedOutput',CASE WHEN ?8='' THEN json(?6) ELSE NULL END,
		'failureKind',NULLIF(?8,''),'outputDigest',CASE WHEN ?8='' THEN ?7 ELSE NULL END,
		'inputSnapshot',json(?5),'metadata',json('{}'),'durationMs',0,'tokens',0,'cost',0)
		WHERE json_valid(?5) AND json_type(?5)='object' AND json_valid(?6) AND json_type(?6)='object'`,
		{run.id,step.step,step.node,now,step.input,compact,string(digest[:]),failure}, run.a)
}

@(private)
inbound_pending :: proc(db: rawptr, id, phase: string) -> bool {
	n, ok := task_count(db, `SELECT count(*) FROM workflow_inbound_receipt_state r JOIN workflow_inbound_bindings b USING(session_id)
		JOIN workflow_session_claims c USING(session_id) WHERE r.session_id=?1 AND
		(r.origin,r.workflow,r.receipt)=(b.origin,b.workflow,b.receipt) AND r.outcome='pending' AND r.terminal_at IS NULL AND
		c.generation='1' AND c.phase=?2 AND c.owner='local:owner' AND
		NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs p WHERE p.session_id=r.session_id)
		AND NOT EXISTS(SELECT 1 FROM workflow_session_claims x WHERE x.session_id=r.session_id AND x.generation<>'1')`, {id,phase})
	return ok && n == 1
}

Inbound_Progress :: struct {
	user: rawptr,
	// Receives the real committed session and must verify the exact synced
	// projection. Recovery only uses this hook and can run after revocation.
	projected: proc(user: rawptr, binding: Inbound_Binding, id: Inbound_ID) -> bool,
	current: Inbound_Authority,
}

// Only call after dropping the receipt log lock. No exchange runs here.
inbound_activate :: proc(c: ^Inbound_Custody, b: Inbound_Binding, gate: Inbound_Progress, at: tr.Instant) -> Inbound_Status {
	if c.store == nil || gate.projected == nil || gate.current == nil || !inbound_lock_current(c.store, c.id, c.lock) ||
	   !gate.projected(gate.user, b, c.id) || !gate.current(gate.user, b) {return .Denied}
	return inbound_progress(c, b, {}, "", at, true)
}

// Record one completed data step. Execution of the checked data graph belongs
// to the pinned dispatcher. It supplies the next declared step.
inbound_record :: proc(c: ^Inbound_Custody, b: Inbound_Binding, step: Inbound_Step, next: string, at: tr.Instant) -> Inbound_Status {
	if !inbound_id_text(next) || step.step == next || step.step == b.worker_step {return .Denied}
	return inbound_progress(c, b, step, next, at, false)
}

@(private)
inbound_progress :: proc(c: ^Inbound_Custody, b: Inbound_Binding, step: Inbound_Step, next: string, at: tr.Instant, activate: bool) -> Inbound_Status {
	if c.store == nil || !inbound_lock_current(c.store, c.id, c.lock) || !inbound_binding_valid(b) {return .Denied}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return .Unavailable}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	db, opened := inbound_connect(c.store, a)
	if opened != .Committed {return opened}
	result: Inbound_Status
	if task_write(db, "BEGIN IMMEDIATE") {
		target := Inbound_Transaction.Activation if activate else .None
		result = inbound_end(c.store, db, inbound_progress_db(c, db, b, step, next, at, activate, a) &&
			inbound_lock_current(c.store, c.id, c.lock), .Conflict, target, b.key)
	} else {
		result = inbound_sql_status(db)
	}
	return result if sqlite3_close(db) == 0 else .Unknown
}

@(private)
inbound_progress_db :: proc(c: ^Inbound_Custody, db: rawptr, b: Inbound_Binding, step: Inbound_Step, next: string, at: tr.Instant, activate: bool, a: mem.Allocator) -> bool {
	id := inbound_session_id(&c.id)
	if !inbound_bound(db, id, b, a) || !inbound_pending(db, id, "reserved" if activate else "active") {return false}
	run := load_run(db, id, a) or_return
	state := status_in(&run) or_return
	if activate {
		return state == .Created && len(run.record.payloads) == 0 &&
			task_write(db, "UPDATE workflow_session_claims SET phase='active' WHERE session_id=?1 AND generation='1' AND phase='reserved'", {id}, 1) &&
			inbound_change_header(&run, "running", "", "", at)
	}
	current := json_field(run.header, "currentStepId", a) or_return
	if state != .Running || current.text != step.step || len(run.record.payloads) >= INBOUND_STEP_LIMIT - 1 {return false}
	payload := inbound_payload(&run, step, at) or_return
	return payload != "" && inbound_change_header(&run, "running", "", next, at, payload)
}

Inbound_Effect :: struct {
	step, node, input: string,
	text: string, // exact rendered text, after template and fallback processing
}

Inbound_Ticket :: struct {
	session: Inbound_ID,
	attempt: Inbound_ID, // one globally unique attempt per session
	generation: i64,
	binding: Inbound_Binding,
	text: string,
}

Inbound_Observation :: enum {Unknown, Confirmed, Refused}
Inbound_Completion :: struct {
	session, attempt: Inbound_ID,
	generation: i64,
	observation: Inbound_Observation,
}
Inbound_Issue :: struct {
	user: rawptr,
	current: Inbound_Authority,
	// Send once, under the serve owner's issue gate. The connector rechecks
	// cancellation at admission and the final transport write boundary.
	send_once: proc(user: rawptr, ticket: Inbound_Ticket) -> Inbound_Completion,
	clock: proc(user: rawptr) -> tr.Instant,
}

// Exactly one committed fence can call send_once. It is synchronous, with
// neither a SQLite transaction nor a log lock held while the connector runs.
inbound_send :: proc(c: ^Inbound_Custody, b: Inbound_Binding, effect: Inbound_Effect, io: Inbound_Issue, at: tr.Instant) -> Inbound_Status {
	if c.store == nil || io.current == nil || io.send_once == nil || !inbound_binding_valid(b) ||
	   effect.step != b.worker_step || effect.node != b.worker_node || !inbound_effect_valid(b.platform, effect) || !inbound_lock_current(c.store, c.id, c.lock) || !io.current(io.user, b) {return .Denied}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return .Unavailable}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	db, opened := inbound_connect(c.store, a)
	if opened != .Committed {return opened}
	status: Inbound_Status
	if task_write(db, "BEGIN IMMEDIATE") {
		status = inbound_end(c.store, db, inbound_fence(c, db, b, effect, at, a) && io.current(io.user, b) &&
			inbound_lock_current(c.store, c.id, c.lock), .Conflict, .Fence, b.key)
	} else {
		status = inbound_sql_status(db)
	}
	if sqlite3_close(db) != 0 {return .Unknown}
	if status != .Committed {return status}

	observation: Inbound_Observation
	if inbound_lock_current(c.store, c.id, c.lock) && io.current(io.user, b) {
		completion := io.send_once(io.user, {c.id,c.id,1,b,effect.text})
		if completion.session == c.id && completion.attempt == c.id && completion.generation == 1 {
			observation = completion.observation
		}
	}
	finished := tr.from_unix_nanos(time.time_to_unix_nano(time.now()))
	if io.clock != nil {finished = io.clock(io.user)}
	if tr.before(finished, at) {finished = at}
	return inbound_settle(c, b, observation, finished)
}

@(private)
inbound_effect_valid :: proc(platform: Inbound_Platform, effect: Inbound_Effect) -> bool {
	if len(effect.text) == 0 || len(effect.text) > 4096 || !utf8.valid_string(effect.text) ||
	   strings.trim_space(effect.text) == "" || !inbound_id_text(effect.step) || !inbound_id_text(effect.node) {return false}
	if platform == .Discord {
		characters := 0
		for _ in effect.text {
			characters += 1
		}
		return characters <= 2000
	}
	return true
}

@(private)
inbound_fence :: proc(c: ^Inbound_Custody, db: rawptr, b: Inbound_Binding, effect: Inbound_Effect, at: tr.Instant, a: mem.Allocator) -> bool {
	id := inbound_session_id(&c.id)
	if !inbound_bound(db, id, b, a) || !inbound_pending(db, id, "active") {return false}
	run := load_run(db, id, a) or_return
	state := status_in(&run) or_return
	current := json_field(run.header, "currentStepId", a) or_return
	if state != .Running || current.text != effect.step || len(run.record.payloads) >= INBOUND_STEP_LIMIT {return false}
	if len(effect.input) > INBOUND_VALUE_LIMIT {return false}
	output := inbound_value(db, `SELECT json_object('when',json_patch(
			(SELECT json_group_object(key,json(CASE type WHEN 'true' THEN 'true' ELSE 'false' END))
			 FROM json_each(?1) WHERE type IN ('true','false') AND key<>'always'),json('{"always":true}')),
		'payload',json_object('status','ok','addon','noko/chat-reply-worker','text',?2,'replyText',?2,'always',json('true')))
		WHERE json_valid(?1) AND json_type(?1)='object'`, {effect.input,effect.text}, a) or_return
	projected := inbound_payload(&run, {effect.step,effect.node,effect.input,output}, at) or_return
	if output == "" || projected == "" || !inbound_history_room(&run, projected) {return false}
	running := inbound_value(db, `SELECT json_set(?1,'$.status','running','$.completedAt',NULL,
		'$.acceptedOutput',NULL,'$.outputDigest',NULL)`, {projected}, a) or_return
	if running == "" || !inbound_change_header(&run, "running", "", "", at, running) {return false}
	return task_write(db, "INSERT INTO workflow_attempt_proofs(session_id,attempt_id,owner,settled) VALUES(?1,?1,'local:owner',0)", {id}, 1) &&
		task_write(db, `INSERT INTO workflow_inbound_attempts(session_id,attempt,generation,ordinal,step,node,text,input,output,issued_at,result)
			VALUES(?1,?1,'1',?2,?3,?4,?5,?6,?7,?8,'uncertain')`,
			{id,i64(len(run.record.payloads)),effect.step,effect.node,effect.text,effect.input,output,at.seconds}, 1) &&
		task_write(db, `UPDATE workflow_session_claims SET execution_id=?1||':'||?2||'.1'
			WHERE session_id=?1 AND generation='1' AND phase='active' AND execution_id IS NULL`, {id,effect.step}, 1) &&
		task_write(db, `UPDATE workflow_inbound_receipt_state SET outcome='uncertain' WHERE
			(origin,workflow,receipt,session_id)=(?1,?2,?3,?4) AND outcome='pending' AND terminal_at IS NULL AND
			EXISTS (SELECT 1 FROM workflow_session_claims WHERE session_id=?4 AND generation='1' AND phase='active') AND
			EXISTS (SELECT 1 FROM workflow_inbound_attempts WHERE session_id=?4 AND attempt=?4 AND generation='1')`,
			{b.key.origin,b.key.workflow,b.key.receipt,id}, 1)
}
