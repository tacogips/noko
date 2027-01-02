#+build darwin
package main

// The GraphQL side of `noko task serve --attempts`: the one granted mutation and
// a query placeholder that always denies.
//
// Each request is first executed by the pinned engine against a probe resolver
// that opens nothing and answers with the largest payload. Selection, coercion,
// scope and response bounds are settled there. Only then does one second
// execution apply the command.

import "core:crypto"
import "core:mem"
import "core:strings"
import "core:time"
import flowapi "../../flowapi"
import runhost "../../runhost"
import rs "../../runtimesession"
import ta "../../taskattempt"
import wb "../../workboard"
import store "../../workboard/store"
import workcli "../../workcli"
import gql "../../../vendor/odin-graphql/graphql"
import "core:sys/posix"

TASK_QUERY_FIELD :: "attemptUnavailable"
TASK_TOKEN_CHARS :: 43
// Selected exactly once by a claim. Never a real token.
TASK_PROBE_TOKEN :: "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~"
TASK_SNAPSHOT_BYTES :: 16 * 1024

Attempt_Schema :: struct {
	error_fields:  [2]gql.Field_Def,
	packet_fields: [5]gql.Field_Def,
	take_fields:   [9]gql.Field_Def,
	beat_fields:   [5]gql.Field_Def,
	report_fields: [5]gql.Field_Def,
	take_inputs:   [8]gql.Input_Field,
	report_inputs: [4]gql.Input_Field,
	types:         [7]gql.Type_Def,
	args:          [2]gql.Input_Field,
	queries:       [1]gql.Root,
	mutations:     [1]gql.Root,
	schema:        gql.Schema,
}

Attempt_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Attempt_Schema,
	principal: u8, // its address is the one principal of this launch
	grant:     Task_Grant,
	binding:   Task_Binding,
	probing:   bool,
	calls:     int,
}

attempt_principal :: proc(server: ^Attempt_Server) -> rawptr {
	return rawptr(&server.principal)
}

attempt_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

@(private = "file")
task_schema_init :: proc(server: ^Attempt_Server) {
	s := &server.schema
	s^ = {}
	s.error_fields = {{name = "code", type = gql.ty_nn("String")}, {name = "message", type = gql.ty_nn("String")}}
	s.packet_fields = {
		{name = "handoverId", type = gql.ty_nn("String")},
		{name = "taskId", type = gql.ty_nn("String")},
		{name = "digest", type = gql.ty_nn("String")},
		{name = "reasonKind", type = gql.ty_nn("String")},
		{name = "resumeStepId", type = gql.ty_nn("String")},
	}
	s.take_fields = {
		{name = "hostId", type = gql.ty("String")},
		{name = "attemptId", type = gql.ty("String")},
		{name = "sessionId", type = gql.ty("String")},
		{name = "fence", type = gql.ty("Int")},
		{name = "expiresAt", type = gql.ty("String")},
		{name = "heartbeatToken", type = gql.ty("String")},
		{name = "heartbeatMs", type = gql.ty("Int")},
		{name = "packet", type = gql.ty("HandoverPacket")},
		{name = "errors", type = gql.ty_nn_list_nn_items("TaskError")},
	}
	s.beat_fields = {
		{name = "attemptId", type = gql.ty("String")},
		{name = "fence", type = gql.ty("Int")},
		{name = "expiresAt", type = gql.ty("String")},
		{name = "fenced", type = gql.ty("Boolean")},
		{name = "errors", type = gql.ty_nn_list_nn_items("TaskError")},
	}
	s.report_fields = {
		{name = "attemptId", type = gql.ty("String")},
		{name = "taskState", type = gql.ty("String")},
		{name = "decisionKind", type = gql.ty("String")},
		{name = "handoverId", type = gql.ty("String")},
		{name = "errors", type = gql.ty_nn_list_nn_items("TaskError")},
	}
	s.take_inputs = {
		{name = "taskId", type = gql.ty_nn("String")},
		{name = "handoverId", type = gql.ty("String")},
		{name = "principal", type = gql.ty("String")},
		{name = "hostId", type = gql.ty("String")},
		{name = "traits", type = gql.ty_list_nn_items("String")},
		{name = "backend", type = gql.ty("String")},
		{name = "model", type = gql.ty("String")},
		{name = "forceOrphan", type = gql.ty("Boolean")},
	}
	s.report_inputs = {
		{name = "attemptId", type = gql.ty_nn("String")},
		{name = "token", type = gql.ty_nn("String")},
		{name = "snapshot", type = gql.ty_nn("JSON")},
		{name = "deliverables", type = gql.ty_nn_list_nn_items("JSON")},
	}
	s.types = {
		{name = "TaskError", kind = .Object, fields = s.error_fields[:]},
		{name = "HandoverPacket", kind = .Object, fields = s.packet_fields[:]},
		{name = "TakeoverTaskPayload", kind = .Object, fields = s.take_fields[:]},
		{name = "HeartbeatPayload", kind = .Object, fields = s.beat_fields[:]},
		{name = "ReportPayload", kind = .Object, fields = s.report_fields[:]},
		{name = "TakeoverTaskInput", kind = .Input_Object, inputs = s.take_inputs[:]},
		{name = "ReportAttemptInput", kind = .Input_Object, inputs = s.report_inputs[:]},
	}
	count := 1
	result := "TakeoverTaskPayload"
	switch server.grant.operation {
	case .Takeover:
		s.args[0] = {name = "input", type = gql.ty_nn("TakeoverTaskInput")}
	case .Heartbeat:
		s.args[0] = {name = "attemptId", type = gql.ty_nn("String")}
		s.args[1] = {name = "token", type = gql.ty_nn("String")}
		count = 2
		result = "HeartbeatPayload"
	case .Report:
		s.args[0] = {name = "input", type = gql.ty_nn("ReportAttemptInput")}
		result = "ReportPayload"
	}
	s.queries[0] = {name = TASK_QUERY_FIELD, result = gql.ty("String"), resolve = task_resolve}
	s.mutations[0] = {name = task_field_name(server.grant.operation), args = s.args[:count], result = gql.ty_nn(result), resolve = task_resolve}
	s.schema = {types = s.types[:], queries = s.queries[:], mutations = s.mutations[:]}
}

