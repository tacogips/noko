#+build darwin
package runhost

// The only writer of `noko session resume`, `continue` and `rerun`
// (docs/migration/noko-legacy-sessioncli-compatibility.md). The session lock is
// held for the whole call. Every commit compares the stored header bytes with
// the ones it last saw, so a concurrent writer makes the commit fail.
//
// Execution covers registered call free workflows of the offline plugin nodes.
// Every other route is refused before anything is written.

import lc "../localconfig"
import sc "../sessioncli"
import tc "../taskcommand"
import tr "../taskreconcile"
import "core:crypto"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"

// One active registered definition visible in the scope. The caller supplies the
// configured store reader, so this package does not depend on it.
Workflow_Loader :: #type proc(database, name: string, scope: tc.Scope, allocator: mem.Allocator) -> (definition, payloads: string, found: bool, message: string)

Recovery_Request :: struct {
	load:            Workflow_Loader,
	database, id:    string,
	action:          sc.Action,
	// The header bytes the caller read. They fence the whole request.
	observed:        string,
	input:           sc.Input,
	message:         string, // compact JSON object when input is Nonempty
	scope:           tc.Scope,
	cancel:          bool,
	acknowledged:    []string,
	retry_failed:    bool,
	max_steps:       int, // zero means no extension
	preserve:        bool,
	step:            string,
	json_output:     bool,
}

// Both streams are allocated with the caller allocator.
Recovery_Reply :: struct {
	code:        int,
	out, errors: string,
}

@(private = "file")
NOT_FOUND_DEFINITION :: "workflow definition not found"
@(private = "file")
UNSUPPORTED_ROUTE :: "workflow uses a route this command cannot execute; nothing was changed"
@(private = "file")
UNVERIFIABLE_WITNESS :: "recovery witness cannot be verified; nothing was changed"
@(private = "file")
STORE_FAILED :: "session store write failed"
@(private = "file")
MISMATCHED_HISTORY :: "recorded history does not match the registered workflow"
@(private = "file")
MAX_STEPS_FAILURE :: "maxStepsExceeded"
@(private = "file")
STEP_FAILURE :: "stepFailed"
@(private = "file")
CANCELLED_FAILURE :: "cancelled"
@(private = "file")
INTERRUPTED_FAILURE :: "interrupted"
@(private = "file")
CONTINUATION_PREFIX :: "continuation-"
@(private = "file")
EXIT_NOT_CONVERGING :: 3
@(private = "file")
EXIT_SUSPENDED :: 5

@(private)
Recovery_Run :: struct {
	db:          rawptr,
	id, root:    string,
	header:      string, // the stored bytes of the last commit
	record:      History_Record,
	flow:        tc.Workflow,
	variables:   tc.Variables,
	uses:        []int,
	repeats:     []int,
	a:           mem.Allocator,
}

@(private = "file")
reply_failure :: proc(message: string, a: mem.Allocator, code := 1) -> Recovery_Reply {
	return {code = code, errors = strings.clone(message, a)}
}

@(private = "file")
hex_of :: proc(data: string, a: mem.Allocator) -> string {
	ctx: sha2.Context_256
	sum: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)data)
	sha2.final(&ctx, sum[:])
	HEX := "0123456789abcdef"
	out := make([]u8, 64, a)
	for b, i in sum {
		out[2 * i], out[2 * i + 1] = HEX[b >> 4], HEX[b & 15]
	}
	return string(out)
}

@(private = "file")
witness_text :: proc(payloads: []string, a: mem.Allocator) -> string {
	return hex_of(strings.concatenate({"[", strings.join(payloads, ",", a), "]"}, a), a)
}

// One text value. A missing row or a NULL is an empty string.
@(private = "file")
query_text :: proc(db: rawptr, sql: cstring, args: []Task_Arg, a: mem.Allocator) -> (value: string, ok: bool) {
	stmt := task_prepare(db, sql, args) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == 101 {return "", true}
	if rc != 100 {return}
	if sqlite3_column_type(stmt, 0) == 5 {return "", true}
	data := sqlite3_column_text(stmt, 0)
	n := int(sqlite3_column_bytes(stmt, 0))
	if data == nil || n < 0 {return}
	out, err := strings.clone(string(([^]u8)(data)[:n]), a)
	return out, err == nil
}

// Rows of one table that name the session. An absent table has none.
@(private = "file")
named :: proc(db: rawptr, table: string, sql: cstring, id: string) -> (n: i64, present, ok: bool) {
	present = history_has_table(db, table) or_return
	if !present {return 0, false, true}
	n = task_count(db, sql, []Task_Arg{id}) or_return
	return n, true, true
}

@(private = "file")
now_stamp :: proc(previous: string, a: mem.Allocator) -> string {
	now := tr.from_unix_nanos(time.time_to_unix_nano(time.now()))
	if seen, ok := tr.parse_rfc3339(previous); ok && tr.before(now, seen) {now = seen}
	buf: [tr.TIMESTAMP_BYTES]u8
	return strings.clone(tr.format_rfc3339(now, .Millis, &buf), a)
}

@(private)
json_field :: proc(text, key: string, a: mem.Allocator) -> (value: tc.Json, ok: bool) {
	root := tc.json_parse(text, a) or_return
	return tc.json_get(root, key)
}

@(private)
text_of :: proc(value: tc.Json, key: string) -> string {
	text, _ := tc.json_string(value, key)
	return text
}

