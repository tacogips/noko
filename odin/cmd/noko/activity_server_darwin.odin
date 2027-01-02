#+build darwin
package main

// The GraphQL side of the session activity reports: one query root granted at
// launch or by the helper command, `sessionHealth(sessionId:)` or the
// argument-free `sessionProgress`, resolved from one confirmed read through
// runhost.session_activity_read. The pure admission and publication decisions
// live in odin/sessionview.
//
// This file has no progress schema or resolver. A progress grant delegates to
// an embedded views server in the Compatibility profile, and typed health
// projects through the same progress table.
//
// Health mounts two documents over the one read, the historical bare JSON and
// the typed object. Pinned plan validation picks one before any IO.

import "core:mem"
import runhost "../../runhost"
import rs "../../runtimesession"
import sv "../../sessionview"
import gql "../../../vendor/odin-graphql/graphql"

// The injected report read. Production uses activity_read_confirmed.
Activity_Read_Proc :: #type proc(ctx: rawptr, root: string, id: u64) -> runhost.Activity_Report

Activity_Tuple :: struct {
	root:  string,
	id:    u64,
	grant: sv.Activity_Grant,
}

// The fixed reply for a granted run that a valid store does not hold.
ACTIVITY_NOT_FOUND :: `{"data":null,"errors":[{"message":"Session not found","extensions":{"code":"SESSION_NOT_FOUND"}}]}`

Activity_Schema :: struct {
	health_fields:   [3]gql.Field_Def,
	progress_fields: [18]gql.Field_Def,
	engine_fields:   [5]gql.Field_Def,
	health_args:     [1]gql.Input_Field,
	types:           [3]gql.Type_Def,
	queries:         [1]gql.Root,
	compat_queries:  [1]gql.Root,
	schema:          gql.Schema, // typed health
	compat:          gql.Schema, // bare JSON health
}

Activity_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Activity_Schema,
	views:     Views_Server, // the progress host, lent this session
	principal: u8, // its address is the one read-only principal of this launch
	root:      string,
	run_id:    u64,
	grant:     sv.Activity_Grant,
	tuple:     Activity_Tuple,
	read:      Activity_Read_Proc,
	read_ctx:  rawptr,
	reads:     int, // reads charged at the resolver boundary
	typed:     bool, // the running document selects the typed health object
	// The last health read settled live and found no run directory.
	not_found: bool,
	// The last read, kept for the trusted local commands. Never serialized
	// except through the projection.
	report:    runhost.Activity_Report,
}

activity_principal :: proc(server: ^Activity_Server) -> rawptr {
	return rawptr(&server.principal)
}

activity_read_confirmed :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Activity_Report {
	return runhost.session_activity_read(root, id)
}

@(private = "file")
activity_schema_init :: proc(s: ^Activity_Schema) {
	s^ = {}
	count := progress_fields_init(.Health, &s.progress_fields, &s.engine_fields)
	s.health_fields = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "backendActivity", type = gql.ty_nn("String")},
		{name = "progress", type = gql.ty_nn("SessionProgressView")},
	}
	s.types = {
		{name = "SessionHealth", kind = .Object, fields = s.health_fields[:]},
		{name = "SessionProgressView", kind = .Object, fields = s.progress_fields[:count]},
		{name = "SessionProgressEngine", kind = .Object, fields = s.engine_fields[:]},
	}
	s.health_args = {{name = "sessionId", type = gql.ty_nn("String")}}
	field := sv.activity_field(.Health)
	s.queries = {{name = field, args = s.health_args[:], result = gql.ty_nn("SessionHealth"), resolve = activity_resolve}}
	s.compat_queries = {{name = field, args = s.health_args[:], result = gql.ty_nn("JSON"), resolve = activity_resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:]}
	s.compat = {queries = s.compat_queries[:]}
}

