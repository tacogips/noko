#+build darwin
package reconcilestore

// The storage side of `noko task answer`. It records one human answer and
// reserves takeover. It launches nothing.

import "core:strings"
import tr ".."
import tc "../../taskcommand"

@(private = "file")
PACKET_MAX_BYTES :: 4 * 1024 * 1024
@(private = "file")
AUTHORED_MAX_BYTES :: 8 * 1024 * 1024
@(private = "file")
BAD_PACKET :: "handover digest mismatch"

Answer_Source :: enum u8 {
	Missing,
	Json,
	Text,
	Default,
}

// question_given is false when --question was absent. failure is a source that
// could not be read and is reported in the historical order.
Answer_Input :: struct {
	task, question, value, principal, unique, failure: string,
	question_given:                                    bool,
	source:                                            Answer_Source,
}

@(private = "file")
Packet :: struct {
	id, session, status, digest: string,
	root:                        tc.Json,
}

// The latest packet by creation time then id. There is no search backward.
@(private = "file")
latest_packet :: proc(db: ^Db, store: Located, task: string) -> (packet: Packet, message: string) {
	present, ok := has_table(db, "work_handovers")
	if !ok {return {}, db_message(db)}
	if !present {return {}, "handover not found"}
	ids, read := text_rows(db, "SELECT id FROM work_handovers WHERE task_id=?1 ORDER BY json_extract(payload_json,'$.createdAt') DESC, id DESC LIMIT 1", {task})
	if !read {return {}, db_message(db)}
	if len(ids) == 0 {return {}, "handover not found"}
	stmt, prepared := prepare(db, "SELECT COALESCE(session_id,''), status, json(payload_json), digest FROM work_handovers WHERE id=?1", {ids[0]})
	if !prepared {return {}, db_message(db)}
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != STEP_ROW {return {}, BAD_PACKET}
	session, a := column_string(db, stmt, 0)
	status, b := column_string(db, stmt, 1)
	payload, c := column_string(db, stmt, 2)
	digest, d := column_string(db, stmt, 3)
	if !a || !b || !c || !d || len(payload) > PACKET_MAX_BYTES {return {}, BAD_PACKET}
	root, parsed := tc.json_parse(payload, db.allocator)
	if !parsed || !sealed(db, root, task, digest) {return {}, BAD_PACKET}
	contract, _ := tc.json_get(root, "contract")
	continuation, staged := tc.json_get(contract, "continuation")
	schema, _ := tc.json_get(continuation, "schema")
	local := schema.kind == .Number && schema.text == tc.LOCAL_CONTINUATION_SCHEMA
	pinned, checked := one_integer(db, `SELECT EXISTS(
		SELECT 1 FROM work_attempts a WHERE a.task_id=?3 AND (a.session_id=?1 OR ?2='handover-'||a.session_id) AND
		(json_type(a.payload_json,'$.localContinuation') IS NOT NULL OR EXISTS(
			SELECT 1 FROM work_evidence e WHERE e.session_id=a.session_id AND json_type(e.payload_json,'$.report') IS NOT NULL)))`,
		{session, ids[0], task})
	if !checked || local != (pinned == 1) {return {}, BAD_PACKET}
	if local {
		if !tc.local_continuation_packet_ok(root) || !local_report_packet_sound(db, store, session, ids[0], payload) {return {}, BAD_PACKET}
	} else if staged && !continuation_sound(db, root, task, session) {
		return {}, BAD_PACKET
	}
	return {id = ids[0], session = session, status = status, digest = digest, root = root}, ""
}

// The canonical digest covers sorted compact JSON with empty sinks and digest.
@(private = "file")
sealed :: proc(db: ^Db, root: tc.Json, task, digest: string) -> bool {
	version, _ := tc.json_get(root, "version")
	contract, _ := tc.json_get(root, "contract")
	stored, _ := tc.json_string(root, "digest")
	owner, _ := tc.json_string(root, "taskId")
	if version.kind != .Number || version.text != "1" || contract.kind != .Object {return false}
	if _, found := tc.json_get(contract, "guardPolicy"); !found {return false}
	if len(digest) != 64 || stored != digest || owner != task {return false}
	items, allocation := make([]tc.Json, len(root.items), db.allocator)
	if allocation != nil {return false}
	copy(items, root.items)
	for key, i in root.keys {
		if key == "sinks" {
			if items[i].kind != .Array {return false}
			items[i] = {kind = .Array}
		} else if key == "digest" {
			items[i] = {kind = .String}
		}
	}
	if _, found := tc.json_get(root, "sinks"); !found {return false}
	cleared := tc.Json{kind = .Object, keys = root.keys, items = items}
	return digest_hex(db, tc.json_text(cleared, true, db.allocator)) == digest
}