attempt_server_init :: proc(server: ^Attempt_Server, grant: Task_Grant, binding: Task_Binding) {
	server^ = {}
	server.grant, server.binding = grant, binding
	rs.rs_init(&server.session)
	task_schema_init(server)
}

attempt_server_mount_ok :: proc(server: ^Attempt_Server) -> bool {
	_, err := gql.mount(server.schema.schema, task_authorize, rawptr(server), attempt_limits())
	return err == .None
}

@(private = "file")
task_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Attempt_Server)host
	if server == nil {return .Deny}
	allowed := principal != nil && principal == attempt_principal(server) && kind == .Mutation && field == task_field_name(server.grant.operation)
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted {return .Allow}
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// ---- values ----------------------------------------------------------------

@(private = "file")
task_obj :: proc(arena: mem.Allocator, fields: ..gql.Field_Value) -> gql.Value {
	out, err := make([]gql.Field_Value, len(fields), arena)
	if err != nil {return gql.v_null()}
	copy(out, fields)
	return gql.v_obj(out)
}

@(private = "file")
task_str :: proc(arena: mem.Allocator, s: string) -> gql.Value {
	copied, err := strings.clone(s, arena)
	if err != nil {return gql.v_null()}
	return gql.v_str(copied)
}

@(private = "file")
task_text_str :: proc(arena: mem.Allocator, t: ta.Text) -> gql.Value {
	local := t
	return task_str(arena, ta.text_of(&local))
}

@(private = "file")
task_no_errors :: proc() -> gql.Value {
	return gql.v_list(nil)
}

// A domain refusal carries a fixed code and message and no success data.
@(private = "file")
task_refusal :: proc(server: ^Attempt_Server, arena: mem.Allocator, code, message: string) -> gql.Value {
	items, err := make([]gql.Value, 1, arena)
	if err != nil {return gql.v_null()}
	items[0] = task_obj(arena, {"code", gql.v_str(code)}, {"message", gql.v_str(message)})
	errors := gql.v_list(items)
	n := gql.v_null()
	switch server.grant.operation {
	case .Takeover:
		return task_obj(arena, {"hostId", n}, {"attemptId", n}, {"sessionId", n}, {"fence", n}, {"expiresAt", n},
			{"heartbeatToken", n}, {"heartbeatMs", n}, {"packet", n}, {"errors", errors})
	case .Heartbeat:
		return task_obj(arena, {"attemptId", n}, {"fence", n}, {"expiresAt", n}, {"fenced", n}, {"errors", errors})
	case .Report:
		return task_obj(arena, {"attemptId", n}, {"taskState", n}, {"decisionKind", n}, {"handoverId", n}, {"errors", errors})
	}
	return n
}