// The one read of a progress launch, seen through the views read shape.
@(private = "file")
activity_views_read :: proc(ctx: rawptr, root: string, id: u64, grant: sv.Grant) -> (runhost.Session_View, sv.Code) {
	server := cast(^Activity_Server)ctx
	server.reads += 1
	server.report = server.read(server.read_ctx, root, id)
	return server.report.view, server.report.code
}

// The age of that same report. No second read and no clock sample.
@(private = "file")
activity_views_age :: proc(ctx: rawptr) -> Progress_Age {
	server := cast(^Activity_Server)ctx
	return {known = server.report.age_known, ms = server.report.age_ms}
}

// Prepare the server in place. False for an unusable operand.
activity_server_init :: proc(server: ^Activity_Server, root: string, run_id: u64, grant: sv.Activity_Grant, read: Activity_Read_Proc, read_ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	if len(root) == 0 || run_id == 0 || grant == .None || read == nil { return false }
	server.root, server.run_id, server.grant, server.read, server.read_ctx = root, run_id, grant, read, read_ctx
	server.tuple = {root = root, id = run_id, grant = grant}
	rs.rs_init(&server.session)
	if grant == .Progress {
		if !views_server_init(&server.views, root, run_id, .Progress, activity_views_read, rawptr(server), .Compatibility) { return false }
		server.views.gate, server.views.age = &server.session, activity_views_age
	} else {
		activity_schema_init(&server.schema)
	}
	return true
}

activity_server_mount_ok :: proc(server: ^Activity_Server) -> bool {
	if server.tuple.grant == .Progress { return views_server_mount_ok(&server.views) }
	_, typed := gql.mount(server.schema.schema, activity_authorize, rawptr(server), runtime_limits())
	_, compat := gql.mount(server.schema.compat, activity_authorize, rawptr(server), runtime_limits())
	return typed == .None && compat == .None
}

@(private = "file")
activity_tuple_ok :: proc(server: ^Activity_Server) -> bool {
	t := server.tuple
	return t.grant != .None && t.grant == server.grant && t.id != 0 && t.id == server.run_id &&
		len(t.root) != 0 && t.root == server.root && raw_data(t.root) == raw_data(server.root)
}

// Health takes exactly the canonical decimal of the launch run. Every other
// string is the same denial, so existence is never disclosed.
@(private = "file")
activity_args_ok :: proc(server: ^Activity_Server, args: gql.Value) -> bool {
	if args.kind != .Object || len(args.fields) != 1 { return false }
	id := args.fields[0]
	if id.name != "sessionId" || id.value.kind != .String { return false }
	parsed, ok := runhost.canonical_run_id(id.value.s)
	return ok && parsed == server.run_id
}

