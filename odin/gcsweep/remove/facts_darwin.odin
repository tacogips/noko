#+build darwin
package gcsweep_remove

// Schema admission and the facts the pure planner decides on. Every string that
// leaves this file is a copy owned by the caller's allocator, and a failed
// allocation is `Failed`, never a shorter list: a missing session could hide a
// live member of a family.

import gs ".."
import sc "../../sessioncli"
import tr "../../taskreconcile"
import "core:mem"
import "core:slice"

@(private)
Table :: enum u8 {
	Snapshots,
	Executions,
	Payloads,
	Payload_Refs,
	Claims,
	Cancellations,
	Pins,
	Baselines,
	Nested,
	Nested_Refs,
	Messages,
	Message_Index,
	Attempts,
	Tasks,
	Claim_Protocol,
	Attempt_Proofs,
	Routes,
	Admissions,
	Owners,
	Review_Receipts,
	Review_Stages,
	Tombstones,
	Message_Tombstones,
}

@(private)
Tables :: bit_set[Table]

@(private)
Table_Rule :: struct {
	name:    string,
	columns: string, // space separated, all required when the table exists
}

@(private, rodata)
TABLE_RULES := [Table]Table_Rule {
	.Snapshots          = {"workflow_runtime_snapshots", "session_id root_session_id parent_session_id header_json"},
	.Executions         = {"workflow_runtime_executions", "session_id root_session_id payload_sha256"},
	.Payloads           = {"workflow_runtime_payloads", "root_session_id sha256 payload"},
	.Payload_Refs       = {"workflow_runtime_payload_refs", "root_session_id parent_sha256 child_sha256"},
	.Claims             = {"workflow_session_claims", "session_id phase"},
	.Cancellations      = {"work_cancellations", "session_id pending_handover"},
	.Pins               = {"definition_pins", "session_id"},
	.Baselines          = {"workflow_loop_baselines", "session_id"},
	.Nested             = {"workflow_nested_invocations", "invocation_key parent_session_id child_session_id"},
	.Nested_Refs        = {"workflow_nested_invocation_refs", "invocation_key root_session_id payload_sha256"},
	.Messages           = {"workflow_messages", "workflow_execution_id payload_json artifact_refs_json created_at"},
	.Message_Index      = {"workflow_message_payload_index", "workflow_execution_id"},
	.Attempts           = {"work_attempts", "session_id"},
	.Tasks              = {"work_tasks", ""},
	.Claim_Protocol     = {"workflow_claim_protocol", "session_id"},
	.Attempt_Proofs     = {"workflow_attempt_proofs", "session_id"},
	.Routes             = {"workflow_execution_routes", "session_id"},
	.Admissions         = {"workflow_execution_admissions", "session_id"},
	.Owners             = {"workflow_execution_owners", "session_id"},
	.Review_Receipts    = {"workflow_review_receipts", "session_id"},
	.Review_Stages      = {"workflow_review_stages", "session_id"},
	.Tombstones         = {"session_retention_tombstones", "session_id workflow_id root_id pruned_at artifact_root memory_root payload_bytes cleanup_pending"},
	.Message_Tombstones = {"session_message_retention_tombstones", "session_id pruned_at workflow_id message_bytes"},
}

// What the schema holds, read once per connection.
@(private)
Schema :: struct {
	tables:     Tables,
	task_joins: bool, // attempts name a state and a task, and tasks have a state
}

