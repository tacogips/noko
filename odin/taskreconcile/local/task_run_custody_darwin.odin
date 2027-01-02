#+build darwin
package reconcilestore

import "core:mem"
import "core:slice"
import "core:sys/posix"
import tc "../../taskcommand"
import tr ".."

// The immutable inputs of one active registration. Keep the source identity
// alongside the exact definition and payload bytes used by the executor.
Run_Workflow_Pin :: struct {
	definition, payloads, digest, source_kind, source_scope: string,
	revision: i64,
	scope_present: bool,
}

run_workflow_pin :: proc(database, name: string, scope: tc.Scope, allocator := context.allocator) -> (pin: Run_Workflow_Pin, found: bool, message: string) {
	db := Db{allocator = allocator}
	defer db_close(&db)
	absent, failed := read_open(&db, database)
	if absent || failed != "" {return {}, false, failed}
	return read_workflow_pin(&db, name, scope)
}

run_workflow_is_local :: proc(pin: Run_Workflow_Pin) -> bool {
	return pin.source_kind == "user" || (pin.source_kind == "package" &&
		(pin.source_scope == "user" || pin.source_scope == "project"))
}

@(private = "file")
read_workflow_pin :: proc(db: ^Db, name: string, scope: tc.Scope) -> (pin: Run_Workflow_Pin, found: bool, message: string) {
	present, ok := has_table(db, "workflows")
	if !ok {return {}, false, db_message(db)}
	if !present {return}
	names := [tc.Scope]string{.Any = "any", .Project = "project", .User = "user"}
	stmt, prepared := prepare(db, "SELECT definition_json,payloads_json,digest,source_kind,COALESCE(source_scope,''),revision,source_scope IS NOT NULL FROM workflows WHERE id=?1 AND active=1 AND (?2='any' OR (?2='project' AND source_kind='package' AND source_scope='project') OR (?2='user' AND (source_kind='user' OR (source_kind='package' AND source_scope='user'))))", {name, names[scope]})
	if !prepared {return {}, false, db_message(db)}
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == STEP_DONE {return}
	if rc != STEP_ROW {
		db_note(db)
		return {}, false, db_message(db)
	}
	definition, a := column_string(db, stmt, 0)
	payloads, b := column_string(db, stmt, 1)
	digest, c := column_string(db, stmt, 2)
	kind, d := column_string(db, stmt, 3)
	source_scope, e := column_string(db, stmt, 4)
	revision, f := column_integer(stmt, 5)
	scope_present, g := column_integer(stmt, 6)
	if !g || !a || !b || !c || !d || !e || !f {return {}, false, "invalid registered workflow"}
	return {definition, payloads, digest, kind, source_scope, revision, scope_present == 1}, true, ""
}

@(private)
run_credentials_valid :: proc(request: Run_Request) -> bool {
	if len(request.credential) != 32 || len(request.launch_token) != 32 ||
	   request.credential == request.launch_token {return false}
	lease_bytes, launch_bytes: u8
	for i in 0 ..< 32 {
		lease_bytes |= request.credential[i]
		launch_bytes |= request.launch_token[i]
	}
	return lease_bytes != 0 && launch_bytes != 0
}

// Compare the task as parsed from the stored bytes. Preserve the exact JSON
// number spellings and member order used when preparing the plan.
@(private = "file")
same_run_task :: proc(a, b: tc.Json) -> bool {
	if a.kind != b.kind || a.text != b.text || a.boolean != b.boolean ||
	   len(a.keys) != len(b.keys) || len(a.items) != len(b.items) {return false}
	for key, i in a.keys {
		if key != b.keys[i] {return false}
	}
	for item, i in a.items {
		if !same_run_task(item, b.items[i]) {return false}
	}
	return true
}

@(private = "file")
Pinned_Flow :: struct {
	workflow: tc.Workflow,
	height: int, // 0 until traversal completes
	local_source, needs_local_source: bool,
}

