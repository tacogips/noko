#+build darwin
package authority

import "core:crypto/ed25519"
import ta "../../../../odin/taskattempt"
import "core:fmt"
import "core:sys/posix"

import tc "../../../../odin/taskcommand"
import tr "../../../../odin/taskreconcile"
import local "../../../../odin/taskreconcile/local"

@(private)
SECOND :: i64(1_000_000_000)
@(private)
ISSUED :: 100 * SECOND
@(private)
DEFAULT_TTL :: 40 * SECOND
@(private)
APPROVAL_END :: 130 * SECOND
@(private)
PREDECESSOR :: "source"
@(private)
HANDOVER :: "handover-source"

@(private)
LEASES := [?]string{
	"0123456789abcdefghijklmnopqrstuv",
	"1123456789abcdefghijklmnopqrstuv",
	"2123456789abcdefghijklmnopqrstuv",
}
@(private)
SESSIONS := [?]string{PREDECESSOR, "destination-a", "destination-b"}
@(private)
ATTEMPTS := [?]string{"initial-attempt", "attempt-a", "attempt-b"}
@(private)
CLAIMS := [?]string{"initial-claim", "claim-a", "claim-b"}

@(thread_local, private)
wall: tr.Instant

@(private)
clock :: proc() -> tr.Instant {return wall}

@(private)
at :: proc(nanos: i64) -> tr.Instant {
	return tr.from_unix_nanos(1_700_000_000 * SECOND + nanos)
}

@(private)
workflow_text :: proc(mode: string) -> string {
	if mode == "human" {
		return `{"id":"w","nodes":[{"id":"root","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"repeat":7}}}],"steps":[{"id":"root","nodeId":"root"}]}`
	}
	last_node := `,{"id":"last","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"effect":"{{effect}}"}}}`
	last_steps := `,"transitions":[{"toStepId":"last"}]},{"id":"last","nodeId":"last"`
	if mode == "single" {last_node, last_steps = "", ""}
	return fmt.tprintf(`{{"id":"w","nodes":[
		{{"id":"prefix0","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{{"payload":{{"restored":3}}}}}},
		{{"id":"prefix1","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{{"payload":{{"effect":7}}}}}},
		{{"id":"handover","kind":"plugin","pluginId":"noko/handover-request","version":"1",
		 "config":{{"reason":"userInputRequired","question":{{"id":"q","text":"Continue?"}},"resumeStepId":"next"}}}},
		{{"id":"next","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{{"payload":{{"effect":"{{{{effect}}}}"}}}}}}%s],
		"steps":[{{"id":"prefix0","nodeId":"prefix0","transitions":[{{"toStepId":"prefix1"}}]}},
		{{"id":"prefix1","nodeId":"prefix1","transitions":[{{"toStepId":"handover"}}]}},
		{{"id":"handover","nodeId":"handover","transitions":[{{"toStepId":"next"}}]}},
		{{"id":"next","nodeId":"next"%s}}]}}`, last_node, last_steps)
}

@(private)
seed_workflow :: proc(s: ^Store, mode: string) -> bool {
	human := "true" if mode == "human" else "false"
	verification := `[{"name":"independent-review"}]` if mode == "human" else "[]"
	return write_sql(s, fmt.tprintf("INSERT INTO workflows VALUES('w','%s','{{}}','digest','user',NULL,1,1)", workflow_text(mode))) &&
		write_sql(s, fmt.tprintf(`UPDATE work_tasks SET version=1,fence=0,state='ready',payload_json=
		  '{{"id":"task","intentId":"intent","state":"ready","version":1,"fence":0,"title":"fixture",
		  "instruction":"fixture","dependsOn":[],"plan":{{"kind":"workflow","workflow":{{"name":"w"}}}},
		  "completion":{{"gates":[],"verification":%s,"acceptance":[],"requiresHumanAccept":%s}},
		  "guard":{{"onViolation":"fail","lease":{{"ttlMs":40000,"heartbeatMs":15000}}}},
		  "director":{{"deterministic":{{"rerunOnAdapterFailure":true,"rerunOnNodeTimeout":true,
		  "rerunOnInactivity":true,"recoverOnGateRejection":true,"handoverOnInactivity":false}},
		  "humanEscalation":{{"escalateOnGuardViolation":true}}}},"trigger":{{"kind":"manual"}}}}' WHERE id='task'`, verification, human))
}

@(private)
make_request :: proc(s: ^Store, actor: int) -> (request: local.Run_Request, ok: bool) {
	a := s.allocator
	rows, message := local.read_tasks(s.path, "task", a)
	if message != "" || len(rows) != 1 {return}
	task := tc.json_parse(rows[0], a) or_return
	version_json := tc.json_get(task, "version") or_return
	version := tc.counter_of(version_json) or_return
	pin, found, failure := local.run_workflow_pin(s.path, "w", .Any, a)
	if !found || failure != "" {return}
	pins, allocated := make(map[string]local.Run_Workflow_Pin, 1, a)
	if allocated != nil {return}
	if _, inserted := map_insert(&pins, "w", pin); inserted != nil {return}
	return {
		task = "task", workflow = "w", session = SESSIONS[actor], attempt = ATTEMPTS[actor], claim = CLAIMS[actor],
		decision = "fixture-start", credential = LEASES[actor], launch_token = "0123456789abcdefghijklmnopqrstuw",
		mode = .Foreground, expected_version = version, prepared_task = task, workflows = pins,
		ticket = u64(actor + 1), slot = actor, clock = clock,
		ttl_nanos = DEFAULT_TTL, heartbeat_nanos = tc.DEFAULT_HEARTBEAT_MS * tc.NANOS_PER_MILLI,
	}, true
}