@(private)
table_exists :: proc(db: ^Db, name: string) -> (present: bool, ok: bool) {
	n := one_integer(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?1", {name}) or_return
	return n == 1, true
}

@(private)
has_column :: proc(db: ^Db, table, column: string) -> (present: bool, ok: bool) {
	n := one_integer(db, "SELECT count(*) FROM pragma_table_info(?1) WHERE name=?2", {table, column}) or_return
	return n > 0, true
}

// Generations 13 to 15 of the current layout. Anything else is refused.
@(private)
admit_schema :: proc(db: ^Db) -> (schema: Schema, ok: bool) {
	version := one_integer(db, "PRAGMA user_version") or_return
	if version < 13 || version > 15 {return}
	for rule, table in TABLE_RULES {
		present := table_exists(db, rule.name) or_return
		if !present {
			#partial switch table {
			case .Snapshots, .Executions, .Payloads: return
			}
			continue
		}
		rest := rule.columns
		for rest != "" {
			space := 0
			for space < len(rest) && rest[space] != ' ' {space += 1}
			column := rest[:space]
			rest = rest[min(space + 1, len(rest)):]
			found := has_column(db, rule.name, column) or_return
			if !found {return}
		}
		schema.tables += {table}
	}
	// The pre-clean-break layout names sessions by another column.
	legacy := has_column(db, "workflow_runtime_snapshots", "workflow_execution_id") or_return
	if legacy {return}
	if .Attempts in schema.tables && .Tasks in schema.tables {
		state := has_column(db, "work_attempts", "state") or_return
		task := has_column(db, "work_attempts", "task_id") or_return
		id := has_column(db, "work_tasks", "id") or_return
		task_state := has_column(db, "work_tasks", "state") or_return
		schema.task_joins = state && task && id && task_state
	}
	return schema, true
}

@(private)
Read_State :: enum u8 {
	Ok,
	Invalid, // the stored data has a shape this package does not admit
	Failed, // the database or an allocation failed
}

@(private)
Query :: enum u8 {
	Payload_Bytes,
	Message_Bytes,
	Claims,
	Handover,
	Pins,
	Baselines,
	Tasks,
}

@(private)
Queries :: [Query]rawptr

@(private)
queries_close :: proc(q: ^Queries) {
	for &stmt in q {
		if stmt != nil {_ = sqlite3_finalize(stmt)}
		stmt = nil
	}
}

// Prepare each per-session statement once. A missing table leaves its query nil.
@(private)
queries_open :: proc(db: ^Db, schema: Schema, q: ^Queries) -> bool {
	texts := [Query]cstring {
		.Payload_Bytes = "SELECT COALESCE(sum(length(CAST(p.payload AS BLOB))),0) FROM workflow_runtime_executions e JOIN workflow_runtime_payloads p ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256 WHERE e.session_id=?1",
		.Message_Bytes = "SELECT COALESCE(sum(COALESCE(length(CAST(payload_json AS BLOB)),0)+COALESCE(length(CAST(artifact_refs_json AS BLOB)),0)),0) FROM workflow_messages WHERE workflow_execution_id=?1",
		.Claims        = "SELECT count(*) FROM workflow_session_claims WHERE session_id=?1 AND (phase IS NULL OR phase<>'released')",
		.Handover      = "SELECT count(*) FROM work_cancellations WHERE session_id=?1 AND (pending_handover IS NULL OR pending_handover<>0)",
		.Pins          = "SELECT count(*) FROM definition_pins WHERE session_id=?1",
		.Baselines     = "SELECT count(*) FROM workflow_loop_baselines WHERE session_id=?1",
		.Tasks         = "SELECT count(*) FROM work_attempts WHERE session_id=?1",
	}
	if schema.task_joins {
		texts[.Tasks] = "SELECT count(*) FROM work_attempts a LEFT JOIN work_tasks t ON t.id=a.task_id WHERE a.session_id=?1 AND (a.state IS NULL OR a.state NOT IN ('terminal','reconciled') OR t.state IS NULL OR t.state NOT IN ('succeeded','failed','cancelled','superseded'))"
	}
	needed := [Query]Table {
		.Payload_Bytes = .Executions,
		.Message_Bytes = .Messages,
		.Claims        = .Claims,
		.Handover      = .Cancellations,
		.Pins          = .Pins,
		.Baselines     = .Baselines,
		.Tasks         = .Attempts,
	}
	for text, query in texts {
		if needed[query] not_in schema.tables {continue}
		stmt, ok := prepare_text(db, text)
		if !ok {return false}
		q[query] = stmt
	}
	return true
}