// The closed envelope, the unchanged task guard, the admitted graph of the
// source attempt and the suspended source step. No execution payload or
// credential is read.
@(private = "file")
continuation_sound :: proc(db: ^Db, root: tc.Json, task, session: string) -> bool {
	tc.continuation_packet_ok(root, db.allocator) or_return

	row, found, read := task_row(db, task)
	if !read || !found {return false}
	stored := tc.json_parse(row.payload, db.allocator) or_return
	typed := tc.decode_record(stored, .Task, db.allocator) or_return
	tc.continuation_guard_matches(typed, root, db.allocator) or_return

	source, _ := tc.json_string(root, "fromSessionId")
	attempt, _ := tc.json_string(root, "fromAttemptId")
	workflow_ref, _ := tc.json_get(root, "workflow")
	workflow, _ := tc.json_string(workflow_ref, "workflowId")
	if source == "" || attempt == "" || session != source {return false}

	authored := one_text(db, "SELECT json_extract(d.admission_json,'$.workflowEvidence.workflow') FROM workflow_execution_admissions d JOIN workflow_execution_owners o ON o.session_id=d.session_id JOIN work_attempts a ON a.session_id=d.session_id WHERE d.session_id=?1 AND a.attempt_id=?2 AND a.task_id=?3 AND o.workflow_name=?4 AND json_extract(d.admission_json,'$.sessionId')=?1 AND json_extract(d.admission_json,'$.attemptId')=?2 AND json_extract(d.admission_json,'$.taskId')=?3 AND json_extract(d.admission_json,'$.kind') IN ('workStart','workTakeover')",
		{source, attempt, task, workflow}) or_return
	if len(authored) > AUTHORED_MAX_BYTES {return false}
	definition := tc.json_parse(authored, db.allocator) or_return
	tc.continuation_graph_ok(definition, root, db.allocator) or_return

	header := one_text(db, "SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?1 AND json_extract(header_json,'$.status')='suspended' AND json_extract(header_json,'$.workflowId')=?2", {source, workflow}) or_return
	snapshot := tc.json_parse(header, db.allocator) or_return
	return tc.continuation_step_ok(snapshot, root)
}

// Every question of the packet with this id and the matching schemas.
@(private = "file")
questions_named :: proc(root: tc.Json, name: string, allocator := context.allocator) -> (matches: int, schema: tc.Json, listed: bool) {
	if rows, found := tc.json_get(root, "questions"); found {
		if rows.kind != .Array {return 0, {}, false}
		for row in rows.items {
			id, ok_id := tc.json_string(row, "id")
			wanted, ok_schema := tc.json_get(row, "answerSchema")
			if !ok_id || !ok_schema {return 0, {}, false}
			if id == name {
				matches += 1
				schema = wanted
			}
		}
		return matches, schema, true
	}
	reason, _ := tc.json_get(root, "reason")
	kind, _ := tc.json_string(reason, "kind")
	question, found := tc.json_get(reason, "question")
	id, _ := tc.json_string(question, "id")
	if kind != "userInputRequired" || !found || id == "" {return 0, {}, false}
	if id != name {return 0, {}, true}
	wanted, given := tc.json_get(question, "answerSchema")
	if !given || wanted.kind == .Null {
		wanted, _ = tc.json_parse(`{"type":"object"}`, allocator)
	}
	return 1, wanted, true
}

@(private = "file")
default_of :: proc(root: tc.Json, name: string) -> (tc.Json, bool) {
	schema: tc.Json
	found := false
	if rows, listed := tc.json_get(root, "questions"); listed && rows.kind == .Array {
		for row in rows.items {
			if id, _ := tc.json_string(row, "id"); id == name && !found {
				schema, found = tc.json_get(row, "answerSchema")
			}
		}
	}
	if !found {
		reason, _ := tc.json_get(root, "reason")
		question, _ := tc.json_get(reason, "question")
		if id, _ := tc.json_string(question, "id"); id == name {
			schema, found = tc.json_get(question, "answerSchema")
		}
	}
	return tc.json_get(schema, "default")
}

