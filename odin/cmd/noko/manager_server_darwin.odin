#+build darwin
package main

// The GraphQL side of `noko workflow serve --manager`: exactly one granted root.
//
// managerSession runs one execute_json pass whose resolver only reads. A
// mutation runs a probe pass that opens nothing and returns the widest receipt,
// then one owner call, then a projection pass over the committed receipt whose
// resolver cannot reach the owner. Service codes the engine cannot emit are
// fixed errors-only replies reserved before the owner is entered.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"
import mp "../../managerpolicy"
import mj "../../managerjournal"
import mg "../../managergraphql"
import flowapi "../../flowapi"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

MANAGER_QUERY_PLACEHOLDER :: "managerUnavailable"

// Keep this storage at a stable address until the mounted server is unused.
Manager_Schema :: struct {
	message:       [11]gql.Field_Def,
	session:       [7]gql.Field_Def,
	binding:       [4]gql.Field_Def,
	send:          [13]gql.Field_Def,
	intent:        [3]gql.Field_Def,
	replay:        [5]gql.Field_Def,
	retry:         [4]gql.Field_Def,
	send_input:    [8]gql.Input_Field,
	requeue_input: [7]gql.Input_Field,
	read_args:     [3]gql.Input_Field,
	args:          [1]gql.Input_Field,
	types:         [4]gql.Type_Def,
	type_count:    int,
	queries:       [1]gql.Root,
	mutations:     [1]gql.Root,
	schema:        gql.Schema,
}

Manager_Server :: struct {
	session:           rs.Runtime_Session,
	schema:            Manager_Schema,
	principal:         u8, // its address is the one principal of this host
	allow:             Manager_Allow,
	root:              string, // borrowed from argv
	run_id:            u64,
	revision:          u64, // launch revision, zero for reads
	faults:            mj.Faults,
	perform:           Manager_Perform_Proc,
	perform_ctx:       rawptr,
	project_allocator: mem.Allocator, // tests only, unset in production
	start:             time.Tick,
	// The one request.
	request_allocator: mem.Allocator,
	call:              Manager_Call,
	owned:             [8]string,
	refusal:           mp.Code,
	projecting:        bool,
	probe_calls:       int,
	owner_calls:       int,
	projections:       int,
}

manager_principal :: proc(server: ^Manager_Server) -> rawptr {
	return rawptr(&server.principal)
}

manager_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

@(private = "file")
manager_field :: proc(allow: Manager_Allow) -> string {
	switch allow {
	case .Read: return "managerSession"
	case .Send: return "sendManagerMessage"
	case .Replay: return "replayCommunication"
	case .Retry: return "retryCommunicationDelivery"
	}
	return ""
}

