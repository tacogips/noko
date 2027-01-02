// Request execution. A query runs one pass whose resolver calls the owner to
// read. A mutation runs a probe pass that opens nothing and returns the widest
// payload, then one owner call, then a projection pass whose resolver cannot
// reach the owner. Service codes are fixed errors-only replies reserved before
// the owner is entered.
package managergraphql

import "core:fmt"
import "core:mem"
import "core:strings"
import gql "../../vendor/odin-graphql/graphql"
import mp "../managerpolicy"

FIXED_BYTES :: 512

// Members of the local session projection that the historical wire exposed and
// local evidence does not hold.
@(private)
SESSION_UNAVAILABLE := [?]string{"executions", "runtimeVariables", "currentStepId", "status", "createdAt", "updatedAt"}
@(private)
MESSAGE_UNAVAILABLE := [?]string{
	"fromStepId", "toStepId", "sourceStepExecutionId", "lifecycleStatus", "deliveryKind", "createdAt", "transitionCondition",
}

// A fixed errors-only reply written into storage reserved by the caller. The
// padding is JSON whitespace. The response owns buffer.
fixed_response :: proc(buffer: []u8, code: mp.Code, id: string) -> gql.Response {
	n := copy(buffer, `{"errors":[{"message":"Manager control refused","extensions":{"code":"`)
	n += copy(buffer[n:], mp.code_name(code))
	n += copy(buffer[n:], `"`)
	if len(id) > 0 {
		n += copy(buffer[n:], `,"communicationId":"`)
		n += copy(buffer[n:], id)
		n += copy(buffer[n:], `"`)
	}
	n += copy(buffer[n:], `}}]}`)
	for i in n ..< len(buffer) {
		buffer[i] = ' '
	}
	return {body = buffer, outcome = .Rejected, code = .Resolver}
}

refusal_response :: proc(code: mp.Code, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	buffer, err := make([]u8, FIXED_BYTES, allocator)
	if err != nil { return {}, .Out_Of_Memory }
	return fixed_response(buffer, code, ""), .None
}

@(private)
object :: proc(arena: mem.Allocator, fields: ..gql.Field_Value) -> (gql.Value, bool) {
	out, err := make([]gql.Field_Value, len(fields), arena)
	if err != nil { return {}, false }
	copy(out, fields)
	return gql.v_obj(out), true
}

@(private)
list :: proc(arena: mem.Allocator, items: ..gql.Value) -> (gql.Value, bool) {
	out, err := make([]gql.Value, len(items), arena)
	if err != nil { return {}, false }
	copy(out, items)
	return gql.v_list(out), true
}

@(private)
text_value :: proc(s: string, arena: mem.Allocator) -> (gql.Value, bool) {
	copied, err := strings.clone(s, arena)
	return gql.v_str(copied), err == nil
}

// An absent input reads back as null, never as an empty string.
@(private)
optional_value :: proc(s: string, arena: mem.Allocator) -> (gql.Value, bool) {
	if len(s) == 0 { return gql.v_null(), true }
	return text_value(s, arena)
}

@(private)
names_value :: proc(names: []string, arena: mem.Allocator) -> (gql.Value, bool) {
	out, err := make([]gql.Value, len(names), arena)
	if err != nil { return {}, false }
	for name, i in names {
		out[i] = gql.v_str(name)
	}
	return gql.v_list(out), true
}

@(private)
empty_or_null :: proc(supplied: bool) -> gql.Value {
	return gql.v_list(nil) if supplied else gql.v_null()
}

@(private)
row_value :: proc(row: Row, arena: mem.Allocator) -> (gql.Value, bool) {
	id, a := text_value(row.id, arena)
	message, b := optional_value(row.message, arena)
	manager, c := optional_value(row.manager, arena)
	node, d := optional_value(row.node, arena)
	payload, e := object(arena,
		{"message", message},
		{"actions", empty_or_null(row.actions)},
		{"attachments", empty_or_null(row.attachments)},
		{"managerSessionId", manager},
		{"managerNodeExecId", node},
	)
	unavailable, f := names_value(MESSAGE_UNAVAILABLE[:], arena)
	if !(a && b && c && d && e && f) { return {}, false }
	return object(arena,
		{"communicationId", id},
		{"createdOrder", gql.v_int(row.order)},
		{"payload", payload},
		{"status", gql.v_str(mp.status_name(row.status))},
		{"unavailableFields", unavailable},
	)
}

