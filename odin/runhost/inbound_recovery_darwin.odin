#+build darwin
package runhost

import tr "../taskreconcile"
import "core:mem"
import "core:mem/virtual"

@(private)
Inbound_Row :: struct {
	outcome, phase, attempt, terminal: string,
}

@(private)
inbound_row :: proc(db: rawptr, id: string, a: mem.Allocator) -> (row: Inbound_Row, ok: bool) {
	data := inbound_value(db, `SELECT r.outcome||':'||c.phase||':'||COALESCE(a.result,'none')||':'||
		CASE WHEN r.terminal_at IS NULL THEN 'open' ELSE 'ended' END
		FROM workflow_inbound_bindings b JOIN workflow_inbound_receipt_state r
			ON (b.origin,b.workflow,b.receipt,b.session_id)=(r.origin,r.workflow,r.receipt,r.session_id)
		JOIN workflow_session_claims c ON c.session_id=b.session_id AND c.generation='1' AND c.owner='local:owner'
		JOIN workflow_execution_admissions d ON d.session_id=b.session_id AND d.version=1 AND CAST(d.admission_json AS TEXT)=b.binding
		JOIN workflow_execution_owners o ON o.session_id=b.session_id AND o.owner='local:owner' AND o.workflow_name=b.workflow
		JOIN workflow_claim_protocol g ON g.session_id=b.session_id AND g.version=1
		LEFT JOIN workflow_inbound_attempts a ON a.session_id=b.session_id
		LEFT JOIN workflow_attempt_proofs p ON (p.session_id,p.attempt_id)=(a.session_id,a.attempt)
		WHERE b.session_id=?1 AND NOT EXISTS (SELECT 1 FROM workflow_session_claims x WHERE x.session_id=?1 AND x.generation<>'1')
		AND ((a.session_id IS NULL AND c.execution_id IS NULL AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs x WHERE x.session_id=?1))
			OR (a.attempt=?1 AND a.generation='1' AND c.execution_id=a.session_id||':'||a.step||'.1' AND p.owner='local:owner' AND p.settled=(a.result<>'uncertain')
				AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs x WHERE x.session_id=?1 AND x.attempt_id<>a.attempt)))`, {id}, a) or_return
	start := 0
	fields := [4]^string{&row.outcome,&row.phase,&row.attempt,&row.terminal}
	index := 0
	for byte, i in data {
		if byte != ':' {continue}
		if index >= 3 {return {}, false}
		fields[index]^ = data[start:i]
		start, index = i + 1, index + 1
	}
	if index != 3 {return {}, false}
	row.terminal = data[start:]
	return row, true
}

// A duplicate is eligible for projection only if the database has intact
// custody and history. A mismatched projection must hold the source head.
@(private)
inbound_recoverable :: proc(db: rawptr, id: string, a: mem.Allocator) -> bool {
	row := inbound_row(db, id, a) or_return
	run := load_run(db, id, a) or_return
	status := status_in(&run) or_return
	if row.terminal == "ended" && row.phase == "released" {
		return row.outcome == "no_effect" && row.attempt == "none" && status == .Failed ||
			row.outcome == "delivered" && row.attempt == "delivered" && status == .Completed ||
			row.outcome == "rejected" && row.attempt == "rejected" && status == .Failed ||
			row.outcome == "uncertain" && row.attempt == "uncertain" && status == .Failed
	}
	if row.terminal != "open" {return false}
	switch row.outcome {
	case "pending":
		return row.attempt == "none" && (row.phase == "reserved" && status == .Created && len(run.record.payloads) == 0 ||
			row.phase == "active" && status == .Running)
	case "uncertain":
		return row.attempt == "uncertain" && row.phase == "active" && status == .Running
	}
	return false
}

// Find the exact already committed session, without gaining custody. E uses
// the result to repair the log projection and only then calls inbound_recover.
// .No_Effect here means no committed claim was found.
inbound_find :: proc(store: ^Inbound_Store, binding: Inbound_Binding) -> (Inbound_ID, Inbound_Status) {
	if !inbound_binding_valid(binding) {return {}, .Denied}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return {}, .Unavailable}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	db, opened := inbound_connect(store, a)
	if opened != .Committed {return {}, opened}
	encoded, ok := inbound_binding_json(db, binding, a)
	id: Inbound_ID
	result := Inbound_Status.Denied
	if ok && encoded != "" {id, result = inbound_lookup(db, binding, encoded, a)}
	if sqlite3_close(db) != 0 {return {}, .Unknown}
	if !inbound_current(store) {return {}, .Unavailable}
	return id if result == .Duplicate else {}, result
}

