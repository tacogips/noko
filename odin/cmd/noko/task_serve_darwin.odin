#+build darwin
package main

// `noko task serve`: one authenticated loopback GraphQL attempt over the launch
// bound root, topic and profile. It uses the listener, bearer, deadline and
// release loop of oneshot_darwin.odin and the same projections as the CLI. No
// request can name another store or topic, supply an identity, a grant, a
// clock or packet contents, or launch anything. The one exception is the answer
// profile in answer_task_darwin.odin, which continues a run under the trusted
// launcher's own grant.

import "base:runtime"
import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import rs "../../runtimesession"
import th "../../taskhandover"
import gql "../../../vendor/odin-graphql/graphql"

Task_Serve_Options :: struct {
	profile:    th.Profile,
	root:       string, // borrowed from argv
	topic:      string,
	task:       string, // request and packet profiles
	generation: u64,    // request profile
}

// Keep this storage at a stable address until the mounted server is unused.
Task_Schema :: struct {
	error_fields:    [2]gql.Field_Def,
	mutation_fields: [5]gql.Field_Def,
	packet_fields:   [7]gql.Field_Def,
	lookup_fields:   [2]gql.Field_Def,
	summary_fields:  [7]gql.Field_Def,
	awaiting_fields: [2]gql.Field_Def,
	input_fields:    [5]gql.Input_Field,
	request_args:    [1]gql.Input_Field,
	lookup_args:     [2]gql.Input_Field,
	awaiting_args:   [1]gql.Input_Field,
	types:           [7]gql.Type_Def,
	queries:         [2]gql.Root,
	mutations:       [1]gql.Root,
	schema:          gql.Schema,
}

Task_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Task_Schema,
	principal: u8, // its address is the one principal of this host
	options:   Task_Serve_Options,
	calls:     int, // store operations started at the resolver boundary
}

task_server_principal :: proc(server: ^Task_Server) -> rawptr {
	return rawptr(&server.principal)
}

task_server_init :: proc(server: ^Task_Server, options: Task_Serve_Options) {
	server^ = {}
	server.options = options
	rs.rs_init(&server.session)
	s := &server.schema
	s.error_fields = {{name = "code", type = gql.ty_nn("String")}, {name = "message", type = gql.ty_nn("String")}}
	s.mutation_fields = {
		{name = "taskId", type = gql.ty("String")},
		{name = "taskState", type = gql.ty("String")},
		{name = "decisionKind", type = gql.ty("String")},
		{name = "requestId", type = gql.ty("String")},
		{name = "errors", type = gql.ty_nn_list_nn_items("TaskHandoverGraphQLError")},
	}
	s.packet_fields = {
		{name = "handoverId", type = gql.ty_nn("String")},
		{name = "taskId", type = gql.ty_nn("String")},
		{name = "digest", type = gql.ty_nn("String")},
		{name = "reasonKind", type = gql.ty_nn("String")},
		{name = "resumeStepId", type = gql.ty_nn("String")},
		{name = "brief", type = gql.ty_nn("String")},
		{name = "packet", type = gql.ty_nn("JSON")},
	}
	s.lookup_fields = {
		{name = "handover", type = gql.ty("HandoverPacket")},
		{name = "errors", type = gql.ty_nn_list_nn_items("TaskHandoverGraphQLError")},
	}
	s.summary_fields = {
		{name = "taskId", type = gql.ty_nn("String")},
		{name = "handoverId", type = gql.ty_nn("String")},
		{name = "reasonKind", type = gql.ty_nn("String")},
		{name = "requiredTraits", type = gql.ty_nn_list_nn_items("String")},
		{name = "needsAnswer", type = gql.ty_nn("Boolean")},
		{name = "questionText", type = gql.ty("String")},
		{name = "createdAt", type = gql.ty_nn("String")},
	}
	s.awaiting_fields = {
		{name = "tasks", type = gql.ty_nn_list_nn_items("TaskHandoverSummary")},
		{name = "errors", type = gql.ty_nn_list_nn_items("TaskHandoverGraphQLError")},
	}
	s.input_fields = {
		{name = "taskId", type = gql.ty_nn("String")},
		{name = "reason", type = gql.ty_nn("String")},
		{name = "immediate", type = gql.ty("Boolean")},
		{name = "target", type = gql.ty("String")},
		{name = "sinks", type = gql.ty_list_nn_items("String")},
	}
	s.request_args = {{name = "input", type = gql.ty_nn("RequestTaskHandoverInput")}}
	s.lookup_args = {{name = "taskId", type = gql.ty_nn("String")}, {name = "handoverId", type = gql.ty("String")}}
	s.awaiting_args = {{name = "traits", type = gql.ty_list_nn_items("String")}}
	s.types = {
		{name = "TaskHandoverGraphQLError", kind = .Object, fields = s.error_fields[:]},
		{name = "TaskHandoverMutationPayload", kind = .Object, fields = s.mutation_fields[:]},
		{name = "HandoverPacket", kind = .Object, fields = s.packet_fields[:]},
		{name = "TaskHandoverPayload", kind = .Object, fields = s.lookup_fields[:]},
		{name = "TaskHandoverSummary", kind = .Object, fields = s.summary_fields[:]},
		{name = "TasksAwaitingHandoverPayload", kind = .Object, fields = s.awaiting_fields[:]},
		{name = "RequestTaskHandoverInput", kind = .Input_Object, inputs = s.input_fields[:]},
	}
	s.queries = {
		{name = "taskHandover", args = s.lookup_args[:], result = gql.ty_nn("TaskHandoverPayload"), resolve = task_resolve},
		{name = "tasksAwaitingHandover", args = s.awaiting_args[:], result = gql.ty_nn("TasksAwaitingHandoverPayload"), resolve = task_resolve},
	}
	s.mutations = {{name = "requestTaskHandover", args = s.request_args[:], result = gql.ty_nn("TaskHandoverMutationPayload"), resolve = task_resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:], mutations = s.mutations[:]}
}