@(private = "file")
task_success :: proc(server: ^Attempt_Server, arena: mem.Allocator, rec: ^ta.Record, token: string) -> gql.Value {
	stamp: [ta.RFC3339_BYTES]u8
	expiry, _ := ta.rfc3339(rec.expiry_ms, &stamp)
	switch server.grant.operation {
	case .Takeover:
		digest: [64]u8
		HEX := "0123456789abcdef"
		for b, i in rec.source.digest {
			digest[2 * i] = HEX[b >> 4]
			digest[2 * i + 1] = HEX[b & 15]
		}
		packet := task_obj(arena,
			{"handoverId", task_text_str(arena, rec.source.handover)},
			{"taskId", task_str(arena, server.grant.task_text)},
			{"digest", task_str(arena, string(digest[:]))},
			{"reasonKind", gql.v_str(server.grant.packet ? "userPresenceRequired" : "local_handoff")},
			{"resumeStepId", task_text_str(arena, rec.source.resume_step)})
		return task_obj(arena,
			{"hostId", task_text_str(arena, rec.host)},
			{"attemptId", task_text_str(arena, rec.attempt)},
			{"sessionId", task_text_str(arena, rec.session)},
			{"fence", gql.v_int(i64(rec.fence))},
			{"expiresAt", task_str(arena, expiry)},
			{"heartbeatToken", task_str(arena, token)},
			{"heartbeatMs", gql.v_int(i64(ta.HEARTBEAT_MS))},
			{"packet", packet},
			{"errors", task_no_errors()})
	case .Heartbeat:
		return task_obj(arena,
			{"attemptId", task_text_str(arena, rec.attempt)},
			{"fence", gql.v_int(i64(rec.fence))},
			{"expiresAt", task_str(arena, expiry)},
			{"fenced", gql.v_bool(false)},
			{"errors", task_no_errors()})
	case .Report:
		return task_obj(arena,
			{"attemptId", task_text_str(arena, rec.attempt)},
			{"taskState", gql.v_str("done")},
			{"decisionKind", gql.v_str("accept")},
			{"handoverId", task_text_str(arena, rec.source.handover)},
			{"errors", task_no_errors()})
	}
	return gql.v_null()
}

// The largest success payload of the granted operation, built without a store.
@(private = "file")
task_probe_value :: proc(server: ^Attempt_Server, arena: mem.Allocator) -> gql.Value {
	wide: ta.Text
	wide.n = ta.MAX_ID
	for i in 0 ..< ta.MAX_ID {wide.b[i] = '"'}
	rec := ta.Record{
		attempt = wide, session = wide, host = wide, fence = TASK_MAX_WIRE_INT,
		source = ta.Source{handover = wide, resume_step = wide},
	}
	return task_success(server, arena, &rec, TASK_PROBE_TOKEN)
}

// ---- command ---------------------------------------------------------------

@(private = "file")
task_now_ms :: proc() -> u64 {
	return u64(time.to_unix_nanoseconds(time.now()) / 1_000_000)
}

@(private = "file")
task_random_id :: proc(prefix: u8) -> (t: ta.Text) {
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	HEX := "0123456789abcdef"
	t.b[0], t.b[1] = prefix, '-'
	for b, i in raw {
		t.b[2 + 2 * i] = HEX[b >> 4]
		t.b[3 + 2 * i] = HEX[b & 15]
	}
	t.n = 34
	return
}

// Canonical unpadded base64url of 32 system random bytes.
@(private = "file")
task_new_token :: proc(out: ^[TASK_TOKEN_CHARS]u8) {
	ALPHABET := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
	raw: [32]u8
	crypto.rand_bytes(raw[:])
	defer mem.zero_explicit(raw_data(raw[:]), len(raw))
	bits: u32
	have: u32
	n := 0
	for b in raw {
		bits = bits << 8 | u32(b)
		have += 8
		for have >= 6 {
			have -= 6
			out[n] = ALPHABET[(bits >> have) & 63]
			n += 1
		}
		bits &= (1 << have) - 1
	}
	if have > 0 {out[n] = ALPHABET[(bits << (6 - have)) & 63]}
}