@(private)
session_value :: proc(s: Session, arena: mem.Allocator) -> (gql.Value, bool) {
	if !s.found { return gql.v_null(), true }
	workflow, a := text_value(s.workflow, arena)
	unavailable, b := names_value(SESSION_UNAVAILABLE[:], arena)
	session, c := object(arena,
		{"sessionId", gql.v_str(fmt.aprintf("%d", s.execution, allocator = arena))},
		{"workflowId", workflow},
		{"revision", gql.v_str(fmt.aprintf("%d", s.revision, allocator = arena))},
		{"terminal", gql.v_bool(s.terminal)},
		{"unavailableFields", unavailable},
	)
	rows, err := make([]gql.Value, len(s.rows), arena)
	if !(a && b && c) || err != nil { return {}, false }
	for row, i in s.rows {
		value, ok := row_value(row, arena)
		if !ok { return {}, false }
		rows[i] = value
	}
	return object(arena, {"session", session}, {"messages", gql.v_list(rows)})
}

// The one payload of a mutation. The probe passes the widest identity, so the
// committed payload is never larger than the admitted one.
@(private)
payload_value :: proc(r: ^Registry, id_text: string, arena: mem.Allocator) -> (gql.Value, bool) {
	req := r.request.policy
	id, a := text_value(id_text, arena)
	workflow, b := text_value(req.workflow, arena)
	execution := gql.v_str(fmt.aprintf("%d", req.run_id, allocator = arena))
	if !(a && b) { return {}, false }
	switch r.request.action {
	case .Send:
		manager, c := text_value(req.manager, arena)
		ids, d := list(arena, id)
		if !(c && d) { return {}, false }
		// A local send derives no intent, queues no node and rejects nothing.
		return object(arena,
			{"accepted", gql.v_bool(true)},
			{"managerMessageId", id},
			{"parsedIntent", gql.v_list(nil)},
			{"createdCommunicationIds", ids},
			{"queuedNodeIds", gql.v_list(nil)},
			{"rejectionReason", gql.v_null()},
			{"workflowId", workflow},
			{"workflowExecutionId", execution},
			{"managerSessionId", manager},
		)
	case .Replay, .Retry:
		source, c := text_value(req.source, arena)
		if !c { return {}, false }
		if r.request.action == .Replay {
			return object(arena,
				{"sourceCommunicationId", source},
				{"workflowExecutionId", execution},
				{"replayedCommunicationId", id},
				{"status", gql.v_str(QUEUED)},
			)
		}
		return object(arena, {"communicationId", source}, {"activeDeliveryAttemptId", id}, {"status", gql.v_str(QUEUED)})
	case .Read:
	}
	return {}, false
}

// Absent and null are one absent value. Any other kind than a string is invalid.
@(private)
string_member :: proc(input: gql.Value, name: string, arena: mem.Allocator) -> (value: string, present: bool, code: mp.Code) {
	member, has := gql.value_get(input, name)
	if !has || member.kind == .Absent || member.kind == .Null { return "", false, .None }
	if member.kind != .String { return "", false, .Invalid_Input }
	copied, err := strings.clone(member.s, arena)
	if err != nil { return "", false, .Unavailable }
	return copied, true, .None
}

// Absent, null or an empty array. Nothing else is supported.
@(private)
empty_member :: proc(input: gql.Value, name: string) -> (supplied: bool, code: mp.Code) {
	member, has := gql.value_get(input, name)
	if !has || member.kind == .Absent || member.kind == .Null { return false, .None }
	if member.kind != .List || len(member.items) != 0 { return false, .Invalid_Input }
	return true, .None
}

// Copy the coerced input and build the complete policy request. Nothing is
// opened and every refusal here has no effect.
@(private)
write_request :: proc(r: ^Registry, action: Action, input: gql.Value) -> mp.Code {
	if input.kind != .Object { return .Invalid_Input }
	names := [?]string{"workflowId", "workflowExecutionId", "managerSessionId", "idempotencyKey", "message", "managerNodeExecId", "communicationId", "reason"}
	values: [8]string
	present: [8]bool
	for name, i in names {
		value, has, code := string_member(input, name, r.arena)
		if code != .None { return code }
		values[i], present[i] = value, has
	}
	actions, actions_code := empty_member(input, "actions")
	if actions_code != .None { return actions_code }
	attachments, attachments_code := empty_member(input, "attachments")
	if attachments_code != .None { return attachments_code }
	run_id, revision, fenced := r.fence(r.ctx, values[1])
	if fenced != .None { return fenced }
	req := mp.Request{
		run_id = run_id, workflow = values[0], revision = revision, manager = values[2], key = values[3],
		wire = mp.Wire{named = present[2], keyed = present[3], texted = present[4], actions = actions, attachments = attachments},
	}
	#partial switch action {
	case .Send:
		req.op, req.body = .Send, values[4]
		if present[5] { req.node = values[5] }
	case .Replay, .Retry:
		req.op = .Replay if action == .Replay else .Retry
		req.source = values[6]
		if present[7] { req.reason = values[7] }
	case:
		return .Invalid_Input
	}
	r.request = {action = action, manager = req.manager, policy = req}
	return mp.shape(req)
}