task_server_mount_ok :: proc(server: ^Task_Server) -> bool {
	_, err := gql.mount(server.schema.schema, task_authorize, rawptr(server), work_limits())
	return err == .None
}

@(private = "file")
task_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Task_Server)host
	if server == nil { return .Deny }
	identity := principal != nil && principal == task_server_principal(server)
	if !th.admit(server.options.profile, identity, kind == .Mutation, field) {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// A missing member and an explicit null are both absent.
@(private = "file")
task_optional :: proc(object: gql.Value, name: string) -> (gql.Value, bool) {
	v, has := gql.value_get(object, name)
	if !has || v.kind == .Null || v.kind == .Absent { return {}, false }
	return v, true
}

// The one store operation of this attempt.
@(private = "file")
task_dispatch :: proc(server: ^Task_Server) -> bool {
	if !rs.rs_dispatch(&server.session) { return false }
	server.calls += 1
	return true
}

@(private = "file")
task_resolve_request :: proc(server: ^Task_Server, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	change: runhost.Task_Change
	input, has_input := gql.value_get(args, "input")
	if !has_input || input.kind != .Object { return {}, .Failed }
	task, has_task := gql.value_get(input, "taskId")
	reason, has_reason := gql.value_get(input, "reason")
	if !has_task || !has_reason || task.kind != .String || reason.kind != .String { return {}, .Failed }
	// Only manual, deferred, without a target and with no sink or the store.
	supported := reason.s == "manual" && th.task_id_ok(task.s)
	if immediate, has := task_optional(input, "immediate"); has {
		supported = supported && immediate.kind == .Bool && !immediate.b
	}
	if _, has := task_optional(input, "target"); has { supported = false }
	if sinks, has := task_optional(input, "sinks"); has {
		supported = supported && sinks.kind == .List && len(sinks.items) <= 1
		if supported && len(sinks.items) == 1 { supported = sinks.items[0].s == "store" }
	}
	code := runhost.Task_Code.None
	switch {
	case !supported:
		code = .Invalid_Input
	case task.s != server.options.task:
		code = .Unauthorized
	case:
		if !task_dispatch(server) { return {}, .Failed }
		change, code = runhost.task_request(server.options.root, server.options.topic, task.s, server.options.generation, reason.s, runtime.heap_allocator())
		if !rs.rs_settle(&server.session, code == .None) { return {}, .Failed }
	}
	value, built := task_mutation_value(task.s, &change, code, arena)
	if !built { return {}, .Failed }
	return value, .None
}

@(private = "file")
task_resolve_lookup :: proc(server: ^Task_Server, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	task, has_task := gql.value_get(args, "taskId")
	if !has_task || task.kind != .String { return {}, .Failed }
	handover := ""
	code := runhost.Task_Code.None
	if value, has := task_optional(args, "handoverId"); has {
		if value.kind != .String || !th.handover_id_ok(value.s) { code = .Invalid_Input } else { handover = value.s }
	}
	sealed: runhost.Task_Sealed
	found := false
	switch {
	case code != .None:
	case !th.task_id_ok(task.s):
		code = .Invalid_Input
	case task.s != server.options.task:
		code = .Unauthorized
	case:
		if !task_dispatch(server) { return {}, .Failed }
		sealed, found, code = runhost.task_lookup(server.options.root, server.options.topic, task.s, handover, runtime.heap_allocator())
		if !rs.rs_settle(&server.session, code == .None) { return {}, .Failed }
	}
	value, built := task_lookup_value(&sealed, found, code, arena)
	if !built { return {}, .Failed }
	return value, .None
}

@(private = "file")
task_resolve_awaiting :: proc(server: ^Task_Server, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	traits: [th.MAX_TRAITS]string
	n := 0
	supplied := false
	code := runhost.Task_Code.None
	if value, has := task_optional(args, "traits"); has {
		supplied = true
		if value.kind != .List || len(value.items) > th.MAX_TRAITS {
			code = .Invalid_Input
		} else {
			for item in value.items {
				if item.kind != .String || !th.trait_ok(item.s) {
					code = .Invalid_Input
					break
				}
				traits[n] = item.s
				n += 1
			}
		}
	}
	items: []runhost.Task_Sealed
	defer delete(items, runtime.heap_allocator())
	if code == .None {
		if !task_dispatch(server) { return {}, .Failed }
		items, code = runhost.task_awaiting(server.options.root, server.options.topic, supplied, traits[:n], runtime.heap_allocator())
		if !rs.rs_settle(&server.session, code == .None) { return {}, .Failed }
	}
	value, built := task_awaiting_value(items, code, arena)
	if !built { return {}, .Failed }
	return value, .None
}

@(private = "file")
task_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Task_Server)host
	if server == nil { return {}, .Failed }
	identity := principal != nil && principal == task_server_principal(server)
	if !th.admit(server.options.profile, identity, kind == .Mutation, field) || !server.session.base.admitted { return {}, .Failed }
	switch server.options.profile {
	case .Request:  return task_resolve_request(server, args, arena)
	case .Packet:   return task_resolve_lookup(server, args, arena)
	case .Awaiting: return task_resolve_awaiting(server, args, arena)
	case .Answer: // served by its own host in answer_task_darwin.odin
	case .None:
	}
	return {}, .Failed
}