// A restart must furnish the key and witness stored with the original
// pending event. A read or recovery is never a path to fresh custody.
Inbound_Recovery :: struct {
	key: Inbound_Key,
	witness: Inbound_Witness,
}

Inbound_Projection :: struct {
	user: rawptr,
	projected: proc(user: rawptr, key: Inbound_Key, id: Inbound_ID, witness: Inbound_Witness) -> bool,
}

inbound_find_pending :: proc(store: ^Inbound_Store, pending: Inbound_Recovery) -> (Inbound_ID, Inbound_Status) {
	if !inbound_recovery_valid(pending) {return {}, .Denied}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return {}, .Unavailable}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	db, opened := inbound_connect(store, a)
	if opened != .Committed {return {}, opened}
	key := pending.key
	witness := pending.witness
	found, ok := inbound_value(db, `SELECT CASE WHEN (b.origin,b.workflow,b.receipt)=(r.origin,r.workflow,r.receipt)
		AND b.witness=?4 THEN b.session_id ELSE '-' END FROM workflow_inbound_receipts r
		LEFT JOIN workflow_inbound_receipt_state s USING(origin,workflow,receipt)
		LEFT JOIN workflow_inbound_bindings b USING(session_id) WHERE (r.origin,r.workflow,r.receipt)=(?1,?2,?3)`,
		{key.origin,key.workflow,key.receipt,string(witness[:])}, a)
	result := inbound_sql_status(db)
	id: Inbound_ID
	if ok {
		switch {
		case found == "": result = .No_Effect
		case len(found) != len(id.value) || found[:8] != "session-" || !inbound_hex_text(found[8:], 32): result = .Conflict
		case:
			copy(id.value[:], found)
			result = .Duplicate if inbound_recoverable(db, found, a) else .Conflict
		}
	}
	if sqlite3_close(db) != 0 {return {}, .Unknown}
	if !inbound_current(store) {return {}, .Unavailable}
	return id if result == .Duplicate else {}, result
}

@(private)
inbound_recovery_valid :: proc(pending: Inbound_Recovery) -> bool {
	witness := pending.witness
	key := pending.key
	return inbound_id_text(key.workflow) && inbound_id_text(key.receipt) &&
		len(key.origin) == 33 + len(key.workflow) && inbound_hex_text(key.origin[:32], 32) &&
		key.origin[32] == '/' && key.origin[33:] == key.workflow && inbound_hex_text(string(witness[:]), 64)
}

// Recover exclusively after a verified log projection, with no log lock held.
// A missing or changed grant can still permit terminal recovery using the
// pending event's durable witness, without reconstructing live authority.
inbound_recover :: proc(store: ^Inbound_Store, id: Inbound_ID, pending: Inbound_Recovery, projection: Inbound_Projection, at: tr.Instant) -> Inbound_Status {
	if !inbound_recovery_valid(pending) || projection.projected == nil || !inbound_current(store) {return .Denied}
	session := id
	text := inbound_session_id(&session)
	if text[:8] != "session-" || !inbound_hex_text(text[8:], 32) ||
	   !projection.projected(projection.user, pending.key, id, pending.witness) {return .Denied}
	lock, locked := inbound_session_lock(store, id)
	if locked != .Committed {return locked}
	result := inbound_finalize(store, id, lock, pending, .Unknown, at, .Orphan)
	return result if inbound_close_fd(lock) else .Unknown
}

// Explicit terminal no-send path for a live owner whose preparation or
// authority failed. Only exact pending work with no attempt or proof can be
// abandoned. Call after the log projection is synced.
inbound_abandon :: proc(c: ^Inbound_Custody, b: Inbound_Binding, projection: Inbound_Progress, at: tr.Instant) -> Inbound_Status {
	if c.store == nil || projection.projected == nil || !projection.projected(projection.user, b, c.id) {return .Denied}
	witness, valid := inbound_binding_witness(b)
	if !valid {return .Denied}
	return inbound_finalize(c.store, c.id, c.lock, {b.key,witness}, .Unknown, at, .Live_Abandon, b)
}

