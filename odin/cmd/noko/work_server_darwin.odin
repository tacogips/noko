#+build darwin
package main

// The GraphQL side of `noko work serve`: one query root, `workList`, resolved
// from one committed list read of the one launch-bound topic.
//
// The mounted schema, principal, launch operands and the runtime session wrapper
// live in one stable Work_Server for the whole run. Every transition goes
// through odin/runtimesession, and only an accepted rs_dispatch that also
// satisfies workgraph.grant reaches the store read. A request that fails
// admission performs no read and a request that passes performs at most one.
// The read is workcli.read_list, the same admitted path as `noko work list`.
// Nothing here parses CLI output, spawns a command or reaches a writer.

import "core:mem"
import flowapi "../../flowapi"
import rs "../../runtimesession"
import wb "../../workboard"
import workcli "../../workcli"
import workgraph "../../workgraph"
import wv "../../workview"
import gql "../../../vendor/odin-graphql/graphql"

// The committed list read, injected so tests can count and fail it. Production
// uses work_read_list. Copies are made in the request arena.
Work_Read_Proc :: #type proc(ctx: rawptr, root: string, topic: wb.Topic_ID, arena: mem.Allocator) -> (gql.Value, bool)

// Keep this storage at a stable address until the mounted server is unused.
Work_Schema :: struct {
	list_fields: [5]gql.Field_Def,
	row_fields:  [5]gql.Field_Def,
	types:       [2]gql.Type_Def,
	queries:     [1]gql.Root,
	schema:      gql.Schema,
}

// root and topic are immutable launch operands. The root is borrowed from argv and
// must stay stable for the whole run.
Work_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Work_Schema,
	principal: u8, // its address is the one read-only principal of this host
	root:      string,
	topic:     wb.Topic_ID,
	read:      Work_Read_Proc,
	read_ctx:  rawptr,
	reads:     int, // reads started at the resolver boundary
}

// Finite request budgets of flowapi, with one root field for this mount only.
work_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

work_principal :: proc(server: ^Work_Server) -> rawptr {
	return rawptr(&server.principal)
}