@(private = "file")
validate_pinned_flow :: proc(flows: ^map[string]Pinned_Flow, name: string, remaining: int) -> bool {
	if remaining <= 0 {return false}
	flow := &flows^[name]
	if flow == nil {return false}
	if flow.height != 0 {return flow.height <= remaining && flow.height > 0}
	// Mark an active path before following any call edges.
	flow.height = -1
	height := 1
	for step in flow.workflow.steps {
		callee := step.call.workflow
		if callee == "" {continue}
		if !validate_pinned_flow(flows, callee, remaining - 1) {return false}
		child := &flows^[callee]
		if tc.step_index(child.workflow, step.call.entry) == tc.NO_STEP {return false}
		height = max(height, child.height + 1)
		flow.local_source = flow.local_source && child.local_source
		flow.needs_local_source = flow.needs_local_source || child.needs_local_source
	}
	flow.height = height
	return true
}

// Re-read every input through the already-open writer connection before taking
// a lease. Cached records are used only after their complete pin matches.
@(private)
validate_run_inputs :: proc(db: ^Db, payload: string, request: Run_Request, now: tr.Instant, first_start: bool) -> string {
	refused := tc.run_refusal_message(.Not_Runnable)
	task, valid := tc.json_parse(payload, db.allocator)
	if !valid || !same_run_task(task, request.prepared_task) {return refused}
	plan, _ := tc.json_get(task, "plan")
	kind, _ := tc.json_string(plan, "kind")
	workflow, _ := tc.json_get(plan, "workflow")
	name, _ := tc.json_string(workflow, "name")
	scope, scoped := tc.scope_of(workflow)
	if kind != "workflow" || name == "" || name != request.workflow || !scoped {return refused}
	policy, leasable := tc.lease_policy(task)
	if !leasable || request.ttl_nanos != policy.ttl_nanos || request.heartbeat_nanos != policy.heartbeat_nanos ||
	   !run_valid_deadline(now, policy.ttl_nanos) {
		return "invalid task lease policy"
	}

	flows, allocation := make(map[string]Pinned_Flow, len(request.workflows), db.allocator)
	if allocation != nil {return refused}
	for key, expected in request.workflows {
		actual, found, message := read_workflow_pin(db, key, scope)
		if message != "" {return message}
		if !found || actual != expected {return refused}
		parsed, parsed_ok := tc.workflow_parse(key, actual.definition, actual.payloads, db.allocator)
		if !parsed_ok {return refused}
		if _, err := map_insert(&flows, key, Pinned_Flow{
			workflow = parsed, local_source = run_workflow_is_local(actual),
			needs_local_source = parsed.has_select,
		}); err != nil {return refused}
	}
	if !validate_pinned_flow(&flows, name, tc.MAX_WORKFLOW_DEPTH) {return refused}
	root := flows[name]
	if first_start && !tc.local_start_handover_edges_valid(root.workflow) {return refused}
	if root.needs_local_source && !root.local_source {return refused}
	for _, flow in flows {
		if flow.height <= 0 {return refused}
	}
	return ""
}

@(private)
run_valid_deadline :: proc(now: tr.Instant, ttl_nanos: i64) -> bool {
	return now.seconds >= 0 && now.nanos < 1_000_000_000 && ttl_nanos > 0 &&
		ttl_nanos <= max(i64) - i64(now.nanos) &&
		now.seconds <= (max(i64) - i64(now.nanos) - ttl_nanos) / 1_000_000_000
}

// Canonical evidence for the preflighted registrations. Definition and
// payload bytes are independently witnessed so row revision alone is insufficient.
@(private)
pin_manifest :: proc(db: ^Db, pins: map[string]Run_Workflow_Pin) -> (result: string, ok: bool) {
	names, allocation := make([]string, len(pins), db.allocator)
	if allocation != nil {return "", false}
	i := 0
	for name in pins {names[i] = name; i += 1}
	slice.sort(names)
	manifest := "[]"
	for name in names {
		pin := pins[name]
		definition, payloads := digest_hex(db, pin.definition), digest_hex(db, pin.payloads)
		if len(definition) != 64 || len(payloads) != 64 {return "", false}
		manifest = one_text(db, `SELECT json_insert(?1,'$[#]',json_object('name',?2,'definition',?3,
			'payloads',?4,'digest',?5,'sourceKind',?6,'sourceScope',?7,'revision',?8,'sourceScopePresent',?9))`,
			{manifest, name, definition, payloads, pin.digest, pin.source_kind, pin.source_scope, pin.revision, i64(pin.scope_present)}) or_return
	}
	return manifest, true
}