// One count or sum for one session. An absent table gives zero.
@(private)
ask :: proc(db: ^Db, q: ^Queries, query: Query, id: string) -> (value: u64, state: Read_State) {
	stmt := q[query]
	if stmt == nil {return 0, .Ok}
	_ = sqlite3_reset(stmt)
	if !bind(db, stmt, {id}) {return 0, .Failed}
	rc := sqlite3_step(stmt)
	if rc != STEP_ROW || sqlite3_column_type(stmt, 0) != TYPE_INTEGER {
		note(db)
		_ = sqlite3_reset(stmt)
		return 0, .Failed
	}
	n := sqlite3_column_int64(stmt, 0)
	_ = sqlite3_reset(stmt)
	if n < 0 {return 0, .Invalid}
	return u64(n), .Ok
}

@(private)
SESSION_COLUMNS :: "SELECT s.session_id, s.root_session_id, s.parent_session_id, length(CAST(s.header_json AS BLOB))," +
	" CASE WHEN typeof(s.header_json)='text' AND json_valid(s.header_json) THEN json_extract(s.header_json,'$.sessionId') END," +
	" CASE WHEN typeof(s.header_json)='text' AND json_valid(s.header_json) THEN json_extract(s.header_json,'$.rootSessionId') END," +
	" CASE WHEN typeof(s.header_json)='text' AND json_valid(s.header_json) THEN json_extract(s.header_json,'$.parentSessionId') END," +
	" CASE WHEN typeof(s.header_json)='text' AND json_valid(s.header_json) THEN json_extract(s.header_json,'$.workflowId') END," +
	" CASE WHEN typeof(s.header_json)='text' AND json_valid(s.header_json) THEN json_extract(s.header_json,'$.status') END," +
	" CASE WHEN typeof(s.header_json)='text' AND json_valid(s.header_json) THEN json_extract(s.header_json,'$.updatedAt') END," +
	" CASE WHEN typeof(s.header_json)='text' AND json_valid(s.header_json) THEN 1 ELSE 0 END" +
	" FROM workflow_runtime_snapshots s"

@(private)
NAMED_SESSIONS :: SESSION_COLUMNS + " WHERE s.session_id IN (SELECT value FROM json_each(?1)) OR s.root_session_id IN (SELECT value FROM json_each(?1)) OR s.parent_session_id IN (SELECT value FROM json_each(?1))"

@(private)
status_of :: proc(text: string) -> gs.Status {
	switch text {
	case "completed": return .Completed
	case "failed": return .Failed
	case "cancelled": return .Cancelled
	case "created", "running": return .Running
	case "suspended": return .Paused
	}
	return .Conflicting
}

// The session of the current row of a `SESSION_COLUMNS` statement. The hazards
// and byte counts that need other tables are added by `complete_session`.
@(private)
read_session :: proc(stmt: rawptr, allocator: mem.Allocator) -> (out: gs.Session, state: Read_State) {
	id_view, id_ok := column_view(stmt, 0)
	root_view, root_ok := column_view(stmt, 1)
	if !id_ok || !root_ok {return {}, .Invalid}
	parent_null := sqlite3_column_type(stmt, 2) == TYPE_NULL
	parent_view: string
	if !parent_null {
		view, ok := column_view(stmt, 2)
		if !ok {return {}, .Invalid}
		parent_view = view
	}
	if sqlite3_column_type(stmt, 3) != TYPE_INTEGER {return {}, .Invalid}
	header_bytes := sqlite3_column_int64(stmt, 3)
	if header_bytes < 0 {return {}, .Invalid}

	valid := sqlite3_column_int64(stmt, 10) == 1
	head_id, head_id_ok := column_view(stmt, 4)
	head_root, head_root_ok := column_view(stmt, 5)
	parent_matches := sqlite3_column_type(stmt, 6) == TYPE_NULL && parent_null
	if !parent_null {
		head_parent, head_parent_ok := column_view(stmt, 6)
		parent_matches = head_parent_ok && head_parent == parent_view
	}
	workflow_view, workflow_ok := column_view(stmt, 7)
	status_view, status_ok := column_view(stmt, 8)
	updated_view, updated_ok := column_view(stmt, 9)

	out.id, id_ok = column_clone(stmt, 0, allocator)
	out.root, root_ok = column_clone(stmt, 1, allocator)
	if !id_ok || !root_ok {return {}, .Failed}
	if !parent_null {
		parent_ok: bool
		out.parent, parent_ok = column_clone(stmt, 2, allocator)
		if !parent_ok {return {}, .Failed}
	}
	if workflow_ok {
		cloned: bool
		out.workflow, cloned = column_clone(stmt, 7, allocator)
		if !cloned {return {}, .Failed}
	}
	// An empty parent column is not a root: it disagrees with the header.
	out.consistent = valid && head_id_ok && head_root_ok && head_id == id_view && head_root == root_view &&
		parent_matches && (parent_null || parent_view != "") && workflow_ok && workflow_view != "" &&
		sc.session_id_ok(id_view)
	out.status = status_of(status_view) if status_ok else .Conflicting
	if updated_ok {
		if at, parsed := tr.parse_rfc3339(updated_view); parsed {
			out.has_time, out.updated_s = true, at.seconds
		}
	}
	out.result_bytes = u64(header_bytes)
	return out, .Ok
}