@(private)
admit_predecessor :: proc(s: ^Store, signing: ^ed25519.Private_Key) -> (admitted: local.Run_Owner, ok: bool) {
	request := make_request(s, 0) or_return
	if !ed25519.private_key_generate(signing) {return {}, false}
	ed25519.private_key_public_bytes(signing, request.report_key[:])
	owner, failure, disposition := local.run_admit_registered(s.path, request, wall, {}, s.allocator)
	if failure != "" || disposition != .Committed {return {}, false}
	failure = local.run_deliver(s.path, owner, request.credential, request.launch_token, wall, s.allocator)
	return owner, failure == ""
}

@(private)
execution :: proc(session, step, output: string, status: tc.Session_Status) -> string {
	digest := ta.sha256(transmute([]u8)output)
	hex: [64]u8
	alphabet := "0123456789abcdef"
	for byte, i in digest {
		hex[2*i], hex[2*i+1] = alphabet[byte>>4], alphabet[byte&15]
	}
	stamp: [tr.TIMESTAMP_BYTES]u8
	return fmt.tprintf(`{{"acceptedOutput":%s,"backend":"local","completedAt":"%s","executionId":"%s:%s",
		"failureKind":null,"outputDigest":"%s","status":"%s","stepId":"%s"}}`, output,
		tr.format_rfc3339(wall, .Millis, &stamp), session, step, string(hex[:]), tc.SESSION_STATUS_NAMES[status], step)
}

@(private)
make_pending :: proc(s: ^Store, owner: local.Run_Owner, signing: ^ed25519.Private_Key) -> bool {
	a, db := s.allocator, s.path
	request := make_request(s, 0) or_return
	pin, pinned := request.workflows[request.workflow]
	if !pinned {return false}
	flow := tc.workflow_parse(request.workflow, pin.definition, pin.payloads, a) or_return
	plan := tc.json_get(request.prepared_task, "plan") or_return
	workflow := tc.json_get(plan, "workflow") or_return
	variables := tc.run_initial_variables(request.prepared_task, workflow, "task", a) or_return
	handover := tc.step_index(flow, "handover")
	path, prefix, _ := tc.local_continuation_path(flow, handover, a)
	if path != .Supported {return false}
	for step in prefix {
		index := tc.step_index(flow, step)
		if index == tc.NO_STEP {return false}
		value := tc.compose(flow.steps[index].node.payload, &variables, a) or_return
		output := tc.json_text(value, true, a)
		if output == "" || !tc.run_merge_variables(&variables, value) {return false}
		record := local.Run_Record{session = owner.session, status = .Running, payload = execution(owner.session, step, output, .Completed)}
		if local.run_record(db, owner, record, wall, a) != "" {return false}
	}
	encoded := tc.json_text(tc.variables_object(&variables), true, a)
	ask := tc.json_text(flow.steps[handover].node.payload, true, a)
	record := local.Run_Record{session = owner.session, status = .Suspended, handover = ask,
		payload = execution(owner.session, "handover", "null", .Suspended)}
	return encoded != "" && ask != "" && local.run_suspend_signed(db, owner, record, encoded, signing, wall, a) == ""
}

@(private)
answer :: proc(s: ^Store) -> string {
	return local.answer_task(s.path, {task = "task", principal = "fixture-human", question = "q", question_given = true,
		value = "{}", source = .Json, unique = "answer"}, wall, s.allocator)
}

@(private)
complete_human :: proc(s: ^Store, owner: local.Run_Owner) -> (local.Run_Receipt, string) {
	if failure := local.run_mark_stopped(s.path, owner, wall, s.allocator); failure != "" {return {}, failure}
	record := local.Run_Record{session = owner.session, status = .Completed,
		payload = execution(owner.session, "root", `{"repeat":7}`, .Completed)}
	receipt, failure, _ := local.run_settle(s.path, owner, wall, s.allocator, final_record = &record)
	return receipt, failure
}

@(private)
make_proposal :: proc(s: ^Store, actor: int, ttl, expiry: i64) -> (p: local.Run_Successor_Proposal, failure: string) {
	source, message := local.run_successor_source(s.path, "task", PREDECESSOR, HANDOVER, s.allocator)
	if message != "" {return {}, message}
	return {source = source, destination = SESSIONS[actor], attempt = ATTEMPTS[actor], claim = CLAIMS[actor],
		issuer = "fixture-issuer", instance = "fixture-instance", nonce = SESSIONS[actor],
		pid = i64(posix.getpid()), ttl_nanos = ttl, heartbeat_nanos = tc.DEFAULT_HEARTBEAT_MS * tc.NANOS_PER_MILLI,
		ticket = u64(actor), slot = actor - 1, issued = at(ISSUED), expires = at(expiry),
		lease_digest = local.run_successor_lease_digest(transmute([]u8)LEASES[actor])}, ""
}