@(private)
register_run :: proc(db: ^Db, store: Located, request: Run_Request, owner: Run_Owner, task_payload, entry: string, version, generation, pid: i64) -> bool {
	if pid <= 0 || len(owner.digest) != 64 || len(owner.launch_digest) != 64 {return false}
	mode := "foreground" if request.mode == .Foreground else "composed"
	manifest := pin_manifest(db, request.workflows) or_return
	tree := digest_hex(db, manifest)
	root := request.workflows[request.workflow]
	report_key: [64]u8
	raw_key := request.report_key
	encode_run_hex(raw_key[:], report_key[:])
	task_contract := run_task_contract(db, task_payload) or_return
	intent := one_text(db, "SELECT intent_id FROM work_tasks WHERE id=?1", {owner.task}) or_return
	if len(tree) != 64 || intent == "" {return false}
	binding := one_text(db, `SELECT json_object(
		'format',1,'ticket',printf('%016llx',?1),'mode',?2,'pid',?3,
		'device',printf('%016llx',?4),'file',printf('%016llx',?5),'directory',printf('%016llx',?6),
		'task',?7,'attempt',?8,'session',?9,'version',?10,'fence',?11,'generation',?12,
		'claimGeneration',?13,'claimOwner',?8,'claimExecution',NULL,'leaseDigest',?14,'launchDigest',?15,'treeDigest',?16,'reportKey',?17,'ttlNanos',?18,'heartbeatNanos',?19,
		'intent',?20,'taskContract',?21,'entry',json(?22),'route','local','visitLimit',?23,'depthLimit',?24,'slot',?25)`,
		{i64(owner.ticket), mode, pid, i64(store.device), i64(store.file_ino),
		 i64(store.directory_ino), owner.task, owner.attempt, owner.session, version, owner.fence,
		 generation, request.claim, owner.digest, owner.launch_digest, tree, string(report_key[:]), owner.ttl_nanos, owner.heartbeat_nanos, intent, task_contract,
		 entry, i64(tc.MAX_STEP_VISITS), i64(tc.MAX_WORKFLOW_DEPTH), i64(owner.slot)}) or_return
	// Older reports and starts without an available OS pin still follow the
	// ordinary path. Only a pinned first Start can be a successor source.
	if generation == 1 {
		host_pin, has_host := run_local_host_pin(db, store)
		intent_pin, has_intent := run_intent_pin(db, intent)
		if has_host && has_intent {
			binding = one_text(db, `SELECT json_set(?1,'$.localHost',?2,'$.intentDigest',?3)`,
				{binding, host_pin, intent_pin}) or_return
		}
	}
	return run(db, "UPDATE work_attempts SET payload_json=json_set(payload_json,'$.custody',json(?2)) WHERE session_id=?1",
		{owner.session, binding}, 1) &&
		run(db, "UPDATE work_evidence SET payload_json=json_set(payload_json,'$.custody',json(?2),'$.registration','queued','$.tree',json(?3),'$.rootDefinition',?4,'$.rootPayloads',?5) WHERE session_id=?1 AND json_extract(payload_json,'$.kind')='workflow'",
		{owner.session, binding, manifest, root.definition, root.payloads}, 1)
}

// Version, fence and state have their own indexed predicates. Everything
// else is part of the exact task and output contract accepted at admission.
@(private)
run_task_contract :: proc(db: ^Db, payload: string) -> (digest: string, ok: bool) {
	contract := one_text(db, "SELECT json_remove(?1,'$.state','$.version','$.fence')", {payload}) or_return
	digest = digest_hex(db, contract)
	return digest, len(digest) == 64
}