@(private = "file")
manager_schema_init :: proc(server: ^Manager_Server) {
	s := &server.schema
	s^ = {}
	text := gql.ty_nn("String")
	optional := gql.ty("String")
	flag := gql.ty_nn("Boolean")
	switch server.allow {
	case .Read:
		s.message = {
			{name = "communicationId", type = text}, {name = "order", type = text}, {name = "operation", type = text},
			{name = "sourceCommunicationId", type = optional}, {name = "successorCommunicationId", type = optional},
			{name = "reason", type = optional}, {name = "message", type = text}, {name = "managerNodeExecId", type = optional},
			{name = "attachmentRevision", type = optional}, {name = "revision", type = text}, {name = "status", type = text},
		}
		s.session = {
			{name = "workflowId", type = text}, {name = "workflowExecutionId", type = text},
			{name = "managerSessionId", type = text}, {name = "revision", type = text},
			{name = "messages", type = gql.ty_nn_list_nn_items("ManagerMessage")}, {name = "hasMore", type = flag},
			{name = "nextOrder", type = text},
		}
		s.types[0] = {name = "ManagerSession", kind = .Object, fields = s.session[:]}
		s.types[1] = {name = "ManagerMessage", kind = .Object, fields = s.message[:]}
		s.type_count = 2
		s.read_args = {{name = "managerSessionId", type = optional}, {name = "afterOrder", type = optional}, {name = "limit", type = gql.ty("Int")}}
		s.queries[0] = {name = manager_field(.Read), args = s.read_args[:], result = gql.ty("ManagerSession"), resolve = manager_resolve}
		s.schema = {types = s.types[:s.type_count], queries = s.queries[:]}
		return
	case .Send:
		s.binding = {{name = "workflowId", type = text}, {name = "workflowExecutionId", type = text}, {name = "managerSessionId", type = text}, {name = "revision", type = text}}
		s.send = {
			{name = "accepted", type = flag}, {name = "managerMessageId", type = text},
			{name = "workflowId", type = text}, {name = "workflowExecutionId", type = text}, {name = "managerSessionId", type = text},
			{name = "parsedIntent", type = gql.ty_nn_list_nn_items("ManagerIntentSummary")},
			{name = "createdCommunicationIds", type = gql.ty_nn_list_nn_items("String")},
			{name = "queuedNodeIds", type = gql.ty_nn_list_nn_items("String")},
			{name = "rejectionReason", type = optional},
			{name = "binding", type = gql.ty_nn("ManagerBinding")}, {name = "duplicate", type = flag},
			{name = "order", type = text}, {name = "status", type = text},
		}
		s.intent = {{name = "kind", type = text}, {name = "targetId", type = optional}, {name = "reason", type = optional}}
		s.send_input = {
			{name = "workflowId", type = text}, {name = "workflowExecutionId", type = text}, {name = "managerSessionId", type = text},
			{name = "ifRevision", type = text}, {name = "idempotencyKey", type = text}, {name = "message", type = text},
			{name = "managerNodeExecId", type = optional}, {name = "attachmentRevision", type = optional},
		}
		s.types[0] = {name = "SendManagerMessageResult", kind = .Object, fields = s.send[:]}
		s.types[1] = {name = "ManagerBinding", kind = .Object, fields = s.binding[:]}
		s.types[2] = {name = "SendManagerMessageInput", kind = .Input_Object, inputs = s.send_input[:]}
		s.types[3] = {name = "ManagerIntentSummary", kind = .Object, fields = s.intent[:]}
		s.type_count = 4
		s.args[0] = {name = "input", type = gql.ty_nn("SendManagerMessageInput")}
		s.mutations[0] = {name = manager_field(.Send), args = s.args[:], result = gql.ty_nn("SendManagerMessageResult"), resolve = manager_resolve}
	case .Replay, .Retry:
		s.requeue_input = {
			{name = "workflowId", type = text}, {name = "workflowExecutionId", type = text}, {name = "managerSessionId", type = text},
			{name = "ifRevision", type = text}, {name = "idempotencyKey", type = text}, {name = "communicationId", type = text},
			{name = "reason", type = optional},
		}
		if server.allow == .Replay {
			s.replay = {
				{name = "sourceCommunicationId", type = text}, {name = "workflowExecutionId", type = text},
				{name = "replayedCommunicationId", type = text}, {name = "status", type = text}, {name = "duplicate", type = flag},
			}
			s.types[0] = {name = "ReplayCommunicationResult", kind = .Object, fields = s.replay[:]}
			s.types[1] = {name = "ReplayCommunicationInput", kind = .Input_Object, inputs = s.requeue_input[:]}
			s.args[0] = {name = "input", type = gql.ty_nn("ReplayCommunicationInput")}
			s.mutations[0] = {name = manager_field(.Replay), args = s.args[:], result = gql.ty_nn("ReplayCommunicationResult"), resolve = manager_resolve}
		} else {
			s.retry = {{name = "communicationId", type = text}, {name = "activeDeliveryAttemptId", type = text}, {name = "status", type = text}, {name = "duplicate", type = flag}}
			s.types[0] = {name = "RetryCommunicationDeliveryResult", kind = .Object, fields = s.retry[:]}
			s.types[1] = {name = "RetryCommunicationDeliveryInput", kind = .Input_Object, inputs = s.requeue_input[:]}
			s.args[0] = {name = "input", type = gql.ty_nn("RetryCommunicationDeliveryInput")}
			s.mutations[0] = {name = manager_field(.Retry), args = s.args[:], result = gql.ty_nn("RetryCommunicationDeliveryResult"), resolve = manager_resolve}
		}
		s.type_count = 2
	}
	s.queries[0] = {name = MANAGER_QUERY_PLACEHOLDER, result = gql.ty("String"), resolve = manager_resolve}
	s.schema = {types = s.types[:s.type_count], queries = s.queries[:], mutations = s.mutations[:]}
}