// Open the bound board only now: authenticated, selected and in scope.
@(private = "file")
task_apply :: proc(server: ^Attempt_Server, cmd: ^wb.Attempt_Command, arena: mem.Allocator) -> (r: wb.Attempt_Result) {
	dir, opened := workcli.open_board_dir(server.grant.root)
	if !opened {
		r.board = .IO
		return
	}
	defer posix.close(posix.FD(dir))
	st, why := store.open(dir, context.allocator)
	if why != .None {
		r.board = why
		return
	}
	defer store.close(st)
	return store.attempt_apply(st, cmd, context.allocator)
}

@(private = "file")
task_domain_refusal :: proc(server: ^Attempt_Server, arena: mem.Allocator, r: wb.Attempt_Result) -> gql.Value {
	#partial switch r.board {
	case .None:
	case .Missing_Task: return task_refusal(server, arena, "not_found", "task not found")
	case .Indeterminate: return task_refusal(server, arena, "internal", "delivery is uncertain; inspect the board")
	case: return task_refusal(server, arena, "internal", "the board is unavailable")
	}
	#partial switch r.reason {
	case .Foreign_Binding, .Bad_Credential: return task_refusal(server, arena, "unauthorized", "not authorized")
	case .Bad_Source, .Bad_Evidence: return task_refusal(server, arena, "invalid_input", "the evidence is not acceptable")
	}
	return task_refusal(server, arena, "conflict", "the request conflicts with the current attempt")
}

@(private = "file")
task_code_refusal :: proc(server: ^Attempt_Server, arena: mem.Allocator, code: runhost.Task_Code) -> gql.Value {
	name, message := task_code_name(code)
	return task_refusal(server, arena, name, message)
}

@(private = "file")
task_base_command :: proc(server: ^Attempt_Server) -> wb.Attempt_Command {
	return wb.Attempt_Command{
		expected_version = server.grant.expected, revision = server.grant.revision,
		topic = server.grant.topic, task = wb.Task_ID(server.grant.task),
		device = server.binding.device, inode = server.binding.inode,
		now_ms = task_now_ms(), binding = server.binding.lease,
	}
}

@(private = "file")
task_presented :: proc(token: gql.Value) -> ta.Digest {
	return ta.sha256(transmute([]u8)token.s)
}

// An optional input member that may only confirm the grant.
@(private = "file")
task_confirms :: proc(input: gql.Value, name, want: string) -> bool {
	v, ok := gql.value_get(input, name)
	return !ok || v.kind == .Null || (v.kind == .String && v.s == want)
}

// Omitted traits default from trusted placement. Supplied traits must be
// exactly that placement. A board grant places no traits.
@(private = "file")
task_placed_traits :: proc(server: ^Attempt_Server, input: gql.Value) -> bool {
	traits, ok := gql.value_get(input, "traits")
	if !ok || traits.kind == .Null {return true}
	placed := server.binding.sealed.traits
	count := server.binding.sealed.trait_count
	if traits.kind != .List || len(traits.items) != count {return false}
	for i in 0 ..< count {
		found := false
		for item in traits.items {found |= item.kind == .String && item.s == placed[i]}
		if !found {return false}
	}
	return true
}

// No backend or model and no orphan forcing.
@(private = "file")
task_local_input :: proc(input: gql.Value) -> bool {
	for name in ([]string{"backend", "model"}) {
		if v, ok := gql.value_get(input, name); ok && v.kind != .Null {return false}
	}
	force, ok := gql.value_get(input, "forceOrphan")
	return !(ok && force.kind == .Bool && force.b)
}