@(private)
inbound_settle :: proc(c: ^Inbound_Custody, b: Inbound_Binding, observation: Inbound_Observation, at: tr.Instant) -> Inbound_Status {
	return inbound_finalize(c.store, c.id, c.lock, {b.key,inbound_witness_of(b)}, observation, at, .Observation)
}

@(private)
Inbound_Finalize_Mode :: enum {Observation, Orphan, Live_Abandon}

@(private)
inbound_finalize :: proc(store: ^Inbound_Store, session: Inbound_ID, lock: i32, pending: Inbound_Recovery,
	observation: Inbound_Observation, at: tr.Instant, mode: Inbound_Finalize_Mode, live_binding: Inbound_Binding = {}) -> Inbound_Status {
	if !inbound_recovery_valid(pending) || !inbound_lock_current(store, session, lock) {return .Denied}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return .Unavailable}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	db, opened := inbound_connect(store, a)
	if opened != .Committed {return opened}
	result: Inbound_Status
	if task_write(db, "BEGIN IMMEDIATE") {
		owned_id := session
		id := inbound_session_id(&owned_id)
		changed := false
		outcome := inbound_finalize_db(db, id, pending, observation, at, mode, live_binding, &changed, a)
		ok := outcome == .No_Effect || outcome == .Uncertain || outcome == .Delivered || outcome == .Rejected
		target: Inbound_Transaction
		switch mode {
		case .Observation: target = .Settlement
		case .Orphan: target = .Recovery
		case .Live_Abandon: target = .Abandon
		}
		if !changed {target = .None}
		status := inbound_end(store, db, ok && inbound_lock_current(store, session, lock), .Unavailable if ok else outcome, target, pending.key)
		result = outcome if status == .Committed else status
	} else {
		result = inbound_sql_status(db)
	}
	return result if sqlite3_close(db) == 0 else .Unknown
}