@(private)
enter_owner :: proc(r: ^Registry) -> mp.Code {
	r.owner_calls += 1
	r.reply = {}
	r.owner(r.ctx, &r.request, &r.reply, r.arena)
	return r.reply.code
}

@(private)
read_root :: proc(r: ^Registry, args: gql.Value, arena: mem.Allocator) -> (gql.Value, bool) {
	manager, named, code := string_member(args, "managerSessionId", r.arena)
	if code == .None && named && !mp.opaque_ok(manager, mp.ID_MAX) { code = .Invalid_Input }
	if code != .None {
		r.refusal = code
		return {}, false
	}
	// No claim is named, so the answer is null and no store is opened.
	if !named { return gql.v_null(), true }
	r.request = {action = .Read, manager = manager}
	if owned := enter_owner(r); owned != .None {
		r.refusal = owned
		return {}, false
	}
	value, ok := session_value(r.reply.session, arena)
	if !ok { r.refusal = .Unavailable }
	return value, ok
}

// The resolver body of every registered root.
resolve_root :: proc(r: ^Registry, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	if r == nil || principal == nil || principal != r.principal { return {}, .Failed }
	action, known := action_of(field)
	if !known || action not_in r.grant { return {}, .Failed }
	if r.projecting {
		if r.projections != 0 || action != r.request.action { return {}, .Failed }
		r.projections += 1
		value, ok := payload_value(r, r.reply.id, arena)
		return value, .None if ok else .Failed
	}
	if r.probes != 0 { return {}, .Failed }
	r.probes += 1
	if action == .Read {
		value, ok := read_root(r, args, arena)
		return value, .None if ok else .Failed
	}
	input, has := gql.value_get(args, "input")
	if !has { return {}, .Failed }
	if code := write_request(r, action, input); code != .None {
		r.refusal = code
		return {}, .Failed
	}
	value, ok := payload_value(r, strings.repeat("x", mp.ID_MAX, arena), arena)
	return value, .None if ok else .Failed
}

// Execute one request over a mounted schema that contains these roots. One raw
// root per document. probes stays zero when no manager root was resolved.
execute :: proc(server: ^gql.Server, r: ^Registry, principal: rawptr, body: []byte, limits: gql.Limits, allocator, project_allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, allocator, allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	r.arena = mem.dynamic_arena_allocator(&scratch)
	r.request, r.reply, r.refusal = {}, {}, .None
	r.denied, r.projecting = false, false
	r.probes, r.projections = 0, 0
	// Nothing borrowed from the scratch outlives the request.
	defer { r.request, r.reply, r.arena = {}, {}, {} }
	lim := limits
	lim.root_fields = 1
	first, exec_err := gql.execute_json(server, principal, body, lim, allocator)
	if exec_err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	if r.refusal != .None {
		gql.destroy_response(&first, allocator)
		return refusal_response(r.refusal, allocator)
	}
	if r.denied && first.outcome == .Rejected && first.code == .Forbidden {
		gql.destroy_response(&first, allocator)
		return refusal_response(.Scope_Insufficient, allocator)
	}
	if first.outcome != .Data || r.probes == 0 || r.request.action == .Read { return first, .None }
	gql.destroy_response(&first, allocator)
	// Reserved before any effect.
	buffer, buffer_err := make([]u8, FIXED_BYTES, allocator)
	if buffer_err != nil { return {}, .Out_Of_Memory }
	if code := enter_owner(r); code != .None {
		id := r.reply.id if code == .Continuation_Failed else ""
		return fixed_response(buffer, code, id), .None
	}
	r.projecting = true
	out, project_err := gql.execute_json(server, principal, body, lim, project_allocator)
	r.projecting = false
	if project_err != .None || out.outcome != .Data || r.projections != 1 {
		if out.body != nil { gql.destroy_response(&out, project_allocator) }
		return fixed_response(buffer, .Unavailable, ""), .None
	}
	delete(buffer, allocator)
	return out, .None
}