// A private 0700 directory chain, then an exclusive 0600 lock file.
@(private)
lock_session :: proc(database, id: string, a: mem.Allocator) -> (fd: posix.FD, held, ok: bool) {
	slash := strings.last_index_byte(database, '/')
	path := database[:slash]
	for part in ([]string{"/.noko", "/session-locks"}) {
		path = strings.concatenate({path, part}, a)
		name := strings.clone_to_cstring(path, a)
		if posix.mkdir(name, transmute(posix.mode_t)u16(0o700)) != .OK && rh_errno()^ != EEXIST {return -1, false, false}
		st: posix.stat_t
		if posix.lstat(name, &st) != .OK {return -1, false, false}
		mode := u32(transmute(posix._mode_t)st.st_mode)
		if mode & 0o170000 != 0o040000 || mode & 0o077 != 0 || u32(st.st_uid) != u32(posix.geteuid()) {return -1, false, false}
	}
	name := strings.clone_to_cstring(strings.concatenate({path, "/", id, ".lock"}, a), a)
	fd = posix.open(name, {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return -1, false, false}
	if sd_flock(i32(fd), 2 | 4) != 0 { // LOCK_EX | LOCK_NB
		posix.close(fd)
		return -1, true, true
	}
	return fd, false, true
}

@(private = "file")
open_writer :: proc(database: string, a: mem.Allocator) -> (db: rawptr, ok: bool) {
	name := strings.clone_to_cstring(database, a)
	if sqlite3_open_v2(name, &db, 0x2 | 0x01000000, nil) != 0 {
		if db != nil {_ = sqlite3_close(db)}
		return nil, false
	}
	if !writer_pragmas(db, "PRAGMA busy_timeout=5000") {
		_ = sqlite3_close(db)
		return nil, false
	}
	return db, true
}

@(private)
writer_pragmas :: proc(db: rawptr, timeout: cstring) -> bool {
	for pragma in ([]cstring{timeout, "PRAGMA foreign_keys=ON", "PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}) {
		if !task_write(db, pragma) {return false}
	}
	return true
}

// Updates the header only while its bytes are still the ones this run saw.
@(private = "file")
write_header :: proc(run: ^Recovery_Run, status: sc.Status, failure, step: string, payloads: []string) -> bool {
	updated := ""
	if value, ok := json_field(run.header, "updatedAt", run.a); ok {updated = value.text}
	return task_write(run.db, "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.status',?3,'$.failureKind',NULLIF(?4,''),'$.updatedAt',?5,'$.currentStepId',COALESCE(NULLIF(?6,''),json_extract(header_json,'$.currentStepId')),'$._rielaExecutionCount',?7,'$._rielaExecutionWitness',?8) WHERE session_id=?1 AND header_json=?2",
		[]Task_Arg{run.id, run.header, sc.STATUS_NAMES[status], failure, now_stamp(updated, run.a), step, i64(len(payloads)), witness_text(payloads, run.a)}, 1)
}

@(private = "file")
reread_header :: proc(run: ^Recovery_Run) -> bool {
	text, ok := query_text(run.db, "SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?1", []Task_Arg{run.id}, run.a)
	if ok {run.header = text}
	return ok && text != ""
}

@(private = "file")
put_payload :: proc(db: rawptr, root, payload: string, a: mem.Allocator) -> (digest: string, ok: bool) {
	digest = hex_of(payload, a)
	ok = task_write(db, "INSERT OR IGNORE INTO workflow_runtime_payloads(root_session_id,sha256,payload) VALUES(?1,?2,?3)", []Task_Arg{root, digest, transmute([]u8)payload})
	return
}

@(private = "file")
add_execution :: proc(db: rawptr, id, root, payload: string, ordinal: int, a: mem.Allocator) -> bool {
	digest := put_payload(db, root, payload, a) or_return
	return task_write(db, "INSERT INTO workflow_runtime_executions(session_id,ordinal,root_session_id,payload_sha256) VALUES(?1,?2,?3,?4)", []Task_Arg{id, i64(ordinal), root, digest}, 1)
}

// One transaction holding the execution row, the header and a consumed message.
@(private = "file")
commit :: proc(run: ^Recovery_Run, payload: string, status: sc.Status, failure, step, consumed: string) -> bool {
	if !task_write(run.db, "BEGIN IMMEDIATE") {return false}
	committed := false
	defer if !committed {_ = task_write(run.db, "ROLLBACK")}
	payloads := make([dynamic]string, run.a)
	append(&payloads, ..run.record.payloads)
	if payload != "" {
		if !add_execution(run.db, run.id, run.root, payload, len(payloads), run.a) {return false}
		append(&payloads, payload)
	}
	if !write_header(run, status, failure, step, payloads[:]) {return false}
	if consumed != "" && !task_write(run.db, "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.messages['||(SELECT m.key FROM json_each(header_json,'$.messages') m WHERE json_extract(m.value,'$.communicationId')=?2)||'].lifecycleStatus','consumed') WHERE session_id=?1", []Task_Arg{run.id, consumed}, 1) {
		return false
	}
	if !reread_header(run) || !task_write(run.db, "COMMIT") {return false}
	committed = true
	run.record.payloads = payloads[:]
	return true
}

@(private = "file")
pending_message :: proc(run: ^Recovery_Run, step: string) -> (id: string, payload: tc.Json, found: bool) {
	messages := json_field(run.header, "messages", run.a) or_return
	for message in messages.items {
		if text_of(message, "toStepId") != step || text_of(message, "lifecycleStatus") != "delivered" {continue}
		if !strings.has_prefix(text_of(message, "communicationId"), CONTINUATION_PREFIX) {continue}
		payload = tc.json_get(message, "payload") or_return
		return text_of(message, "communicationId"), payload, true
	}
	return
}

@(private = "file")
merge :: proc(variables: ^tc.Variables, value: tc.Json) {
	if value.kind != .Object {return}
	for key, i in value.keys {tc.variables_set(variables, key, value.items[i])}
}

// The step after a finished one. False when a bounded back edge is exhausted.
@(private = "file")
recovery_advance :: proc(run: ^Recovery_Run, at: int) -> (next: int, converging: bool) {
	step := run.flow.steps[at]
	if step.node.kind == .Handover {
		if resume, given := tc.json_string(step.node.payload, "resumeStepId"); given {return tc.step_index(run.flow, resume), true}
	}
	if step.loop.limit > 0 && !tc.converged(step.loop, &run.variables, run.a) {
		run.repeats[at] += 1
		if run.repeats[at] >= step.loop.limit {return tc.NO_STEP, false}
		return step.loop.to, true
	}
	return tc.forward_step(run.flow, at), true
}

@(private = "file")
reset_walk :: proc(run: ^Recovery_Run) {
	run.uses = make([]int, len(run.flow.steps), run.a)
	run.repeats = make([]int, len(run.flow.steps), run.a)
	run.variables = {keys = make([dynamic]string, run.a), items = make([dynamic]tc.Json, run.a)}
	if initial, ok := json_field(run.header, "variables", run.a); ok {merge(&run.variables, initial)}
}

// Follows the accepted executions, which are never run again. `at` is the next
// step and NO_STEP when the workflow has finished.
@(private = "file")
replay_history :: proc(run: ^Recovery_Run, payloads: []string) -> (at: int, ok: bool) {
	reset_walk(run)
	at = 0
	for payload in payloads {
		execution := tc.json_parse(payload, run.a) or_return
		status := text_of(execution, "status")
		if status == "skipped" {continue}
		step := text_of(execution, "stepId")
		if at == tc.NO_STEP || run.flow.steps[at].id != step {
			// An unfinished attempt elsewhere records no progress.
			if status != "completed" {continue}
			return at, false
		}
		run.uses[at] += 1
		if status != "completed" {continue}
		if output, given := tc.json_get(execution, "acceptedOutput"); given {merge(&run.variables, output)}
		at, _ = recovery_advance(run, at)
	}
	return at, true
}

@(private = "file")
execution_payload :: proc(run: ^Recovery_Run, at: int, status: sc.Status, output: string, failure: string) -> string {
	step := run.flow.steps[at]
	use := run.uses[at]
	stamp := now_stamp("", run.a)
	b := strings.builder_make(run.a)
	strings.write_string(&b, `{"acceptedOutput":`)
	strings.write_string(&b, output if output != "" else "null")
	strings.write_string(&b, `,"attempt":`)
	strings.write_int(&b, use)
	strings.write_string(&b, `,"backend":"local","completedAt":`)
	sc.write_json_string(&b, stamp)
	strings.write_string(&b, `,"cost":0,"durationMs":0,"executionId":`)
	sc.write_json_string(&b, fmt.aprintf("%s:%s.%d", run.id, step.id, use, allocator = run.a))
	strings.write_string(&b, `,"failureKind":`)
	if failure == "" {strings.write_string(&b, "null")} else {sc.write_json_string(&b, failure)}
	strings.write_string(&b, `,"inputSnapshot":{},"metadata":{},"nodeId":`)
	sc.write_json_string(&b, step.node.id)
	strings.write_string(&b, `,"outputDigest":`)
	if output == "" {strings.write_string(&b, "null")} else {sc.write_json_string(&b, hex_of(output, run.a))}
	strings.write_string(&b, `,"startedAt":`)
	sc.write_json_string(&b, stamp)
	strings.write_string(&b, `,"status":`)
	sc.write_json_string(&b, sc.STATUS_NAMES[status])
	strings.write_string(&b, `,"stepId":`)
	sc.write_json_string(&b, step.id)
	strings.write_string(&b, `,"tokens":0}`)
	return strings.to_string(b)
}

@(private = "file")
Recovery_End :: struct {
	status: sc.Status,
	code:   int,
	ok:     bool, // false when a commit was refused
}

// Runs from `start` until the workflow ends, suspends, fails or spends the budget.
@(private = "file")
recovery_drive :: proc(run: ^Recovery_Run, start, budget: int) -> Recovery_End {
	at := start
	current := "" if at == tc.NO_STEP else run.flow.steps[at].id
	if !commit(run, "", .Running, "", current, "") {return {}}
	executed := 0
	for at != tc.NO_STEP {
		step := run.flow.steps[at]
		if (budget > 0 && executed == budget) || executed == tc.MAX_STEP_VISITS {
			return {.Failed, 1, commit(run, "", .Failed, MAX_STEPS_FAILURE, step.id, "")}
		}
		message, delivered, pending := pending_message(run, step.id)
		output: tc.Json
		switch step.node.kind {
		case .Select:
			return {} // selector graphs are refused in load_flow
		case .Handover:
			if !pending {return {.Suspended, EXIT_SUSPENDED, commit(run, "", .Suspended, "", step.id, "")}}
			output = delivered
		case .Compose:
			if pending {merge(&run.variables, delivered)}
			composed, ok := tc.compose(step.node.payload, &run.variables, run.a)
			if !ok || composed.kind != .Object {
				run.uses[at] += 1
				payload := execution_payload(run, at, .Failed, "", STEP_FAILURE)
				return {.Failed, 1, commit(run, payload, .Failed, STEP_FAILURE, step.id, "")}
			}
			output = composed
		}
		executed += 1
		run.uses[at] += 1
		merge(&run.variables, output)
		next, converging := recovery_advance(run, at)
		text := tc.json_text(output, true, run.a)
		if !converging {
			payload := execution_payload(run, at, .Failed, text, tc.LOOP_NOT_CONVERGING)
			return {.Failed, EXIT_NOT_CONVERGING, commit(run, payload, .Failed, tc.LOOP_NOT_CONVERGING, step.id, message)}
		}
		payload := execution_payload(run, at, .Completed, text, "")
		status: sc.Status = .Completed if next == tc.NO_STEP else .Running
		following := step.id if next == tc.NO_STEP else run.flow.steps[next].id
		if !commit(run, payload, status, "", following, message) {return {}}
		at = next
	}
	if start == tc.NO_STEP && !commit(run, "", .Completed, "", current, "") {return {}}
	return {.Completed, 0, true}
}

// The registered definition visible in the scope, checked before any write.
@(private = "file")
load_flow :: proc(run: ^Recovery_Run, req: Recovery_Request) -> (refusal: string) {
	root, ok := tc.json_parse(run.header, run.a)
	if !ok {return NOT_FOUND_DEFINITION}
	name := text_of(root, "workflowId")
	if _, witnessed := tc.json_get(root, "_nokoRecoveryWitness"); witnessed {return UNVERIFIABLE_WITNESS}
	admitted, present, read := named(run.db, "workflow_execution_admissions", "SELECT count(*) FROM workflow_execution_admissions WHERE session_id=?1", run.id)
	if !read {return STORE_FAILED}
	if present && admitted > 0 {
		evidence, queried := query_text(run.db, "SELECT json_extract(admission_json,'$.workflowEvidence.workflow') FROM workflow_execution_admissions WHERE session_id=?1", []Task_Arg{run.id}, run.a)
		if !queried || (evidence != "" && evidence != name) {return UNVERIFIABLE_WITNESS}
	}
	if req.load == nil {return NOT_FOUND_DEFINITION}
	definition, payloads, found, failed := req.load(req.database, name, req.scope, run.a)
	if failed != "" || !found {return NOT_FOUND_DEFINITION}
	flow, valid := tc.workflow_parse(name, definition, payloads, run.a)
	if !valid || flow.has_select {return UNSUPPORTED_ROUTE}
	for step in flow.steps {
		if step.call.workflow != "" {return UNSUPPORTED_ROUTE}
	}
	run.flow = flow
	return ""
}

@(private = "file")
reachable :: proc(flow: tc.Workflow, target: int, a: mem.Allocator) -> bool {
	seen := make([]bool, len(flow.steps), a)
	pending := make([dynamic]int, a)
	append(&pending, 0)
	for len(pending) > 0 {
		at := pop(&pending)
		if at == tc.NO_STEP || seen[at] {continue}
		seen[at] = true
		step := flow.steps[at]
		append(&pending, tc.forward_step(flow, at))
		if step.loop.limit > 0 {append(&pending, step.loop.to)}
		if step.node.kind == .Handover {
			if resume, given := tc.json_string(step.node.payload, "resumeStepId"); given {append(&pending, tc.step_index(flow, resume))}
		}
	}
	return target != tc.NO_STEP && seen[target]
}

@(private = "file")
supports_continuation :: proc(step: tc.Step, a: mem.Allocator) -> bool {
	if step.node.kind == .Handover {return true}
	return strings.contains(tc.json_text(step.node.payload, true, a), `"{{continuation}}"`)
}

@(private = "file")
running_executions :: proc(payloads: []string, a: mem.Allocator) -> []string {
	ids := make([dynamic]string, a)
	for payload in payloads {
		execution, ok := tc.json_parse(payload, a)
		if ok && text_of(execution, "status") == "running" {append(&ids, text_of(execution, "executionId"))}
	}
	return ids[:]
}

// Acknowledgements must name exactly the interrupted executions.
@(private = "file")
same_ids :: proc(acknowledged, interrupted: []string) -> bool {
	for id in acknowledged {
		found := false
		for other in interrupted {found = found || id == other}
		if !found {return false}
	}
	for other in interrupted {
		found := false
		for id in acknowledged {found = found || id == other}
		if !found {return false}
	}
	return true
}

// Cancels every running execution of one session inside the open transaction.
@(private = "file")
cancel_rows :: proc(run: ^Recovery_Run, failure: string) -> (payloads: []string, ok: bool) {
	out := make([]string, len(run.record.payloads), run.a)
	stamp := now_stamp("", run.a)
	for payload, ordinal in run.record.payloads {
		out[ordinal] = payload
		execution := tc.json_parse(payload, run.a) or_return
		if text_of(execution, "status") != "running" {continue}
		changed := query_text(run.db, "SELECT json_remove(json_set(?1,'$.status','cancelled','$.failureKind',?2,'$.completedAt',?3,'$.acceptedOutput',NULL,'$.outputDigest',NULL),'$.metadata.pendingRoutePublication')", []Task_Arg{payload, failure, stamp}, run.a) or_return
		digest := put_payload(run.db, run.root, changed, run.a) or_return
		if !task_write(run.db, "UPDATE workflow_runtime_executions SET root_session_id=?3,payload_sha256=?4 WHERE session_id=?1 AND ordinal=?2", []Task_Arg{run.id, i64(ordinal), run.root, digest}, 1) {return}
		out[ordinal] = changed
	}
	return out, true
}

// Loads one verified session into a run that shares this database handle.
@(private)
load_run :: proc(db: rawptr, id: string, a: mem.Allocator) -> (run: Recovery_Run, ok: bool) {
	run = {db = db, id = id, a = a}
	if history_load(db, id, &run.record, a) != .None || !run.record.found {return run, false}
	run.header = run.record.header_text
	root := tc.json_parse(run.header, a) or_return
	run.root = text_of(root, "rootSessionId")
	return run, run.root != ""
}

@(private)
status_in :: proc(run: ^Recovery_Run) -> (sc.Status, bool) {
	value, ok := json_field(run.header, "status", run.a)
	if !ok {return .Created, false}
	return sc.status_of(value.text)
}

// Cancels the orphan and every live session below it, then releases the claims.
@(private = "file")
cancel_session :: proc(run: ^Recovery_Run, depth: int) -> bool {
	if depth > tc.MAX_WORKFLOW_DEPTH {return false}
	payloads := cancel_rows(run, CANCELLED_FAILURE) or_return
	write_header(run, .Cancelled, CANCELLED_FAILURE, "", payloads) or_return
	if claims := history_has_table(run.db, "workflow_session_claims") or_return; claims {
		task_write(run.db, "UPDATE workflow_session_claims SET phase='released' WHERE session_id=?1 AND phase IN ('reserved','active')", []Task_Arg{run.id}) or_return
	}
	children := query_text(run.db, "SELECT group_concat(session_id,' ') FROM workflow_runtime_snapshots WHERE parent_session_id=?1 AND json_extract(header_json,'$.status') IN ('created','running','suspended')", []Task_Arg{run.id}, run.a) or_return
	for child in strings.fields(children, run.a) {
		below := load_run(run.db, child, run.a) or_return
		cancel_session(&below, depth + 1) or_return
	}
	return true
}

@(private = "file")
cancel_interrupted :: proc(run: ^Recovery_Run, req: Recovery_Request) -> Recovery_Reply {
	if !task_write(run.db, "BEGIN IMMEDIATE") {return reply_failure(STORE_FAILED, run.a)}
	committed := false
	defer if !committed {_ = task_write(run.db, "ROLLBACK")}
	if !cancel_session(run, 0) || !task_write(run.db, "COMMIT") {return reply_failure(STORE_FAILED, run.a)}
	committed = true
	b := strings.builder_make(run.a)
	sc.write_session_status(&b, run.id, .Cancelled, req.json_output)
	return {code = 0, out = strings.to_string(b)}
}

@(private = "file")
continuation_id :: proc(run: ^Recovery_Run, step, anchor, payload: string) -> string {
	b := strings.builder_make(run.a)
	strings.write_byte(&b, '[')
	for part in ([]string{run.id, step, anchor}) {
		sc.write_json_string(&b, part)
		strings.write_byte(&b, ',')
	}
	strings.write_string(&b, payload)
	strings.write_byte(&b, ']')
	return strings.concatenate({CONTINUATION_PREFIX, hex_of(strings.to_string(b), run.a)[:32]}, run.a)
}

// The latest accepted execution of the session.
@(private = "file")
anchor_of :: proc(run: ^Recovery_Run) -> string {
	#reverse for payload in run.record.payloads {
		execution, ok := tc.json_parse(payload, run.a)
		if !ok || text_of(execution, "status") != "completed" {continue}
		if output, given := tc.json_get(execution, "acceptedOutput"); given && output.kind == .Object {return text_of(execution, "executionId")}
	}
	return ""
}

@(private = "file")
append_message :: proc(run: ^Recovery_Run, id, step, anchor, payload: string) -> bool {
	if !task_write(run.db, "BEGIN IMMEDIATE") {return false}
	committed := false
	defer if !committed {_ = task_write(run.db, "ROLLBACK")}
	if !task_write(run.db, "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.messages',json_insert(COALESCE(json_extract(header_json,'$.messages'),json('[]')),'$[#]',json_object('communicationId',?3,'toStepId',?4,'sourceStepExecutionId',?5,'deliveryKind','direct','lifecycleStatus','delivered','createdOrder',(SELECT COALESCE(max(json_extract(m.value,'$.createdOrder')),0)+1 FROM json_each(header_json,'$.messages') m),'payload',json_object('continuation',json(?6))))) WHERE session_id=?1 AND header_json=?2",
		[]Task_Arg{run.id, run.header, id, step, anchor, payload}, 1) {
		return false
	}
	if !reread_header(run) || !task_write(run.db, "COMMIT") {return false}
	committed = true
	return true
}

// A derived destination. The source rows are only read.
@(private = "file")
Derivation :: struct {
	step:     string,
	preserve: bool,
	payloads: []string, // accepted executions before the target step
}

@(private = "file")
derive_prefix :: proc(run: ^Recovery_Run, step: string, preserve: bool) -> []string {
	out := make([dynamic]string, run.a)
	if !preserve {return out[:]}
	for payload in run.record.payloads {
		execution, ok := tc.json_parse(payload, run.a)
		if !ok || text_of(execution, "stepId") == step {break}
		if text_of(execution, "status") != "completed" {continue}
		imported, queried := query_text(run.db, "SELECT json_set(?1,'$.metadata.importedFrom',json_object('sessionId',?2,'executionId',?3))", []Task_Arg{payload, run.id, text_of(execution, "executionId")}, run.a)
		if !queried || imported == "" {break}
		append(&out, imported)
	}
	return out[:]
}

@(private = "file")
random_session_id :: proc(a: mem.Allocator) -> string {
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	b := strings.builder_make(a)
	strings.write_string(&b, "session-")
	for value in raw {fmt.sbprintf(&b, "%02x", value)}
	return strings.to_string(b)
}

// Publishes the destination snapshot, its rows and its ownership at once.
@(private = "file")
publish_derived :: proc(source: ^Recovery_Run, child: string, plan: Derivation) -> bool {
	db := source.db
	if !task_write(db, "BEGIN IMMEDIATE") {return false}
	committed := false
	defer if !committed {_ = task_write(db, "ROLLBACK")}
	fresh, read := query_text(db, "SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?1", []Task_Arg{source.id}, source.a)
	if !read || fresh != source.header {return false}
	header := tc.json_parse(source.header, source.a) or_return
	parent := text_of(header, "parentSessionId")
	root := source.root
	if plan.preserve {
		parent = source.id
	} else if parent == "" {
		root = child
	}
	last := ""
	if len(plan.payloads) > 0 {
		execution := tc.json_parse(plan.payloads[len(plan.payloads) - 1], source.a) or_return
		last = text_of(execution, "executionId")
	}
	stamp := now_stamp("", source.a)
	text := query_text(db, "SELECT json_set(?1,'$.sessionId',?2,'$.rootSessionId',?3,'$.parentSessionId',NULLIF(?4,''),'$.status','created','$.failureKind',NULL,'$.createdAt',?5,'$.updatedAt',?5,'$.currentStepId',?6,'$.messages',json('[]'),'$._rielaExecutionCount',?7,'$._rielaExecutionWitness',?8,'$.recoveryLineage',json_object('sourceSessionId',?9,'targetStepId',?6,'lastMatchingExecutionId',NULLIF(?10,''),'rootSessionId',?3,'childSessionId',?2,'attemptNumber',COALESCE(json_extract(?1,'$.recoveryLineage.attemptNumber'),1)+1))",
		[]Task_Arg{source.header, child, root, parent, stamp, plan.step, i64(len(plan.payloads)), witness_text(plan.payloads, source.a), source.id, last}, source.a) or_return
	if !task_write(db, "INSERT INTO workflow_runtime_snapshots(session_id,root_session_id,parent_session_id,header_json) VALUES(?1,?2,NULLIF(?3,''),?4)", []Task_Arg{child, root, parent, text}, 1) {return false}
	for payload, ordinal in plan.payloads {
		add_execution(db, child, root, payload, ordinal, source.a) or_return
	}
	if !task_write(db, "INSERT INTO workflow_execution_owners(session_id,owner,workflow_name) VALUES(?1,?2,?3)", []Task_Arg{child, sc.LOCAL_OWNER, text_of(header, "workflowId")}, 1) {return false}
	admissions := history_has_table(db, "workflow_execution_admissions") or_return
	if admissions && !task_write(db, "INSERT INTO workflow_execution_admissions(session_id,admission_json) SELECT ?2,json_set(admission_json,'$.sessionId',?2) FROM workflow_execution_admissions WHERE session_id=?1", []Task_Arg{source.id, child}) {return false}
	task_write(db, "COMMIT") or_return
	committed = true
	return true
}

// Creates a locked destination session and drives it from the target step.
@(private = "file")
run_derived :: proc(source: ^Recovery_Run, req: Recovery_Request, plan: Derivation) -> (child: string, end: Recovery_End, failure: string) {
	child = random_session_id(source.a)
	fd, held, locked := lock_session(req.database, child, source.a)
	if !locked || held {return child, {}, STORE_FAILED}
	defer posix.close(fd)
	if !publish_derived(source, child, plan) {return child, {}, STORE_FAILED}
	run, loaded := load_run(source.db, child, source.a)
	if !loaded {return child, {}, STORE_FAILED}
	run.flow = source.flow
	// The prefix only rebuilds variables and step uses. The target runs next.
	if _, ok := replay_history(&run, run.record.payloads); !ok {reset_walk(&run)}
	end = recovery_drive(&run, tc.step_index(run.flow, plan.step), req.max_steps)
	return child, end, "" if end.ok else STORE_FAILED
}

@(private = "file")
refusal_reply :: proc(decision: sc.Decision, detail: string, interrupted: []string, a: mem.Allocator) -> Recovery_Reply {
	text := detail if decision == .Refuse_Unavailable else sc.refusal_text(decision)
	if decision == .Refuse_Interrupted_Ack {
		text = strings.concatenate({text, ": ", strings.join(interrupted, " ", a)}, a)
	}
	return reply_failure(text, a, 2 if decision == .Refuse_Continue_Unsupported else 1)
}

// A request against an explicit native run store. Exactly one of root and
// profile_root is set.
Native_Request :: struct {
	root, profile_root, profile: string,
	id, step:                    string,
	action:                      sc.Action,
	cancel, preserve, retry:     bool,
	acknowledged:                bool,
	max_steps:                   u64,
}

@(private = "file")
native_root :: proc(req: Native_Request, buf: []u8) -> (root: string, ok: bool) {
	if req.root != "" {return req.root, true}
	loc, resolved := lc.resolve(req.profile_root, req.profile)
	if resolved != .None {return}
	state := lc.open_state(loc)
	if lc.reload(&state) != .None {return}
	snap, admitted := lc.current(&state)
	if !admitted {return}
	base_buf: [lc.MAX_PATH_BYTES + 1]u8
	base := lc.data_root(&loc, base_buf[:]) or_return
	leaf, _ := lc.effective(&snap.settings, .Run_Store)
	return lc.join_path(buf, base, lc.locator_name(&loc), leaf)
}

@(private = "file")
native_receipt :: proc(id, revision: u64, terminal: bool, a: mem.Allocator) -> string {
	b := strings.builder_make(a)
	strings.write_string(&b, `{"revision":`)
	strings.write_u64(&b, revision)
	strings.write_string(&b, `,"sessionId":"`)
	strings.write_u64(&b, id)
	strings.write_string(&b, `","terminal":`)
	strings.write_string(&b, "true}\n" if terminal else "false}\n")
	return strings.to_string(b)
}

// Only confirmed receipts are reported. Effects go through the fenced library
// calls, which write nothing unless the stored revision is the one read here.
session_native :: proc(req: Native_Request, a: mem.Allocator) -> Recovery_Reply {
	id, canonical := canonical_run_id(req.id)
	if !canonical || id == 0 {return reply_failure("invalid session id", a)}
	buf: [lc.MAX_PATH_BYTES + 1]u8
	root, located := native_root(req, buf[:])
	if !located {return reply_failure("session store unavailable", a)}
	receipt, reason := session_read(root, id)
	if reason != .None {return reply_failure("session store unavailable", a)}
	ended := receipt.terminal.cause != .None

	switch req.action {
	case .Progress:
		return {out = native_receipt(id, receipt.revision, ended, a)}
	case .Step_Runs:
		return reply_failure("native stores record no step run rows", a)
	case .Continue:
		return reply_failure("continuation is not supported for a native store; nothing was changed", a, 2)
	case .Resume:
		if req.cancel || req.retry || req.acknowledged || req.max_steps != 0 {
			return reply_failure("this recovery option is not supported for a native store; nothing was changed", a, 2)
		}
		if ended {return {out = native_receipt(id, receipt.revision, true, a)}}
		report: Report
		code := library_resume({root = root, run_id = id, expected_revision = receipt.revision}, a, &report)
		after, confirmed := session_read(root, id)
		if confirmed != .None {return reply_failure("resume receipt unconfirmed", a)}
		reply := Recovery_Reply{code = code, out = native_receipt(id, after.revision, after.terminal.cause != .None, a)}
		if code != 0 {reply.errors = strings.clone(string(report.code[:report.code_len]), a)}
		return reply
	case .Rerun:
		if req.preserve {return reply_failure("--preserve-history is not supported for a native store; nothing was changed", a, 2)}
		if req.max_steps > u64(max(u32)) {return reply_failure("invalid max steps", a)}
		raw: [8]u8
		crypto.rand_bytes(raw[:])
		child: u64
		for value in raw {child = child << 8 | u64(value)}
		child = max(child, 1)
		report: Report
		outcome: Derive_Outcome
		code := rerun_derive_fenced({root = root, parent = id, child = child, step_id = req.step, max_steps = u32(req.max_steps)}, receipt.revision, native_platform(), a, &report, &outcome)
		if !outcome.published {return reply_failure(string(report.code[:report.code_len]), a)}
		published, confirmed := session_read(root, child)
		if confirmed != .None {return reply_failure("rerun receipt unconfirmed", a)}
		return {code = code, out = native_receipt(child, published.revision, published.terminal.cause != .None, a)}
	}
	return reply_failure("invalid arguments", a, 2)
}

// Takes the session lock, reads the facts again, decides once and performs the
// authorized effect.
// The generic session commands have no live event head or reply grant.
// Check custody before opening their writer, which uses a different journal
// policy. Repeat under the session lock on the actual write connection.
@(private)
inbound_generic_custody :: proc(db: rawptr, id: string) -> (owned, ok: bool) {
	present := history_has_table(db, "workflow_inbound_bindings") or_return
	if !present {return false, true}
	n := task_count(db, "SELECT count(*) FROM workflow_inbound_bindings WHERE session_id=?1", {id}) or_return
	return n != 0, true
}

@(private)
inbound_generic_read :: proc(database, id: string, a: mem.Allocator) -> (owned, ok: bool) {
	name, allocation := strings.clone_to_cstring(database, a)
	if allocation != nil {return}
	db: rawptr
	rc := sqlite3_open_v2(name, &db, 0x1 | 0x01000000, nil)
	if rc == 0 && task_write(db, "PRAGMA busy_timeout=5000") {
		owned, ok = inbound_generic_custody(db, id)
	}
	if db != nil && sqlite3_close(db) != 0 {return false, false}
	return
}

session_recover :: proc(req: Recovery_Request, a: mem.Allocator) -> Recovery_Reply {
	if !sc.session_id_ok(req.id) || !history_database_ok(req.database, a) {return reply_failure("session store unavailable", a)}
	fd, held, locked := lock_session(req.database, req.id, a)
	if !locked {return reply_failure("session store unavailable", a)}
	if held {return reply_failure(sc.refusal_text(.Refuse_Locked), a)}
	defer posix.close(fd)
	owned, checked := inbound_generic_read(req.database, req.id, a)
	if !checked {return reply_failure("session store unavailable", a)}
	if owned {return reply_failure("reply sessions recover through events serve", a)}
	db, opened := open_writer(req.database, a)
	if !opened {return reply_failure("session store unavailable", a)}
	defer _ = sqlite3_close(db)
	owned, checked = inbound_generic_custody(db, req.id)
	if !checked {return reply_failure("session store unavailable", a)}
	if owned {return reply_failure("reply sessions recover through events serve", a)}
	run, loaded := load_run(db, req.id, a)
	if !loaded {return reply_failure("session history digest mismatch", a)}
	status, known := status_in(&run)
	if !known {return reply_failure("session history digest mismatch", a)}

	facts := sc.Facts{
		action = req.action, found = true, status = status, owner = run.record.owner,
		retirement = run.record.retirement, input = req.input, cancel_interrupted = req.cancel,
		acknowledged = len(req.acknowledged) > 0, revision_match = run.header == req.observed,
	}
	leases, _, leases_read := named(db, "work_leases", "SELECT count(*) FROM work_leases WHERE session_id=?1 AND state='active'", req.id)
	claims, protocol, claims_read := named(db, "workflow_claim_protocol", "SELECT count(*) FROM workflow_claim_protocol WHERE session_id=?1", req.id)
	work, _, work_read := named(db, "work_attempts", "SELECT count(*) FROM work_attempts WHERE session_id=?1", req.id)
	fanout, _, fanout_read := named(db, "workflow_local_fanout_child_claims", "SELECT count(*) FROM workflow_local_fanout_child_claims WHERE child_session_id=?1", req.id)
	if !leases_read || !claims_read || !work_read || !fanout_read {return reply_failure("session store unavailable", a)}
	facts.locked = leases > 0
	facts.is_claimed = !protocol || claims > 0
	facts.is_work_owned = work > 0
	facts.is_fanout_child = fanout > 0

	interrupted := running_executions(run.record.payloads, a)
	facts.has_interrupted_unknown = len(interrupted) > 0
	facts.ack_matches = same_ids(req.acknowledged, interrupted)

	detail := ""
	target, at := tc.NO_STEP, tc.NO_STEP
	anchor, message_id := "", ""
	if !req.cancel {
		detail = load_flow(&run, req)
		facts.has_workflow = detail == ""
	}
	if facts.has_workflow {
		matched: bool
		at, matched = replay_history(&run, run.record.payloads)
		if req.action == .Rerun {
			target = tc.step_index(run.flow, req.step)
			facts.target_step_valid = reachable(run.flow, target, a)
		} else {
			if !matched {return reply_failure(MISMATCHED_HISTORY, a)}
			if current, ok := json_field(run.header, "currentStepId", a); ok && current.kind == .String {
				if at != tc.NO_STEP && current.text != run.flow.steps[at].id {return reply_failure(MISMATCHED_HISTORY, a)}
			}
		}
		if req.input == .Nonempty && at != tc.NO_STEP {
			step := run.flow.steps[at]
			anchor = anchor_of(&run)
			message_id = continuation_id(&run, step.id, anchor, req.message)
			facts.continuation_supported = supports_continuation(step, a)
			if messages, ok := json_field(run.header, "messages", a); ok {
				for message in messages.items {
					if text_of(message, "communicationId") == message_id {
						facts.same_continuation_present = text_of(message, "toStepId") == step.id
						facts.has_pending_conflict = !facts.same_continuation_present
					} else if text_of(message, "toStepId") == step.id && text_of(message, "sourceStepExecutionId") == anchor &&
					   text_of(message, "lifecycleStatus") == "delivered" &&
					   strings.has_prefix(text_of(message, "communicationId"), CONTINUATION_PREFIX) {
						facts.has_pending_conflict = true
					}
				}
			}
		}
	}

	decision := sc.decide(facts)
	if !sc.mutates(decision) {return refusal_reply(decision, detail, interrupted, a)}
	if decision == .Cancel_Interrupted {return cancel_interrupted(&run, req)}

	b := strings.builder_make(a)
	#partial switch decision {
	case .Rerun_Session:
		plan := Derivation{step = req.step, preserve = req.preserve, payloads = derive_prefix(&run, req.step, req.preserve)}
		child, end, failure := run_derived(&run, req, plan)
		if failure != "" {return reply_failure(failure, a)}
		sc.write_accepted(&b, true, "", child, end.status)
		return {code = 0, out = strings.to_string(b)}
	case .Continue_Append, .Continue_Deduplicated:
		if decision == .Continue_Append && !append_message(&run, message_id, run.flow.steps[at].id, anchor, req.message) {
			return reply_failure(STORE_FAILED, a)
		}
		end := recovery_drive(&run, at, 0)
		if !end.ok {return reply_failure(STORE_FAILED, a)}
		sc.write_accepted(&b, true, "", "", end.status)
		return {code = 0, out = strings.to_string(b)}
	case .Resume_Session:
		// A failed session with an explicit retry or budget gets a fresh child,
		// except that a spent budget is extended in place.
		failure_kind := ""
		if value, ok := json_field(run.header, "failureKind", a); ok && value.kind == .String {failure_kind = value.text}
		derive := status == .Failed && (req.retry_failed || (req.max_steps > 0 && failure_kind != MAX_STEPS_FAILURE))
		if req.retry_failed && status != .Failed {return reply_failure("--retry-failed-step needs a failed session", a)}
		id, end := run.id, Recovery_End{}
		if derive {
			if at == tc.NO_STEP {return reply_failure(MISMATCHED_HISTORY, a)}
			step := run.flow.steps[at].id
			plan := Derivation{step = step, preserve = true, payloads = derive_prefix(&run, step, true)}
			child, child_end, failure := run_derived(&run, req, plan)
			if failure != "" {return reply_failure(failure, a)}
			id, end = child, child_end
		} else {
			if len(interrupted) > 0 {
				// Acknowledged attempts are closed before their steps run again.
				if !task_write(db, "BEGIN IMMEDIATE") {return reply_failure(STORE_FAILED, a)}
				payloads, closed := cancel_rows(&run, INTERRUPTED_FAILURE)
				current := "" if at == tc.NO_STEP else run.flow.steps[at].id
				if !closed || !write_header(&run, .Running, "", current, payloads) || !reread_header(&run) || !task_write(db, "COMMIT") {
					_ = task_write(db, "ROLLBACK")
					return reply_failure(STORE_FAILED, a)
				}
				run.record.payloads = payloads
			}
			end = recovery_drive(&run, at, req.max_steps)
			if !end.ok {return reply_failure(STORE_FAILED, a)}
		}
		sc.write_session_status(&b, id, end.status, req.json_output)
		reply := Recovery_Reply{code = end.code, out = strings.to_string(b)}
		if derive {reply.errors = strings.concatenate({"resumed as session ", id}, a)}
		return reply
	}
	return refusal_reply(decision, detail, interrupted, a)
}