// Prepare the server in place. False for an unusable launch tuple.
manager_server_init :: proc(server: ^Manager_Server, allow: Manager_Allow, root: string, run_id, revision: u64, perform: Manager_Perform_Proc, perform_ctx: rawptr) -> bool {
	if server == nil || len(root) == 0 || run_id == 0 || perform == nil || (allow == .Read) != (revision == 0) { return false }
	server^ = {}
	server.allow, server.root, server.run_id, server.revision = allow, root, run_id, revision
	server.perform, server.perform_ctx = perform, perform_ctx
	server.start = time.tick_now()
	rs.rs_init(&server.session)
	manager_schema_init(server)
	return true
}

manager_server_mount_ok :: proc(server: ^Manager_Server) -> bool {
	_, err := gql.mount(server.schema.schema, manager_authorize, rawptr(server), manager_limits())
	return err == .None
}

// Only this principal, the granted kind and the granted root. The projection
// pass repeats the admitted decision and spends nothing.
@(private = "file")
manager_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Manager_Server)host
	if server == nil { return .Deny }
	want: gql.Op_Kind = .Query if server.allow == .Read else .Mutation
	allowed := principal != nil && principal == manager_principal(server) && kind == want && field == manager_field(server.allow)
	if server.projecting { return .Allow if allowed && server.session.base.admitted else .Deny }
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

@(private = "file")
manager_clear :: proc(server: ^Manager_Server) {
	mj.destroy(&server.call.reply, server.request_allocator)
	for &text in server.owned {
		delete(text, server.request_allocator)
		text = ""
	}
	server.call = {}
}

// Copy the coerced input into owned memory and check it against the launch.
@(private = "file")
manager_input :: proc(server: ^Manager_Server, input: gql.Value) -> mp.Code {
	names := [8]string{"workflowId", "workflowExecutionId", "managerSessionId", "ifRevision", "idempotencyKey", "message", "managerNodeExecId", "attachmentRevision"}
	if server.allow != .Send { names[5], names[6], names[7] = "communicationId", "reason", "" }
	if input.kind != .Object { return .Invalid_Input }
	present: [8]bool
	for field in input.fields {
		if field.value.kind == .Absent { continue }
		index := -1
		for name, k in names {
			if name != "" && field.name == name { index = k }
		}
		// An optional slot treats null as omitted. The first six are required.
		if index >= 6 && field.value.kind == .Null { continue }
		if index < 0 || present[index] || field.value.kind != .String { return .Invalid_Input }
		copied, err := strings.clone(field.value.s, server.request_allocator)
		if err != nil { return .Unavailable }
		server.owned[index], present[index] = copied, true
	}
	for k in 0 ..< 6 {
		if !present[k] { return .Invalid_Input }
	}
	buf: [24]u8
	if server.owned[1] != fmt.bprintf(buf[:], "%d", server.run_id) { return .Session_Not_Found }
	revision, good := mp.decimal(server.owned[3])
	if !good || revision != server.revision { return .Invalid_Input }
	req := mp.Request{run_id = server.run_id, workflow = server.owned[0], manager = server.owned[2], revision = revision, key = server.owned[4]}
	#partial switch server.allow {
	case .Send:
		req.op, req.body = .Send, server.owned[5]
		if present[6] { req.node = server.owned[6] }
		if present[7] {
			attachment, attached := mp.decimal(server.owned[7])
			if !attached { return .Invalid_Input }
			req.attachment = attachment
		}
	case .Replay, .Retry:
		req.op = .Replay if server.allow == .Replay else .Retry
		req.source = server.owned[5]
		if present[6] { req.reason = server.owned[6] }
	}
	server.call.req = req
	return mp.shape(req)
}