@(private = "file")
activity_query_ctx :: proc(server: ^Activity_Server, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> sv.Activity_Ctx {
	return {
		principal_ok = principal != nil && principal == activity_principal(server),
		tuple_ok     = activity_tuple_ok(server),
		is_query     = kind == .Query,
		args_ok      = activity_args_ok(server, args),
		field        = field,
	}
}

@(private = "file")
activity_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Activity_Server)host
	if server == nil { return .Deny }
	if !sv.activity_admit(server.grant, activity_query_ctx(server, principal, kind, field, args)) {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

@(private = "file")
activity_text :: proc(text: string, arena: mem.Allocator) -> (gql.Value, bool) {
	if len(text) == 0 { return gql.v_null(), true }
	buf, err := make([]u8, len(text), arena)
	if err != nil { return {}, false }
	copy(buf, text)
	return gql.v_str(string(buf)), true
}

// The health object of a confirmed report. The bare JSON document and the local
// commands carry the compatibility progress object, typed selections the
// durable keys only.
activity_project_health :: proc(report: runhost.Activity_Report, arena: mem.Allocator, profile := Progress_Profile.Compatibility) -> (gql.Value, bool) {
	fields, fields_err := make([]gql.Field_Value, 3, arena)
	if fields_err != nil { return {}, false }
	decimal, decimal_ok := runtime_decimal(report.view.id, arena)
	name, name_ok := activity_text(sv.activity_name(report.activity), arena)
	progress, progress_ok := progress_project(profile, report.view, {report.age_known, report.age_ms}, arena)
	if !decimal_ok || !name_ok || !progress_ok { return {}, false }
	fields[0] = {name = "sessionId", value = gql.v_str(decimal)}
	fields[1] = {name = "backendActivity", value = name}
	fields[2] = {name = "progress", value = progress}
	return gql.v_obj(fields), true
}

// The compatibility progress object of the local helper commands.
activity_project_progress :: proc(report: runhost.Activity_Report, arena: mem.Allocator) -> (gql.Value, bool) {
	return progress_project(.Compatibility, report.view, {report.age_known, report.age_ms}, arena)
}

// Only an accepted wrapper dispatch may read, and the read is charged before
// it runs. Any non-publication is a resolver error with null data.
@(private = "file")
activity_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Activity_Server)host
	if server == nil { return {}, .Failed }
	if !sv.activity_admit(server.grant, activity_query_ctx(server, principal, kind, field, args)) { return {}, .Failed }
	if !sv.may_read(true, server.reads) { return {}, .Failed }
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	server.reads += 1
	server.report = server.read(server.read_ctx, server.root, server.run_id)
	// Health has no refusal envelope, so a refusal projects nothing.
	value := gql.v_null()
	projected := true
	if server.report.code == .Ok {
		value, projected = activity_project_health(server.report, arena, .Health if server.typed else .Compatibility)
	}
	// Settle first. Only a live settlement of a complete projection publishes.
	settled := rs.rs_settle(&server.session, projected)
	server.not_found = settled && server.report.absent && server.report.code != .Ok
	if sv.activity_publication(server.grant, settled, server.report.code, projected, server.reads) == .None {
		return {}, .Failed
	}
	return value, .None
}

@(private = "file")
activity_execute_health :: proc(server: ^Activity_Server, schema: gql.Schema, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	mounted, err := gql.mount(schema, activity_authorize, rawptr(server), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_json(&mounted, principal, body, limits, allocator)
}

activity_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Activity_Server)ctx
	if server == nil || principal == nil || principal != activity_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	// Route on the frozen grant, so a changed live field can only deny.
	if server.tuple.grant == .Progress {
		if !activity_tuple_ok(server) { server.views.run_id = 0 }
		return views_server_execute_proc(rawptr(&server.views), views_principal(&server.views), body, limits, allocator)
	}
	server.not_found, server.typed = false, false
	admitted, reads := server.session.base.admitted, server.reads
	response, exec_err := activity_execute_health(server, server.schema.compat, principal, body, limits, allocator)
	// The scalar document cannot execute a selection set, and planning refuses
	// one before authorization and any read. Only that answer selects the typed
	// object, whose result is final.
	if exec_err == .None && response.code == .Validation && server.session.base.admitted == admitted && server.reads == reads {
		gql.destroy_response(&response, allocator)
		server.typed = true
		response, exec_err = activity_execute_health(server, server.schema.schema, principal, body, limits, allocator)
		// A key outside the typed object is a validation failure of this host.
		if exec_err == .None && response.code == .Unknown_Field {
			gql.destroy_response(&response, allocator)
			response = gql.error_response(.Validation, allocator = allocator)
			if response.body == nil { return {}, .Out_Of_Memory }
		}
	}
	if exec_err != .None || !server.not_found { return response, exec_err }
	gql.destroy_response(&response, allocator)
	fixed, fixed_err := make([]u8, len(ACTIVITY_NOT_FOUND), allocator)
	if fixed_err != nil { return {}, .Out_Of_Memory }
	copy(fixed, ACTIVITY_NOT_FOUND)
	return gql.Response{body = fixed, outcome = .Failed, code = .Resolver}, .None
}
