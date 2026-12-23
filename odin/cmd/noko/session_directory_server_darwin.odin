#+build darwin
package main

// The GraphQL side of `noko workflow serve --session-directory`: one query
// root, `workflowSessions`, over the same confirmed read and the same pure
// decisions as `noko session list`. The store is fixed at launch and no request
// can name another. Admission goes through the runtime session wrapper, so a
// denied request reads nothing and an admitted one reads at most once.

import "core:mem"
import runhost "../../runhost"
import rs "../../runtimesession"
import sd "../../sessiondirectory"
import gql "../../../vendor/odin-graphql/graphql"

DIRECTORY_ROOT_FIELD :: "workflowSessions"

// The store read, injected so tests can count and fail it.
Directory_Read_Proc :: #type proc(ctx: rawptr, root: string, request: sd.Request) -> (sd.Page, bool)

Directory_Schema :: struct {
	summary_fields: [3]gql.Field_Def,
	args:           [4]gql.Input_Field,
	types:          [1]gql.Type_Def,
	queries:        [1]gql.Root,
	schema:         gql.Schema,
}

// Keep this storage at a stable address until the mounted server is unused.
Directory_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Directory_Schema,
	principal: u8, // its address is the one read-only principal of this host
	root:      string, // borrowed launch operand
	read:      Directory_Read_Proc,
	read_ctx:  rawptr,
	reads:     int, // reads started at the resolver boundary
}

directory_principal :: proc(server: ^Directory_Server) -> rawptr {
	return rawptr(&server.principal)
}

directory_read_confirmed :: proc(ctx: rawptr, root: string, request: sd.Request) -> (sd.Page, bool) {
	page, reason := runhost.session_directory(root, request, context.allocator)
	return page, reason == .None
}

@(private = "file")
directory_schema_init :: proc(s: ^Directory_Schema) {
	s^ = {}
	s.summary_fields = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "workflowId", type = gql.ty_nn("String")},
		{name = "status", type = gql.ty_nn("String")},
	}
	s.args = {
		{name = "workflow", type = gql.ty("String")},
		{name = "status", type = gql.ty("String")},
		{name = "limit", type = gql.ty("Int")},
		{name = "after", type = gql.ty("String")},
	}
	s.types = {{name = "SessionSummary", kind = .Object, fields = s.summary_fields[:]}}
	s.queries = {{name = DIRECTORY_ROOT_FIELD, args = s.args[:], result = gql.ty_nn_list_nn_items("SessionSummary"), resolve = directory_resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}

directory_server_init :: proc(server: ^Directory_Server, root: string, read: Directory_Read_Proc, read_ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	if len(root) == 0 || read == nil { return false }
	server.root, server.read, server.read_ctx = root, read, read_ctx
	rs.rs_init(&server.session)
	directory_schema_init(&server.schema)
	return true
}

directory_server_mount_ok :: proc(server: ^Directory_Server) -> bool {
	_, err := gql.mount(server.schema.schema, directory_authorize, rawptr(server), runtime_limits())
	return err == .None
}

// Coerced arguments to the typed request. A null or omitted argument is
// omitted. The strings are borrowed for the resolver call.
directory_query_request :: proc(args: gql.Value) -> (request: sd.Request, ok: bool) {
	request = {op = .List, limit = sd.DEFAULT_LIMIT}
	if args.kind != .Object { return request, args.kind == .Absent || args.kind == .Null }
	for f in args.fields {
		if f.value.kind == .Null || f.value.kind == .Absent { continue }
		switch f.name {
		case "workflow":
			if f.value.kind != .String || !sd.workflow_ok(f.value.s) { return {}, false }
			request.workflow = f.value.s
		case "status":
			status, known := sd.status_parse(f.value.s)
			if f.value.kind != .String || !known { return {}, false }
			request.status = status
		case "limit":
			if f.value.kind != .Int || f.value.i < 0 || f.value.i > sd.MAX_PAGE { return {}, false }
			request.limit = int(f.value.i)
		case "after":
			after, valid := runhost.canonical_run_id(f.value.s)
			if f.value.kind != .String || !valid { return {}, false }
			request.after = after
		case:
			return {}, false
		}
	}
	return request, true
}

@(private = "file")
directory_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Directory_Server)host
	if server == nil { return .Deny }
	allowed := principal != nil && principal == directory_principal(server) && kind == .Query && field == DIRECTORY_ROOT_FIELD
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

@(private = "file")
directory_copy :: proc(text: string, arena: mem.Allocator) -> (string, bool) {
	buf, err := make([]u8, len(text), arena)
	if err != nil { return "", false }
	copy(buf, text)
	return string(buf), true
}

// Copy the three public fields of each row into the request arena.
directory_project :: proc(page: ^sd.Page, arena: mem.Allocator) -> (gql.Value, bool) {
	items, items_err := make([]gql.Value, page.count, arena)
	if items_err != nil { return {}, false }
	for i in 0 ..< page.count {
		item := &page.items[i]
		id, id_ok := runtime_decimal(item.run_id, arena)
		workflow, workflow_ok := directory_copy(string(item.workflow[:item.workflow_len]), arena)
		fields, fields_err := make([]gql.Field_Value, 3, arena)
		if !id_ok || !workflow_ok || fields_err != nil { return {}, false }
		fields[0] = {name = "sessionId", value = gql.v_str(id)}
		fields[1] = {name = "workflowId", value = gql.v_str(workflow)}
		fields[2] = {name = "status", value = gql.v_str(sd.status_name(item.status))}
		items[i] = gql.v_obj(fields)
	}
	return gql.v_list(items), true
}

// Arguments are checked before the dispatch, so a bad value reads nothing. Any
// non-success is resolver .Failed with null data and no detail.
@(private = "file")
directory_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Directory_Server)host
	if server == nil || principal == nil || principal != directory_principal(server) || kind != .Query || field != DIRECTORY_ROOT_FIELD {
		return {}, .Failed
	}
	request, request_ok := directory_query_request(args)
	if !request_ok { return {}, .Failed }
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	server.reads += 1
	page, read_ok := server.read(server.read_ctx, server.root, request)
	value: gql.Value
	projected := false
	if read_ok { value, projected = directory_project(&page, arena) }
	if !rs.rs_settle(&server.session, read_ok && projected) || !read_ok || !projected { return {}, .Failed }
	return value, .None
}

directory_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Directory_Server)ctx
	if server == nil || principal == nil || principal != directory_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	// One root for both the mount and the execution, whatever the caller allows.
	local := limits
	local.root_fields = 1
	mounted, err := gql.mount(server.schema.schema, directory_authorize, rawptr(server), local)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_json(&mounted, principal, body, local, allocator)
}