@(private)
Run_Registration_Row :: struct {
	binding, phase, mode, manifest: string,
	pid: i64,
	legacy: bool,
}

@(private)
read_run_registration :: proc(db: ^Db, store: Located, session: string) -> (row: Run_Registration_Row, ok: bool) {
	// Both markers must be absent for legacy handling. A partially missing
	// registration cannot silently fall back to the older custody rules.
	legacy := one_integer(db, `SELECT json_type(payload_json,'$.custody') IS NULL AND NOT EXISTS (
		SELECT 1 FROM work_evidence e WHERE e.session_id=?1 AND CASE WHEN json_valid(e.payload_json)
		THEN json_type(e.payload_json,'$.custody') IS NOT NULL OR json_type(e.payload_json,'$.registration') IS NOT NULL
		ELSE 0 END)
		FROM work_attempts WHERE session_id=?1`, {session}) or_return
	if legacy == 1 {return {legacy = true}, true}
	stmt := prepare(db, `SELECT json_extract(a.payload_json,'$.custody'),json_extract(e.payload_json,'$.registration'),
		json_extract(a.payload_json,'$.custody.mode'), json_extract(a.payload_json,'$.custody.pid'),
		json_extract(e.payload_json,'$.tree'), json_extract(a.payload_json,'$.custody.treeDigest'),
		t.payload_json, json_extract(a.payload_json,'$.custody.taskContract')
		FROM work_attempts a
		JOIN work_tasks t ON t.id=a.task_id
		JOIN work_leases l ON l.session_id=a.session_id
		JOIN workflow_session_claims c ON c.session_id=a.session_id
		JOIN work_evidence e ON e.session_id=a.session_id AND e.task_id=t.id
		WHERE a.session_id=?1 AND a.state='running' AND a.launch_phase='started'
		AND t.state='running' AND l.state='active' AND c.phase='active'
		AND NOT EXISTS(SELECT 1 FROM workflow_session_claims x WHERE x.session_id=?1 AND x.phase='active' AND x.generation<>c.generation)
		AND json_extract(e.payload_json,'$.kind') IS 'workflow'
		AND json_extract(e.payload_json,'$.attemptId') IS a.attempt_id
		AND json_extract(e.payload_json,'$.custody') IS json_extract(a.payload_json,'$.custody')
		AND json_extract(a.payload_json,'$.custody.format') IS 1
		AND json_extract(a.payload_json,'$.custody.device') IS printf('%016llx',?2)
		AND json_extract(a.payload_json,'$.custody.file') IS printf('%016llx',?3)
		AND json_extract(a.payload_json,'$.custody.directory') IS printf('%016llx',?4)
		AND json_extract(a.payload_json,'$.custody.session') IS a.session_id
		AND json_extract(a.payload_json,'$.custody.attempt') IS a.attempt_id
		AND json_extract(a.payload_json,'$.custody.task') IS t.id
		AND json_extract(a.payload_json,'$.custody.intent') IS t.intent_id
		AND json_extract(a.payload_json,'$.custody.entry') IS json_extract(a.payload_json,'$.entry')
		AND json_extract(a.payload_json,'$.custody.route') IS 'local'
		AND json_extract(a.payload_json,'$.custody.visitLimit') IS ?5
		AND json_extract(a.payload_json,'$.custody.depthLimit') IS ?6
		AND json_extract(a.payload_json,'$.custody.version') IS t.version
		AND json_extract(a.payload_json,'$.custody.fence') IS t.fence AND l.fence=t.fence
		AND json_extract(a.payload_json,'$.custody.generation') IS a.generation
		AND json_extract(a.payload_json,'$.custody.generation') IS json_extract(a.payload_json,'$.generation')
		AND json_extract(a.payload_json,'$.custody.claimOwner') IS c.owner
		AND json_extract(a.payload_json,'$.custody.claimGeneration') IS c.generation
		AND json_extract(a.payload_json,'$.custody.claimExecution') IS c.execution_id
		AND json_extract(a.payload_json,'$.custody.leaseDigest') IS l.credential_digest
		AND json_extract(a.payload_json,'$.custody.launchDigest') IS json_extract(a.payload_json,'$.launch.tokenDigest')
		AND length(json_extract(a.payload_json,'$.custody.ticket'))=16
		AND json_extract(a.payload_json,'$.custody.ticket')<>'0000000000000000'
		AND NOT EXISTS (SELECT 1 FROM work_attempts x WHERE x.task_id=t.id AND x.session_id<>?1 AND x.generation>=a.generation)`,
		{session, i64(store.device), i64(store.file_ino), i64(store.directory_ino),
		 i64(tc.MAX_STEP_VISITS), i64(tc.MAX_WORKFLOW_DEPTH)}) or_return
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != STEP_ROW {return}
	binding := column_string(db, stmt, 0) or_return
	phase := column_string(db, stmt, 1) or_return
	mode := column_string(db, stmt, 2) or_return
	pid := column_integer(stmt, 3) or_return
	manifest := column_string(db, stmt, 4) or_return
	tree := column_string(db, stmt, 5) or_return
	task_payload := column_string(db, stmt, 6) or_return
	pinned_contract := column_string(db, stmt, 7) or_return
	task_contract := run_task_contract(db, task_payload) or_return
	if task_contract != pinned_contract {return}
	if len(tree) != 64 || tree != digest_hex(db, manifest) || sqlite3_step(stmt) != STEP_DONE {return}
	return {binding, phase, mode, manifest, pid, false}, true
}