@(private = "file")
task_take :: proc(server: ^Attempt_Server, input: gql.Value, arena: mem.Allocator) -> gql.Value {
	source := server.binding.source
	handover := server.grant.packet ? server.binding.sealed.handover : ta.text_of(&source.handover)
	id, has_id := gql.value_get(input, "taskId")
	if !has_id || id.kind != .String || id.s != server.grant.task_text ||
	   !task_confirms(input, "handoverId", handover) || !task_local_input(input) {
		return task_refusal(server, arena, "invalid_input", "the input is not acceptable for this grant")
	}
	if !task_confirms(input, "principal", server.grant.principal) || !task_confirms(input, "hostId", server.grant.host) ||
	   !task_placed_traits(server, input) {
		return task_refusal(server, arena, "unauthorized", "not authorized")
	}

	cmd := task_base_command(server)
	cmd.op = .Take
	cmd.source = source
	cmd.binding.actor, _ = ta.text_make(server.grant.principal)
	cmd.binding.host, _ = ta.text_make(server.grant.host)
	cmd.binding.attempt = task_random_id('a')
	cmd.binding.session = task_random_id('s')
	cmd.decision = task_random_id('d')
	token: [TASK_TOKEN_CHARS]u8
	task_new_token(&token)
	defer mem.zero_explicit(raw_data(token[:]), len(token))
	cmd.credential = ta.sha256(token[:])
	if server.grant.packet {
		record, code := task_packet_take(server, &cmd)
		if code != .None {return task_code_refusal(server, arena, code)}
		return task_success(server, arena, &record, string(token[:]))
	}
	r := task_apply(server, &cmd, arena)
	if r.board != .None || r.reason != .None {return task_domain_refusal(server, arena, r)}
	return task_success(server, arena, &r.record, string(token[:]))
}

@(private = "file")
task_heartbeat :: proc(server: ^Attempt_Server, args: gql.Value, arena: mem.Allocator) -> gql.Value {
	id, has_id := gql.value_get(args, "attemptId")
	token, has_token := gql.value_get(args, "token")
	lease := server.binding.lease
	if !has_id || !has_token || id.kind != .String || token.kind != .String || id.s != ta.text_of(&lease.attempt) {
		return task_refusal(server, arena, "unauthorized", "not authorized")
	}
	cmd := task_base_command(server)
	cmd.op = .Beat
	cmd.credential = task_presented(token)
	if server.grant.packet {
		record, code := task_packet_beat(server, &cmd)
		if code != .None {return task_code_refusal(server, arena, code)}
		return task_success(server, arena, &record, "")
	}
	r := task_apply(server, &cmd, arena)
	if r.board != .None || r.reason != .None {return task_domain_refusal(server, arena, r)}
	return task_success(server, arena, &r.record, "")
}

// Read the reported snapshot and inline deliverables. Nothing follows a path.
@(private = "file")
task_evidence :: proc(server: ^Attempt_Server, snapshot, deliverables: gql.Value, arena: mem.Allocator) -> (e: ta.Evidence, payload: ta.Digest, ok: bool) {
	whole := make([dynamic]u8, 0, 4096, arena)
	if !task_canon(&whole, snapshot, 0) || len(whole) > TASK_SNAPSHOT_BYTES {return}
	e.snapshot_ok = ta.digest_equal(ta.sha256(whole[:]), server.binding.snapshot_digest)
	append(&whole, '\n')
	if !task_canon(&whole, deliverables, 0) || len(whole) > 2 * TASK_SNAPSHOT_BYTES {return}
	payload = ta.sha256(whole[:])

	f: [9]gql.Value
	names := [?]string{"sessionId", "parentSessionId", "workflowId", "status", "startedMs", "endedMs", "priorExecutionIds", "steps", "schema"}
	if !task_fields(snapshot, names[:], f[:]) || f[8].kind != .String || f[8].s != "local-terminal-1" {return}
	e.session = task_id_value(f[0]) or_return
	e.has_parent = f[1].kind != .Null
	e.workflow = task_id_value(f[2]) or_return
	e.completed = f[3].kind == .String && f[3].s == "completed"
	e.started_ms = task_int_value(f[4]) or_return
	e.ended_ms = task_int_value(f[5]) or_return
	e.prior = task_list_value(f[6]) or_return
	if f[7].kind != .List || len(f[7].items) > ta.MAX_LIST {return}
	for item, i in f[7].items {
		s: [5]gql.Value
		if !task_fields(item, {"stepId", "executionId", "status", "output", "outputDigest"}, s[:]) {return}
		step: ta.Step
		step.id = task_id_value(s[0]) or_return
		step.execution = task_id_value(s[1]) or_return
		step.completed = s[2].kind == .String && s[2].s == "completed"
		sum := task_hex_value(s[4]) or_return
		step.verified = s[3].kind == .String && len(s[3].s) > 0 && ta.sha256(transmute([]u8)s[3].s) == sum
		e.steps[i] = step
	}
	e.step_count = u8(len(f[7].items))

	if deliverables.kind != .List || len(deliverables.items) > ta.MAX_LIST {return}
	for item, i in deliverables.items {
		d: [2]gql.Value
		if !task_fields(item, {"id", "content"}, d[:]) || d[1].kind != .String || len(d[1].s) > ta.MAX_DELIVERABLE_BYTES {return}
		id := task_id_value(d[0]) or_return
		e.observed.at[i] = ta.Item{id, u64(len(d[1].s)), ta.sha256(transmute([]u8)d[1].s)}
	}
	e.observed.n = u8(len(deliverables.items))
	e.granted = server.binding.granted
	return e, payload, true
}