task_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Task_Server)ctx
	if server == nil || principal == nil || principal != task_server_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	mounted, err := gql.mount(server.schema.schema, task_authorize, rawptr(server), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	// One unaliased root. The engine refuses anything else before a resolver runs.
	return gql.execute_single_json(&mounted, principal, body, limits, allocator)
}

// The literal tail after S. Missing, repeated, mixed or reordered grants fail.
task_serve_parse :: proc(tail: []string) -> (options: Task_Serve_Options, ok: bool) {
	if len(tail) < 3 || tail[0] != "--profile" || tail[len(tail) - 1] != "--once" { return }
	switch tail[1] {
	case "request":
		if len(tail) != 9 || tail[2] != "--task" || tail[4] != "--generation" || tail[6] != "--allow" || tail[7] != "handover" { return }
		generation, parsed := task_parse_u64(tail[5])
		if !parsed || generation == 0 || !th.task_id_ok(tail[3]) { return }
		return {profile = .Request, task = tail[3], generation = generation}, true
	case "packet":
		if len(tail) != 5 || tail[2] != "--task" || !th.task_id_ok(tail[3]) { return }
		return {profile = .Packet, task = tail[3]}, true
	case "awaiting":
		if len(tail) != 3 { return }
		return {profile = .Awaiting}, true
	}
	return
}

Task_Serve :: struct {
	server:     Task_Server,
	using shot: Oneshot,
}

@(private = "file")
task_mount_proc :: proc(ctx: rawptr) -> bool {
	return task_server_mount_ok(cast(^Task_Server)ctx)
}

task_serve_main :: proc(root, topic: string, tail: []string) -> int {
	if answer_task_selected(tail) { return answer_task_serve_main(root, topic, tail) }
	options, ok := task_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, TASK_HELP)
		return 2
	}
	options.root, options.topic = root, topic
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	serve: Task_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	task_server_init(&serve.server, options)
	defer oneshot_close(&serve.shot, &serve.server.session)
	serve.session = &serve.server.session
	serve.principal = task_server_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, task_mount_proc, rawptr(&serve.server),
		task_server_execute_proc, rawptr(&serve.server), oneshot_identify, rawptr(&serve.shot),
		work_limits(), start,
	)
}