// Add the payload and message bytes and the hazards of one session.
@(private)
complete_session :: proc(db: ^Db, q: ^Queries, s: ^gs.Session) -> Read_State {
	payload := ask(db, q, .Payload_Bytes, s.id) or_return
	if payload > gs.MAX_FAMILY_BYTES - s.result_bytes {return .Invalid}
	s.result_bytes += payload
	s.message_bytes = ask(db, q, .Message_Bytes, s.id) or_return
	claims := ask(db, q, .Claims, s.id) or_return
	handover := ask(db, q, .Handover, s.id) or_return
	pins := ask(db, q, .Pins, s.id) or_return
	baselines := ask(db, q, .Baselines, s.id) or_return
	tasks := ask(db, q, .Tasks, s.id) or_return
	if claims > 0 {s.hazards += {.Concurrency_Lease}}
	if handover > 0 {s.hazards += {.Pending_Handover}}
	if pins > 0 || baselines > 0 {s.hazards += {.Pinned}}
	if tasks > 0 {s.hazards += {.Active_Task}}
	return .Ok
}

// Every session of the store.
@(private)
read_all :: proc(db: ^Db, schema: Schema, allocator: mem.Allocator) -> (out: [dynamic]gs.Session, state: Read_State) {
	out.allocator = allocator
	q: Queries
	defer queries_close(&q)
	if !queries_open(db, schema, &q) {return out, .Failed}
	stmt, ok := prepare_text(db, SESSION_COLUMNS)
	if !ok {return out, .Failed}
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == STEP_DONE {return out, .Ok}
		if rc != STEP_ROW {
			note(db)
			return out, .Failed
		}
		if len(out) >= MAX_SESSIONS {return out, .Invalid}
		session := read_session(stmt, allocator) or_return
		complete_session(db, &q, &session) or_return
		if _, err := append(&out, session); err != nil {return out, .Failed}
	}
}

@(private)
session_less :: proc(a, b: gs.Session) -> bool {
	return a.id < b.id
}

// The member ids as one JSON array, the bound parameter of a set-wide query.
// The exact size is allocated first: a list cut short by a failed allocation
// would hide members. A valid session id needs no escape.
@(private)
member_array :: proc(ids: []string, allocator: mem.Allocator) -> (string, Read_State) {
	size := 1
	for id in ids {
		if !sc.session_id_ok(id) {return "", .Invalid}
		size += len(id) + 3 // two quotes and the separator or the closing bracket
	}
	buf, err := make([]u8, max(size, 2), allocator)
	if err != nil {return "", .Failed}
	buf[0] = '['
	at := 1
	for id in ids {
		buf[at] = '"'
		at += 1
		at += copy(buf[at:], id)
		buf[at] = '"'
		buf[at + 1] = ','
		at += 2
	}
	buf[len(buf) - 1] = ']'
	return string(buf), .Ok
}