@(private = "file")
task_report :: proc(server: ^Attempt_Server, input: gql.Value, arena: mem.Allocator) -> gql.Value {
	id, has_id := gql.value_get(input, "attemptId")
	token, has_token := gql.value_get(input, "token")
	snapshot, has_snapshot := gql.value_get(input, "snapshot")
	deliverables, has_deliverables := gql.value_get(input, "deliverables")
	lease := server.binding.lease
	if !has_id || !has_token || id.kind != .String || token.kind != .String || id.s != ta.text_of(&lease.attempt) {
		return task_refusal(server, arena, "unauthorized", "not authorized")
	}
	if !has_snapshot || !has_deliverables {
		return task_refusal(server, arena, "invalid_input", "the evidence is not acceptable")
	}
	evidence, payload, ok := task_evidence(server, snapshot, deliverables, arena)
	if !ok {return task_refusal(server, arena, "invalid_input", "the evidence is not acceptable")}
	cmd := task_base_command(server)
	cmd.op = server.binding.receipt_only ? .Receipt : .Finish
	cmd.credential = task_presented(token)
	cmd.evidence = evidence
	cmd.payload = payload
	if server.grant.packet {
		cmd.decision = task_random_id('d')
		record, code := task_packet_settle(server, &cmd)
		if code != .None {return task_code_refusal(server, arena, code)}
		return task_success(server, arena, &record, "")
	}
	r := task_apply(server, &cmd, arena)
	if r.board != .None || r.reason != .None {return task_domain_refusal(server, arena, r)}
	return task_success(server, arena, &r.record, "")
}

@(private = "file")
task_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Attempt_Server)host
	if server == nil || principal == nil || principal != attempt_principal(server) || kind != .Mutation ||
	   field != task_field_name(server.grant.operation) || server.calls != 0 {
		return {}, .Failed
	}
	server.calls += 1
	if server.probing {return task_probe_value(server, arena), .None}
	input, _ := gql.value_get(args, "input")
	switch server.grant.operation {
	case .Takeover: return task_take(server, input, arena), .None
	case .Heartbeat: return task_heartbeat(server, args, arena), .None
	case .Report: return task_report(server, input, arena), .None
	}
	return {}, .Failed
}

// Production transport callback. Probe failures return before the board opens.
attempt_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Attempt_Server)ctx
	if server == nil || principal == nil || principal != attempt_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	lim := limits
	lim.root_fields = 1
	mounted, err := gql.mount(server.schema.schema, task_authorize, rawptr(server), lim)
	if err != .None {return gql.error_response(.Internal, allocator = allocator), .None}
	server.probing, server.calls = true, 0
	probe, exec_err := gql.execute_single_json(&mounted, principal, body, lim, allocator)
	if exec_err != .None {return gql.error_response(.Internal, allocator = allocator), .None}
	if probe.outcome != .Data {return probe, .None}
	granted := server.calls == 1 &&
		(server.grant.operation != .Takeover || strings.count(string(probe.body), TASK_PROBE_TOKEN) <= 1)
	gql.destroy_response(&probe, allocator)
	if !granted || !rs.rs_dispatch(&server.session) {
		return gql.error_response(.Forbidden, allocator = allocator), .None
	}
	server.probing, server.calls = false, 0
	response, apply_err := gql.execute_single_json(&mounted, principal, body, lim, allocator)
	_ = rs.rs_settle(&server.session, apply_err == .None && response.outcome == .Data)
	runhost.task_cut("task_before_reply")
	return response, apply_err
}