@(private = "file")
answer_value :: proc(db: ^Db, packet: ^Packet, input: Answer_Input) -> (value: tc.Json, message: string) {
	if input.failure != "" {return {}, input.failure}
	switch input.source {
	case .Json:
		parsed, ok := tc.json_parse(input.value, db.allocator)
		if !ok {return {}, "invalid answer JSON: the input is not one JSON value"}
		return parsed, ""
	case .Text:
		return {kind = .String, text = input.value}, ""
	case .Default:
		fallback, found := default_of(packet.root, input.question)
		if !found {return {}, "question has no default answer"}
		return fallback, ""
	case .Missing:
	}
	return {}, "an answer is required"
}

answer_task :: proc(database: string, input: Answer_Input, now: tr.Instant, allocator := context.allocator) -> (message: string) {
	w := Writer{db = {allocator = allocator}}
	defer writer_end(&w)
	if failure := writer_begin(&w, database); failure != "" {return failure}
	db := &w.db

	packet, refused := latest_packet(db, w.located, input.task)
	if refused != "" {return refused}
	if !input.question_given {return "--question is required"}
	value, invalid := answer_value(db, &packet, input)
	if invalid != "" {return invalid}

	row, found, read := task_row(db, input.task)
	if !read {return db_message(db)}
	attempt, _ := tc.json_string(packet.root, "fromAttemptId")
	source, _ := tc.json_string(packet.root, "fromSessionId")
	matches, schema, listed := questions_named(packet.root, input.question, allocator)
	facts := tc.Answer_Facts{
		sealed = packet.status == "sealed",
		listed = listed,
		matches = matches,
		linked = attempt != "" && source != "" && packet.session == source,
		waiting = found && row.state == "waiting" && row.consistent,
		version = row.version,
		fence = row.fence,
	}
	if listed && matches == 1 {facts.schema = tc.schema_validate(schema, value, allocator)}
	verdict := tc.decide_answer(facts)
	if verdict.refusal != .None {return tc.refusal_message(verdict.refusal)}

	decision := strings.concatenate({"decision-", input.unique}, allocator)
	evidence := strings.concatenate({"evidence-", input.unique}, allocator)
	reservation := strings.concatenate({"reservation-", input.unique}, allocator)
	stamp_buf: [tr.TIMESTAMP_BYTES]u8
	stamp := tr.format_rfc3339(now, .Millis, &stamp_buf)
	answer := tc.json_text(value, true, allocator)
	state := tc.effect_state(verdict.effect)
	written := run(db, "INSERT INTO work_decisions(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,json_object('id',?1,'task_id',?2,'producer','human','kind',json_object('kind','answer','handover_id',?4,'question_id',?5,'answer',json(?6)),'reason',?7,'caused_by',json('[]'),'created_at',?8))",
			{decision, input.task, source, packet.id, input.question, answer, input.principal, stamp}, 1) &&
		run(db, "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,json_object('answer',json(?4),'decisionId',?5,'handoverId',?6,'kind','handoverAnswer','questionId',?7))",
			{evidence, input.task, source, answer, decision, packet.id, input.question}, 1) &&
		run(db, "INSERT INTO work_pending_reservations(id,task_id,consumed,payload_json) VALUES(?1,?2,0,json_object('decisionId',?3,'fromAttemptId',?4,'fromSessionId',?5,'handoverDigest',?6,'handoverId',?7,'kind','takeover','scheduledVersion',?8))",
			{reservation, input.task, decision, attempt, source, packet.digest, packet.id, verdict.version}, 1) &&
		run(db, "UPDATE work_tasks SET state=?4,version=?3,payload_json=json_set(payload_json,'$.state',?4,'$.version',?3) WHERE id=?1 AND state='waiting' AND version=?2",
			{input.task, row.version, verdict.version, state}, 1)
	if !written {return db_message(db)}
	return writer_commit(&w)
}