@(private)
REGISTRATION_UNVERIFIED :: "task run custody could not be verified"

@(private)
match_run_registration :: proc(db: ^Db, store: Located, owner: Run_Owner, phase: string) -> bool {
	if owner.successor == nil &&
	   (!run_credentials_valid({credential = owner.credential, launch_token = owner.launch_token}) ||
	    digest_hex(db, owner.credential) != owner.digest ||
	    digest_hex(db, owner.launch_token) != owner.launch_digest) {return false}

	row, ok := read_run_registration(db, store, owner.session)
	if !ok || row.legacy || row.phase != phase || row.pid != i64(posix.getpid()) {return false}
	entry_is_successor, read := one_integer(db, "SELECT json_extract(?1,'$.entry.kind') IS 'localSuccessor'", {row.binding})
	if !read || (entry_is_successor == 1) != (owner.successor != nil) {return false}
	if owner.successor != nil && !match_successor_registration(db, store, owner, row) {return false}
	found := one_integer(db, `SELECT json_extract(?1,'$.ticket') IS printf('%016llx',?2)
		AND json_extract(?1,'$.attempt') IS ?3 AND json_extract(?1,'$.task') IS ?4
		AND json_extract(?1,'$.fence') IS ?5 AND json_extract(?1,'$.leaseDigest') IS ?6
		AND json_extract(?1,'$.launchDigest') IS ?7 AND json_extract(?1,'$.generation') IS ?8
		AND json_extract(?1,'$.ttlNanos') IS ?9 AND json_extract(?1,'$.heartbeatNanos') IS ?10
		AND json_extract(?1,'$.slot') IS ?11`,
		{row.binding, i64(owner.ticket), owner.attempt, owner.task, owner.fence, owner.digest, owner.launch_digest, owner.generation, owner.ttl_nanos, owner.heartbeat_nanos, i64(owner.slot)}) or_return
	return found == 1
}

@(private)
set_run_registration :: proc(db: ^Db, owner: Run_Owner, before, after: string) -> bool {
	return run(db, `UPDATE work_evidence SET payload_json=json_set(payload_json,'$.registration',?3)
		WHERE session_id=?1 AND json_extract(payload_json,'$.kind') IS 'workflow'
		AND (?2='' OR json_extract(payload_json,'$.registration') IS ?2)`, {owner.session, before, after}, 1)
}