// Enter the owner exactly once, under the one dispatch of this session.
@(private = "file")
manager_enter :: proc(server: ^Manager_Server) -> mp.Code {
	expired := catalog_serve_stopped() != 0 || time.tick_diff(server.start, time.tick_now()) >= time.Duration(CATALOG_SERVE_RUN_NS)
	if expired || !rs.rs_dispatch(&server.session) { return .Unavailable }
	server.owner_calls += 1
	server.call.allow, server.call.run_id = server.allow, server.run_id
	server.call.channel = .GraphQL
	server.call.allocator, server.call.faults = server.request_allocator, server.faults
	server.perform(server.perform_ctx, server.root, &server.call)
	_ = rs.rs_settle(&server.session, server.call.reply.code == .None)
	return server.call.reply.code
}

// The widest receipt of the granted mutation. No value needs escaping.
@(private = "file")
manager_placeholder :: proc(server: ^Manager_Server, arena: mem.Allocator) -> (gql.Value, bool) {
	wide := gql.v_str(strings.repeat("x", mp.ID_MAX, arena))
	digest := gql.v_str(strings.repeat("x", 64, arena))
	decimal := gql.v_str("11111111111111111111")
	status := gql.v_str("delivered")
	no := gql.v_bool(false)
	#partial switch server.allow {
	case .Send:
		ids, err := make([]gql.Value, 1, arena)
		if err != nil { return {}, false }
		ids[0] = wide
		binding, ok := manager_object(arena, {"workflowId", digest}, {"workflowExecutionId", decimal}, {"managerSessionId", wide}, {"revision", decimal})
		if !ok { return {}, false }
		return manager_object(arena, {"accepted", no}, {"managerMessageId", wide},
			{"workflowId", digest}, {"workflowExecutionId", decimal}, {"managerSessionId", wide},
			{"parsedIntent", gql.v_list(nil)}, {"createdCommunicationIds", gql.v_list(ids)}, {"queuedNodeIds", gql.v_list(nil)},
			{"rejectionReason", gql.v_null()}, {"binding", binding}, {"duplicate", no}, {"order", decimal}, {"status", status})
	case .Replay:
		return manager_object(arena, {"sourceCommunicationId", wide}, {"workflowExecutionId", decimal},
			{"replayedCommunicationId", wide}, {"status", status}, {"duplicate", no})
	case .Retry:
		return manager_object(arena, {"communicationId", wide}, {"activeDeliveryAttemptId", wide}, {"status", status}, {"duplicate", no})
	}
	return {}, false
}