// Every session that is a member, has a member as root or parent, or is a
// retired session with messages among the members, in id order. An outsider
// that joined since planning makes the set larger.
@(private)
read_family :: proc(db: ^Db, schema: Schema, ids: []string, allocator: mem.Allocator) -> (out: [dynamic]gs.Session, state: Read_State) {
	out.allocator = allocator
	q: Queries
	defer queries_close(&q)
	if !queries_open(db, schema, &q) {return out, .Failed}
	seen, seen_err := make(map[string]bool, len(ids), allocator)
	if seen_err != nil {return out, .Failed}
	// One pass over the snapshots, whatever the size of the family.
	members := member_array(ids, allocator) or_return
	stmt, ok := prepare(db, NAMED_SESSIONS, {members})
	if !ok {return out, .Failed}
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == STEP_DONE {break}
		if rc != STEP_ROW {
			note(db)
			return out, .Failed
		}
		if len(out) >= MAX_SESSIONS {return out, .Invalid}
		session := read_session(stmt, allocator) or_return
		complete_session(db, &q, &session) or_return
		if map_insert(&seen, session.id, true) == nil {return out, .Failed}
		if _, err := append(&out, session); err != nil {return out, .Failed}
	}
	when FAULTS {
		recheck_family_steps = int(sqlite3_stmt_status(stmt, FULLSCAN_STEP, 0))
	}
	for id in ids {
		if id in seen {continue}
		read_orphans(db, schema, id, &out, allocator) or_return
	}
	slice.sort_by(out[:], session_less)
	return out, .Ok
}

@(private)
ORPHAN_SESSIONS :: "SELECT m.workflow_execution_id, t.workflow_id," +
	" COALESCE(sum(COALESCE(length(CAST(m.payload_json AS BLOB)),0)+COALESCE(length(CAST(m.artifact_refs_json AS BLOB)),0)),0)," +
	" max(CAST(strftime('%s', m.created_at) AS INTEGER))" +
	" FROM workflow_messages m JOIN session_retention_tombstones t ON t.session_id=m.workflow_execution_id" +
	" WHERE (?1='' OR t.session_id=?1) AND NOT EXISTS (SELECT 1 FROM workflow_runtime_snapshots s WHERE s.session_id=t.session_id)" +
	" GROUP BY m.workflow_execution_id, t.workflow_id"

// Append the retired sessions that still have messages, one or all of them.
@(private)
read_orphans :: proc(db: ^Db, schema: Schema, id: string, out: ^[dynamic]gs.Session, allocator: mem.Allocator) -> Read_State {
	if .Messages not_in schema.tables || .Tombstones not_in schema.tables {return .Ok}
	stmt, ok := prepare(db, ORPHAN_SESSIONS, {id})
	if !ok {return .Failed}
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == STEP_DONE {return .Ok}
		if rc != STEP_ROW {
			note(db)
			return .Failed
		}
		id_view, id_ok := column_view(stmt, 0)
		if !id_ok {return .Invalid}
		if sqlite3_column_type(stmt, 2) != TYPE_INTEGER {return .Invalid}
		bytes := sqlite3_column_int64(stmt, 2)
		if bytes < 0 {return .Invalid}
		session := gs.Session {
			status        = .Completed,
			consistent    = sc.session_id_ok(id_view),
			message_bytes = u64(bytes),
			orphan        = true,
		}
		cloned_id, cloned_workflow: bool
		session.id, cloned_id = column_clone(stmt, 0, allocator)
		session.root = session.id
		if sqlite3_column_type(stmt, 1) == TYPE_TEXT {
			session.workflow, cloned_workflow = column_clone(stmt, 1, allocator)
			if !cloned_workflow {return .Failed}
		}
		if !cloned_id {return .Failed}
		if sqlite3_column_type(stmt, 3) == TYPE_INTEGER {
			session.has_time, session.updated_s = true, sqlite3_column_int64(stmt, 3)
		}
		if len(out) >= MAX_SESSIONS {return .Invalid}
		if _, err := append(out, session); err != nil {return .Failed}
	}
}