@(private = "file")
work_schema_init :: proc(s: ^Work_Schema) {
	s^ = {}
	s.list_fields = {
		{name = "topic", type = gql.ty_nn("String")},
		{name = "storeVersion", type = gql.ty_nn("String")},
		{name = "totalRows", type = gql.ty_nn("Int")},
		{name = "truncated", type = gql.ty_nn("Boolean")},
		{name = "rows", type = gql.ty_nn_list_nn_items("WorkRow")},
	}
	s.row_fields = {
		{name = "id", type = gql.ty_nn("String")},
		{name = "anchor", type = gql.ty_nn("Boolean")},
		{name = "title", type = gql.ty_nn("String")},
		{name = "status", type = gql.ty_nn("String")},
		{name = "revision", type = gql.ty_nn("String")},
	}
	s.types = {
		{name = "WorkList", kind = .Object, fields = s.list_fields[:]},
		{name = "WorkRow", kind = .Object, fields = s.row_fields[:]},
	}
	s.queries = {{name = workgraph.ROOT_FIELD, result = gql.ty_nn("WorkList"), resolve = work_resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}

// Prepare the server in place. False for an unusable operand. The session is
// then still New and nothing was acquired.
work_server_init :: proc(server: ^Work_Server, root: string, topic: wb.Topic_ID, read: Work_Read_Proc, read_ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	if len(root) == 0 || !wb.topic_valid(topic) || read == nil { return false }
	server.root, server.topic, server.read, server.read_ctx = root, topic, read, read_ctx
	rs.rs_init(&server.session)
	work_schema_init(&server.schema)
	return true
}

// The mount check behind rs_prepare: the schema and limits must validate.
work_server_mount_ok :: proc(server: ^Work_Server) -> bool {
	_, err := gql.mount(server.schema.schema, work_authorize, rawptr(server), work_limits())
	return err == .None
}

// The launch scope is valid when the root is non-empty and the topic canonical.
@(private = "file")
work_scope_valid :: proc(server: ^Work_Server) -> bool {
	return len(server.root) > 0 && wb.topic_valid(server.topic)
}

// Authorization admits only this host's principal, the query kind and the one
// root. The aggregate gate is one rs_check per request. A repeat of the same
// admitted root keeps the decision and never opens a second one.
@(private = "file")
work_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Work_Server)host
	if server == nil { return .Deny }
	allowed := workgraph.admit(principal != nil && principal == work_principal(server), kind == .Query, field == workgraph.ROOT_FIELD)
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// The consumer's destination: values copied into the request arena.
Work_Copy :: struct {
	arena: mem.Allocator,
	topic: wb.Topic_ID,
	out:   gql.Value,
}

@(private = "file")
work_copy_text :: proc(text: string, arena: mem.Allocator) -> (string, bool) {
	if len(text) == 0 { return "", true }
	bytes, err := make([]u8, len(text), arena)
	if err != nil { return "", false }
	copy(bytes, text)
	return string(bytes), true
}

// Copy the allowed values of the first rows into the request arena. The view is
// borrowed, so nothing here keeps a slice of it. Any failed allocation fails the
// whole read, never a partial answer.
work_copy_view :: proc(ctx: rawptr, view: ^wv.View, version: u64) -> bool {
	copy_to := cast(^Work_Copy)ctx
	arena := copy_to.arena
	pre := workgraph.prefix(len(view.rows))
	topic_text, topic_ok := work_copy_text(wb.topic_string(&copy_to.topic), arena)
	version_text, version_ok := runtime_decimal(version, arena)
	rows, rows_err := make([]gql.Value, pre.shown, arena)
	top, top_err := make([]gql.Field_Value, 5, arena)
	if !topic_ok || !version_ok || rows_err != nil || top_err != nil { return false }
	for i in 0 ..< pre.shown {
		row := view.rows[i]
		id_text, id_ok := runtime_decimal(u64(row.id), arena)
		rev_text, rev_ok := runtime_decimal(row.revision, arena)
		title, title_ok := work_copy_text(row.title, arena)
		status, status_ok := work_copy_text(wb.status_names[row.status], arena)
		fields, fields_err := make([]gql.Field_Value, 5, arena)
		if !id_ok || !rev_ok || !title_ok || !status_ok || fields_err != nil { return false }
		fields[0] = {name = "id", value = gql.v_str(id_text)}
		fields[1] = {name = "anchor", value = gql.v_bool(row.kind == .Topic)}
		fields[2] = {name = "title", value = gql.v_str(title)}
		fields[3] = {name = "status", value = gql.v_str(status)}
		fields[4] = {name = "revision", value = gql.v_str(rev_text)}
		rows[i] = gql.v_obj(fields)
	}
	top[0] = {name = "topic", value = gql.v_str(topic_text)}
	top[1] = {name = "storeVersion", value = gql.v_str(version_text)}
	top[2] = {name = "totalRows", value = gql.v_int(i64(pre.total))}
	top[3] = {name = "truncated", value = gql.v_bool(pre.truncated)}
	top[4] = {name = "rows", value = gql.v_list(rows)}
	copy_to.out = gql.v_obj(top)
	return true
}

// Production read: the one committed list read of the bound topic.
work_read_list :: proc(ctx: rawptr, root: string, topic: wb.Topic_ID, arena: mem.Allocator) -> (gql.Value, bool) {
	copy_to := Work_Copy{arena = arena, topic = topic}
	if !workcli.read_list(root, topic, &copy_to, work_copy_view) { return {}, false }
	return copy_to.out, true
}

// Only a granted, accepted wrapper dispatch may call the store read. Any
// non-success is resolver .Failed (GraphQL RESOLVER, null data), the equivalent
// of a CLI refusal. No request or store bytes enter a diagnostic.
@(private = "file")
work_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Work_Server)host
	if server == nil { return {}, .Failed }
	b := &server.session.base
	identity := principal != nil && principal == work_principal(server)
	query_root := kind == .Query && field == workgraph.ROOT_FIELD
	if !workgraph.grant(work_scope_valid(server), identity, query_root, b.admitted, b.borrow, b.dispatches) { return {}, .Failed }
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	server.reads += 1
	value, read_ok := server.read(server.read_ctx, server.root, server.topic, arena)
	if !rs.rs_settle(&server.session, read_ok) || !read_ok { return {}, .Failed }
	return value, .None
}

// Production transport callback. ctx must be the Work_Server and principal its
// own principal. Any other pair is refused before parsing. The engine validates
// the document, variables and budgets before any resolver runs.
work_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Work_Server)ctx
	if server == nil || principal == nil || principal != work_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	mounted, err := gql.mount(server.schema.schema, work_authorize, rawptr(server), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_single_json(&mounted, principal, body, limits, allocator)
}