// Confirmed delivery consumes the queued state before entering the executor.
run_deliver :: proc(database: string, owner: Run_Owner, credential, launch_token: string, fallback_now: tr.Instant, allocator := context.allocator) -> string {
	if owner.successor != nil {return REGISTRATION_UNVERIFIED}
	w := Writer{db = {allocator = allocator}}
	defer writer_end(&w)
	if failure := writer_begin(&w, database); failure != "" {return failure}
	db := &w.db
	if !run_credentials_valid({credential = credential, launch_token = launch_token}) ||
	   digest_hex(db, credential) != owner.digest || digest_hex(db, launch_token) != owner.launch_digest ||
	   !match_run_registration(db, w.located, owner, "queued") {return REGISTRATION_UNVERIFIED}
	now := run_clock(owner.clock, fallback_now)
	seen, ok := observe_owner(db, owner, now)
	if !ok {return db_message(db)}
	stop := tc.lease_stop(seen.lease) if seen.running else tc.Run_Refusal.Lease_Lost
	if stop != .None {return tc.run_refusal_message(stop)}
	if !run_valid_deadline(now, owner.ttl_nanos) {return "invalid task lease policy"}
	if !set_run_registration(db, owner, "queued", "delivered") ||
	   !run(db, "UPDATE work_leases SET expires_at=?2 WHERE session_id=?1 AND state='active' AND fence=?3",
		   {owner.session, stamp_of(db, later(now, owner.ttl_nanos)), owner.fence}, 1) {return db_message(db)}
	return writer_commit(&w)
}

@(private)
can_fence_registered_run :: proc(db: ^Db, registration: Run_Registration_Row, row: Owner_Row, session: Session, now, expiry: tr.Instant) -> bool {
	task, parsed := tc.json_parse(row.task_json, db.allocator)
	if !parsed {return false}
	plan, _ := tc.json_get(task, "plan")
	workflow, _ := tc.json_get(plan, "workflow")
	name, _ := tc.json_string(workflow, "name")
	scope, scoped := tc.scope_of(workflow)
	attempt, attempt_parsed := tc.json_parse(row.attempt_json, db.allocator)
	outcome, _ := tc.json_get(attempt, "outcome")
	source, _ := tc.json_string(attempt, "sessionId")
	root := one_integer(db, `SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id=?1
		AND root_session_id=?1 AND parent_session_id IS NULL AND json_extract(header_json,'$.parentSessionId') IS NULL`, {source}) or_return
	outcomes := one_integer(db, `SELECT count(*) FROM work_evidence WHERE session_id=?1
		AND (json_extract(payload_json,'$.kind') IS 'sessionOutcome' OR json_type(payload_json,'$.report') IS NOT NULL)`, {source}) or_return
	if !attempt_parsed || !scoped || name == "" {return false}
	facts := tc.Orphan_Custody_Facts{
		exact_binding = true, strictly_expired = tr.before(expiry, now),
		verified_root = root == 1 && session.root == source && session.status == "running",
		suspended = session.status == "suspended", outcome_present = outcome.kind != .Null || outcomes != 0,
	}
	switch registration.phase {
	case "stopped":
		facts.registration = .Stopped
	case "delivered":
		facts.registration = .Delivered
		if registration.mode != "foreground" || registration.pid <= 0 || registration.pid > i64(max(i32)) {return false}
		facts.mode = .Foreground
		if posix.kill(posix.pid_t(registration.pid), .NONE) == .OK {
			facts.process = .Present
		} else if posix.errno() == .ESRCH {
			facts.process = .Absent
		}
		facts.committed_prefix = len(session.payloads) != 0
		facts.in_process_tree = verify_in_process_tree(db, name, scope, registration.manifest)
	case:
		return false
	}
	return tc.custody_may_fence(facts)
}