@(private = "file")
manager_read :: proc(server: ^Manager_Server, args: gql.Value, arena: mem.Allocator) -> (gql.Value, bool) {
	manager, has_manager := gql.value_get(args, "managerSessionId")
	named := has_manager && manager.kind != .Absent && manager.kind != .Null
	if named && (manager.kind != .String || !mp.opaque_ok(manager.s, mp.ID_MAX)) {
		server.refusal = .Invalid_Input
		return {}, false
	}
	after: u64
	limit: i64 = mp.PAGE_MAX
	if value, has := gql.value_get(args, "afterOrder"); has && value.kind != .Absent && value.kind != .Null {
		good := value.kind == .String && value.s == "0"
		if value.kind == .String && value.s != "0" { after, good = mp.decimal(value.s) }
		if !good || after > u64(max(i64)) {
			server.refusal = .Invalid_Input
			return {}, false
		}
	}
	if value, has := gql.value_get(args, "limit"); has && value.kind != .Absent && value.kind != .Null {
		if value.kind != .Int || value.i < 1 || value.i > mp.PAGE_MAX {
			server.refusal = .Invalid_Input
			return {}, false
		}
		limit = value.i
	}
	// No claim is named, so the answer is null and no store is opened.
	if !named { return gql.v_null(), true }
	server.call.manager, server.call.after, server.call.limit = manager.s, i64(after), int(limit)
	if code := manager_enter(server); code != .None {
		server.refusal = code
		return {}, false
	}
	// The value copies every string into the arena before the reply is freed.
	out, ok := manager_value(&server.call, arena)
	mj.destroy(&server.call.reply, server.request_allocator)
	if !ok { server.refusal = .Unavailable }
	return out, ok
}

@(private = "file")
manager_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Manager_Server)host
	if server == nil || principal == nil || principal != manager_principal(server) || field != manager_field(server.allow) { return {}, .Failed }
	if server.projecting {
		if server.projections != 0 { return {}, .Failed }
		server.projections += 1
		value, ok := manager_value(&server.call, arena)
		return value, .None if ok else .Failed
	}
	if server.probe_calls != 0 { return {}, .Failed }
	server.probe_calls += 1
	if server.allow == .Read {
		value, ok := manager_read(server, args, arena)
		return value, .None if ok else .Failed
	}
	input, has := gql.value_get(args, "input")
	if !has { return {}, .Failed }
	if code := manager_input(server, input); code != .None {
		server.refusal = code
		return {}, .Failed
	}
	value, ok := manager_placeholder(server, arena)
	return value, .None if ok else .Failed
}

// Production transport callback. ctx must be the Manager_Server.
manager_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Manager_Server)ctx
	if server == nil || principal == nil || principal != manager_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	lim := limits
	lim.root_fields = 1
	mounted, mount_err := gql.mount(server.schema.schema, manager_authorize, rawptr(server), lim)
	if mount_err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	server.request_allocator = allocator
	server.refusal, server.projecting = .None, false
	server.probe_calls, server.projections = 0, 0
	defer manager_clear(server)
	first, exec_err := gql.execute_json(&mounted, principal, body, lim, allocator)
	if exec_err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	if server.refusal != .None {
		gql.destroy_response(&first, allocator)
		return mg.refusal_response(server.refusal, allocator)
	}
	if first.outcome == .Rejected && first.code == .Forbidden {
		gql.destroy_response(&first, allocator)
		return mg.refusal_response(.Scope_Insufficient, allocator)
	}
	if first.outcome != .Data { return first, .None }
	if server.probe_calls != 1 {
		// The only root was skipped. No call was made and nothing is returned.
		gql.destroy_response(&first, allocator)
		return mg.refusal_response(.Invalid_Input, allocator)
	}
	if server.allow == .Read { return first, .None }
	gql.destroy_response(&first, allocator)
	// Reserved before any effect.
	buffer, buffer_err := make([]u8, mg.FIXED_BYTES, allocator)
	if buffer_err != nil { return {}, .Out_Of_Memory }
	if code := manager_enter(server); code != .None {
		id := server.call.reply.message.id if code == .Continuation_Failed else ""
		return mg.fixed_response(buffer, code, id), .None
	}
	server.projecting = true
	project := server.project_allocator if server.project_allocator.procedure != nil else allocator
	out, project_err := gql.execute_json(&mounted, principal, body, lim, project)
	server.projecting = false
	if project_err != .None || out.outcome != .Data || server.projections != 1 {
		if out.body != nil { gql.destroy_response(&out, project) }
		return mg.fixed_response(buffer, .Unavailable, ""), .None
	}
	delete(buffer, allocator)
	return out, .None
}