@(private)
inbound_finalize_db :: proc(db: rawptr, id: string, pending: Inbound_Recovery, observation: Inbound_Observation,
	at: tr.Instant, mode: Inbound_Finalize_Mode, live_binding: Inbound_Binding, changed: ^bool, a: mem.Allocator) -> Inbound_Status {
	key := pending.key
	witness := pending.witness
	refusal := Inbound_Status.Denied if mode == .Live_Abandon else .Conflict
	exact, read := task_count(db, "SELECT count(*) FROM workflow_inbound_bindings WHERE (session_id,origin,workflow,receipt,witness)=(?1,?2,?3,?4,?5)",
		{id,key.origin,key.workflow,key.receipt,string(witness[:])})
	if !read || exact != 1 {return refusal}
	row, checked := inbound_row(db, id, a)
	if !checked {return refusal}
	if mode == .Live_Abandon && (row.terminal != "open" || row.outcome != "pending" || row.attempt != "none" ||
	   !inbound_bound(db, id, live_binding, a)) {
		return .Denied
	}
	run, loaded := load_run(db, id, a)
	if !loaded {return refusal}
	status, known := status_in(&run)
	if !known {return refusal}

	if row.terminal == "ended" {
		if mode != .Orphan || row.phase != "released" {return .Conflict}
		switch row.outcome {
		case "no_effect":
			if status == .Failed && row.attempt == "none" {return .No_Effect}
		case "delivered":
			if status == .Completed && row.attempt == "delivered" {return .Delivered}
		case "rejected":
			if status == .Failed && row.attempt == "rejected" {return .Rejected}
		case "uncertain":
			if status == .Failed && row.attempt == "uncertain" {return .Uncertain}
		}
		return .Conflict
	}

	outcome, failure, terminal := "no_effect", "interrupted", "failed"
	result := Inbound_Status.No_Effect
	payload := ""
	if row.outcome == "pending" {
		// The claim, verified history and absence of every proof establish no send.
		if mode == .Observation || row.terminal != "open" || row.attempt != "none" || !inbound_pending(db, id, row.phase) ||
		   !((row.phase == "reserved" && status == .Created && len(run.record.payloads) == 0) ||
		     (row.phase == "active" && status == .Running)) {return refusal}
	} else if row.outcome == "uncertain" && row.attempt == "uncertain" && row.phase == "active" && status == .Running {
		outcome, result = "uncertain", .Uncertain
		if mode == .Observation {
			switch observation {
			case .Unknown:
			case .Confirmed: outcome, failure, terminal, result = "delivered", "", "completed", .Delivered
			case .Refused: outcome, failure, result = "rejected", "stepFailed", .Rejected
			}
		}
		current, found := json_field(run.header, "currentStepId", a)
		if !found {return .Conflict}
		payload, checked = inbound_attempt_payload(&run, current.text, at, failure)
		if !checked || payload == "" {return .Conflict}
		if result == .Delivered || result == .Rejected {
			if !task_write(db, `UPDATE workflow_inbound_attempts SET result=?2
				WHERE session_id=?1 AND attempt=?1 AND generation='1' AND result='uncertain'`, {id,outcome}, 1) ||
			   !task_write(db, `UPDATE workflow_attempt_proofs SET settled=1
				WHERE session_id=?1 AND attempt_id=?1 AND owner='local:owner' AND settled=0`, {id}, 1) {return .Conflict}
		}
	} else {
		return .Conflict
	}

	if !inbound_change_header(&run, terminal, failure, "", at, payload, payload != "") ||
	   !task_write(db, `UPDATE workflow_inbound_receipt_state SET outcome=?6,terminal_at=?7,
		delivered_at=CASE WHEN ?6='delivered' THEN ?7 ELSE NULL END
		WHERE (origin,workflow,receipt,session_id)=(?1,?2,?3,?4) AND outcome=?5 AND terminal_at IS NULL AND created_at<=?7`,
		{key.origin,key.workflow,key.receipt,id,row.outcome,outcome,at.seconds}, 1) ||
	   !task_write(db, "UPDATE workflow_session_claims SET phase='released' WHERE session_id=?1 AND generation='1' AND phase=?2", {id,row.phase}, 1) {return .Conflict}
	changed^ = true
	return result
}

@(private)
inbound_attempt_payload :: proc(run: ^Recovery_Run, current: string, at: tr.Instant, failure: string) -> (value: string, ok: bool) {
	sql :: `SELECT json_object('executionId',session_id||':'||step||'.1','stepId',step,'nodeId',node,
		'status',CASE WHEN ?5='' THEN 'completed' ELSE 'failed' END,'backend','local','attempt',1,
		'startedAt',strftime('%Y-%m-%dT%H:%M:%SZ',issued_at,'unixepoch'),'completedAt',?4,
		'acceptedOutput',CASE WHEN ?5='' THEN json(output) ELSE NULL END,'failureKind',NULLIF(?5,''),
		'outputDigest',NULL,'inputSnapshot',json(input),'metadata',json('{}'),'durationMs',0,'tokens',0,'cost',0)
		FROM workflow_inbound_attempts WHERE session_id=?1 AND attempt=?1 AND generation='1' AND ordinal=?2 AND step=?3
		AND json_extract(?6,'$.status')='running' AND json_extract(?6,'$.stepId')=step AND json_extract(?6,'$.nodeId')=node
		AND json_extract(?6,'$.executionId')=session_id||':'||step||'.1'`
	if len(run.record.payloads) == 0 {return}
	ordinal := len(run.record.payloads) - 1
	prior := run.record.payloads[ordinal]
	buf: [tr.TIMESTAMP_BYTES]u8
	stamp := tr.format_rfc3339(at, .Auto, &buf)
	payload := inbound_value(run.db, sql, {run.id,i64(ordinal),current,stamp,failure,prior}, run.a) or_return
	if payload == "" || failure != "" {return payload, payload != ""}
	// Commit the digest of the bytes SQLite emits in the accepted output.
	compact := inbound_value(run.db, "SELECT json_extract(?1,'$.acceptedOutput')", {payload}, run.a) or_return
	if compact == "" {return "", false}
	digest := inbound_digest(compact)
	return inbound_value(run.db, "SELECT json_set(?1,'$.outputDigest',?2)", {payload,string(digest[:])}, run.a)
}