// Turn the facts read before the results pass into the facts after it, without a
// write: each retired session loses its row and its nested invocations, and one
// that has messages stays as an orphan dated by its newest message, as
// read_orphans would report it.
@(private)
project_retired :: proc(db: ^Db, schema: Schema, retired: []gs.Session, sessions: ^[dynamic]gs.Session, links: ^[dynamic]gs.Link, allocator: mem.Allocator) -> Read_State {
	if len(retired) == 0 {return .Ok}
	gone, gone_err := make(map[string]bool, len(retired), allocator)
	if gone_err != nil {return .Failed}
	for s in retired {
		if map_insert(&gone, s.id, true) == nil {return .Failed}
	}
	kept := 0
	for s in sessions {
		if s.id in gone {continue}
		sessions[kept] = s
		kept += 1
	}
	resize(sessions, kept)
	kept = 0
	for l in links {
		if l.parent in gone || l.child in gone {continue}
		links[kept] = l
		kept += 1
	}
	resize(links, kept)
	if .Messages not_in schema.tables {return .Ok}
	stmt, ok := prepare_text(db, "SELECT count(*), COALESCE(sum(COALESCE(length(CAST(payload_json AS BLOB)),0)+COALESCE(length(CAST(artifact_refs_json AS BLOB)),0)),0), max(CAST(strftime('%s', created_at) AS INTEGER)) FROM workflow_messages WHERE workflow_execution_id=?1")
	if !ok {return .Failed}
	defer sqlite3_finalize(stmt)
	for s in retired {
		_ = sqlite3_reset(stmt)
		if !bind(db, stmt, {s.id}) {return .Failed}
		if sqlite3_step(stmt) != STEP_ROW || sqlite3_column_type(stmt, 0) != TYPE_INTEGER || sqlite3_column_type(stmt, 1) != TYPE_INTEGER {
			note(db)
			return .Failed
		}
		if sqlite3_column_int64(stmt, 0) == 0 {continue}
		bytes := sqlite3_column_int64(stmt, 1)
		if bytes < 0 {return .Invalid}
		orphan := gs.Session {
			id            = s.id,
			root          = s.id,
			workflow      = s.workflow,
			status        = .Completed,
			consistent    = sc.session_id_ok(s.id),
			message_bytes = u64(bytes),
			orphan        = true,
		}
		if sqlite3_column_type(stmt, 2) == TYPE_INTEGER {
			orphan.has_time, orphan.updated_s = true, sqlite3_column_int64(stmt, 2)
		}
		if len(sessions) >= MAX_SESSIONS {return .Invalid}
		if _, err := append(sessions, orphan); err != nil {return .Failed}
	}
	return .Ok
}

// Append the nested invocations of the whole store (`ids` empty) or those with
// either end among the named sessions. Each stored row is read once, so parallel
// invocations stay apart and one inside a family counts once against the bound.
@(private)
read_links :: proc(db: ^Db, schema: Schema, ids: []string, allocator: mem.Allocator) -> (out: [dynamic]gs.Link, state: Read_State) {
	out.allocator = allocator
	if .Nested not_in schema.tables {return out, .Ok}
	stmt: rawptr
	ok: bool
	if len(ids) > 0 {
		members := member_array(ids, allocator) or_return
		stmt, ok = prepare(db, "SELECT parent_session_id, child_session_id FROM workflow_nested_invocations WHERE parent_session_id IN (SELECT value FROM json_each(?1)) OR child_session_id IN (SELECT value FROM json_each(?1))", {members})
	} else {
		stmt, ok = prepare_text(db, "SELECT parent_session_id, child_session_id FROM workflow_nested_invocations")
	}
	if !ok {return out, .Failed}
	defer sqlite3_finalize(stmt)
	limit := link_limit()
	for {
		rc := sqlite3_step(stmt)
		if rc == STEP_DONE {break}
		if rc != STEP_ROW {
			note(db)
			return out, .Failed
		}
		if len(out) >= limit {return out, .Invalid}
		parent, parent_ok := column_clone(stmt, 0, allocator)
		child, child_ok := column_clone(stmt, 1, allocator)
		if !parent_ok || !child_ok {return out, .Failed}
		if _, err := append(&out, gs.Link{parent, child}); err != nil {return out, .Failed}
	}
	when FAULTS {
		if len(ids) > 0 {recheck_link_steps = int(sqlite3_stmt_status(stmt, FULLSCAN_STEP, 0))}
	}
	return out, .Ok
}