@(private)
verify_in_process_tree :: proc(db: ^Db, root: string, scope: tc.Scope, expected: string) -> bool {
	names, valid := tc.json_parse(expected, db.allocator)
	if !valid || names.kind != .Array || len(names.items) == 0 {return false}
	pins, pin_error := make(map[string]Run_Workflow_Pin, len(names.items), db.allocator)
	flows, flow_error := make(map[string]Pinned_Flow, len(names.items), db.allocator)
	if pin_error != nil || flow_error != nil {return false}
	for item in names.items {
		name, named := tc.json_string(item, "name")
		if !named {return false}
		actual, found, failure := read_workflow_pin(db, name, scope)
		if failure != "" || !found {return false}
		parsed, parsed_ok := tc.workflow_parse(name, actual.definition, actual.payloads, db.allocator)
		if !parsed_ok {return false}
		// The admitted task executor implements these nodes in this process.
		// Any new execution kind needs a separate review of its effect boundary.
		for step in parsed.steps {
			#partial switch step.node.kind {
			case .Compose, .Handover, .Select:
			case: return false
			}
		}
		if _, err := map_insert(&pins, name, actual); err != nil {return false}
		if _, err := map_insert(&flows, name, Pinned_Flow{
			workflow = parsed, local_source = run_workflow_is_local(actual),
			needs_local_source = parsed.has_select,
		}); err != nil {return false}
	}
	actual := pin_manifest(db, pins) or_return
	if actual != expected || !validate_pinned_flow(&flows, root, tc.MAX_WORKFLOW_DEPTH) {return false}
	flow := flows[root]
	return !flow.needs_local_source || flow.local_source
}

@(private)
match_any_run_registration :: proc(db: ^Db, store: Located, owner: Run_Owner, phases: []string) -> bool {
	for phase in phases {
		if match_run_registration(db, store, owner, phase) {return true}
	}
	return false
}

// Called after the leased executor has returned a terminal result and before
// any attempt to publish it. This stores only the stop disposition.
run_mark_stopped :: proc(database: string, owner: Run_Owner, now: tr.Instant, allocator := context.allocator) -> string {
	w := Writer{db = {allocator = allocator}}
	defer writer_end(&w)
	if failure := guarded_begin(&w, database, owner, now); failure != "" {return failure}
	if !set_run_registration(&w.db, owner, "delivered", "stopped") {return db_message(&w.db)}
	return writer_commit(&w)
}

// Existing scoped reader for session commands. Admission uses the complete pin.
run_workflow :: proc(database, name: string, scope: tc.Scope, allocator := context.allocator) -> (string, string, bool, string) {
	pin, found, failed := run_workflow_pin(database, name, scope, allocator)
	return pin.definition, pin.payloads, found, failed
}

@(private)
confirm_admission :: proc(database: string, owner: Run_Owner, allocator: mem.Allocator) -> bool {
	w := Writer{db = {allocator = allocator}}
	opened := writer_begin(&w, database) == ""
	confirmed := opened && match_run_registration(&w.db, w.located, owner, "queued")
	clean := writer_end_checked(&w)
	return confirmed && clean
}

@(private)
begin_run_publication :: proc(database: string, owner: Run_Owner, fallback_now: tr.Instant, allocator: mem.Allocator) -> (marked: bool, message: string) {
	w := Writer{db = {allocator = allocator}}
	if failure := writer_begin(&w, database); failure != "" {
		_ = writer_end_checked(&w)
		return false, failure
	}
	marked = match_run_registration(&w.db, w.located, owner, "stopped")
	if marked {
		facts, checked := lease_facts(&w.db, owner, run_clock(owner.clock, fallback_now))
		if !checked {
			message = db_message(&w.db)
		} else if stop := tc.lease_stop(facts); stop != .None {
			// The publication transaction reports the established refusal.
			marked = false
		} else if !set_run_registration(&w.db, owner, "stopped", "publishing") {
			message = db_message(&w.db)
		} else {
			message = writer_commit(&w)
		}
	}
	if !writer_end_checked(&w) {return false, REGISTRATION_UNVERIFIED}
	return marked && message == "", message
}

@(private)
restore_stopped_run :: proc(database: string, owner: Run_Owner, allocator: mem.Allocator) {
	w := Writer{db = {allocator = allocator}}
	defer writer_end(&w)
	if writer_begin(&w, database) != "" || !match_run_registration(&w.db, w.located, owner, "publishing") {return}
	if set_run_registration(&w.db, owner, "publishing", "stopped") {_ = writer_commit(&w)}
}
