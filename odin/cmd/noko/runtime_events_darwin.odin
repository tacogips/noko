#+build darwin
package main

// The opt-in `--events` mount of `noko workflow serve --runtime`: one query
// root, `sessionEvents(after, limit)`, resolved from one confirmed page of the
// committed session journal. The page, its bounds and its spellings come from
// runhost.session_events, the same use case as `noko session events`. The pure
// admission and publication decisions live in odin/eventquery. Admission goes
// through the runtime session wrapper, so a request that fails admission reads
// nothing and a request that passes reads exactly once. The status-only mount
// in runtime_server_darwin.odin is untouched.

import "core:mem"
import eventquery "../../eventquery"
import runhost "../../runhost"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

EVENTS_ROOT_FIELD :: "sessionEvents"

// The injected page read. Production uses events_read_confirmed.
Events_Read_Proc :: #type proc(ctx: rawptr, root: string, id, after, limit: u64) -> (runhost.Event_Page, bool)

Events_Schema :: struct {
	page_fields:  [5]gql.Field_Def,
	event_fields: [6]gql.Field_Def,
	args:         [2]gql.Input_Field,
	types:        [2]gql.Type_Def,
	queries:      [1]gql.Root,
	schema:       gql.Schema,
}

Events_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Events_Schema,
	principal: u8,
	root:      string,
	run_id:    u64,
	read:      Events_Read_Proc,
	read_ctx:  rawptr,
	reads:     int,
	// Tests only: replaces the request arena for the page projection, so that it
	// can fail while the response is still rendered. Zero in production.
	projection: mem.Allocator,
}

events_principal :: proc(server: ^Events_Server) -> rawptr {
	return rawptr(&server.principal)
}

events_read_confirmed :: proc(ctx: rawptr, root: string, id, after, limit: u64) -> (runhost.Event_Page, bool) {
	page, reason := runhost.session_events(root, id, after, limit)
	return page, reason == .None
}

@(private = "file")
events_schema_init :: proc(s: ^Events_Schema) {
	s^ = {}
	s.page_fields = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "headRevision", type = gql.ty_nn("String")},
		{name = "nextAfter", type = gql.ty_nn("String")},
		{name = "hasMore", type = gql.ty_nn("Boolean")},
		{name = "events", type = gql.ty_nn_list_nn_items("SessionEvent")},
	}
	s.event_fields = {
		{name = "revision", type = gql.ty_nn("String")},
		{name = "kind", type = gql.ty_nn("String")},
		{name = "serial", type = gql.ty("String")},
		{name = "attempt", type = gql.ty("String")},
		{name = "outcome", type = gql.ty("String")},
		{name = "cause", type = gql.ty("String")},
	}
	s.args = {
		{name = "after", type = gql.ty_nn("Int"), default = gql.v_int(0), has_default = true},
		{name = "limit", type = gql.ty_nn("Int"), default = gql.v_int(eventquery.DEFAULT_LIMIT), has_default = true},
	}
	s.types = {
		{name = "SessionEventPage", kind = .Object, fields = s.page_fields[:]},
		{name = "SessionEvent", kind = .Object, fields = s.event_fields[:]},
	}
	s.queries = {{name = EVENTS_ROOT_FIELD, args = s.args[:], result = gql.ty_nn("SessionEventPage"), resolve = events_resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}

events_server_init :: proc(server: ^Events_Server, root: string, run_id: u64, read: Events_Read_Proc, read_ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	if len(root) == 0 || run_id == 0 || read == nil { return false }
	server.root, server.run_id, server.read, server.read_ctx = root, run_id, read, read_ctx
	rs.rs_init(&server.session)
	events_schema_init(&server.schema)
	return true
}

events_server_mount_ok :: proc(server: ^Events_Server) -> bool {
	_, err := gql.mount(server.schema.schema, events_authorize, rawptr(server), runtime_limits())
	return err == .None
}

// Read the coerced Int arguments. A missing or mistyped value yields -1, which
// the bounds decision refuses.
@(private = "file")
events_int_args :: proc(args: gql.Value) -> (after, limit: i64) {
	after, limit = -1, -1
	if args.kind != .Object { return }
	for f in args.fields {
		if f.value.kind != .Int { continue }
		switch f.name {
		case "after": after = f.value.i
		case "limit": limit = f.value.i
		}
	}
	return
}

@(private = "file")
events_query_ctx :: proc(server: ^Events_Server, principal: rawptr, kind: gql.Op_Kind, field: string) -> eventquery.Query_Ctx {
	return {
		principal_ok = principal != nil && principal == events_principal(server),
		is_query     = kind == .Query,
		field_ok     = field == EVENTS_ROOT_FIELD,
	}
}

// One rs_check per admitted request. A denial closes the gate and never reads.
@(private = "file")
events_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Events_Server)host
	if server == nil { return .Deny }
	after, limit := events_int_args(args)
	if !eventquery.admit(events_query_ctx(server, principal, kind, field), after, limit) {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// Copy one confirmed page into the request arena. Unused slots never appear.
@(private = "file")
events_project :: proc(page: runhost.Event_Page, arena: mem.Allocator) -> (gql.Value, bool) {
	id, id_ok := runtime_decimal(page.session_id, arena)
	head, head_ok := runtime_decimal(page.head_revision, arena)
	next, next_ok := runtime_decimal(page.next_after, arena)
	fields, fields_err := make([]gql.Field_Value, 5, arena)
	items, items_err := make([]gql.Value, int(page.count), arena)
	if !id_ok || !head_ok || !next_ok || fields_err != nil || items_err != nil { return {}, false }
	for i in 0 ..< int(page.count) {
		row := page.rows[i]
		names := runhost.event_row_names(row)
		revision, revision_ok := runtime_decimal(row.revision, arena)
		obj, obj_err := make([]gql.Field_Value, 6, arena)
		if !revision_ok || obj_err != nil { return {}, false }
		obj[0] = {name = "revision", value = gql.v_str(revision)}
		obj[1] = {name = "kind", value = gql.v_str(names.kind)}
		obj[2] = {name = "serial", value = gql.v_null()}
		obj[3] = {name = "attempt", value = gql.v_null()}
		obj[4] = {name = "outcome", value = gql.v_null() if len(names.outcome) == 0 else gql.v_str(names.outcome)}
		obj[5] = {name = "cause", value = gql.v_null() if len(names.cause) == 0 else gql.v_str(names.cause)}
		if row.has_key {
			serial, serial_ok := runtime_decimal(u64(row.serial), arena)
			attempt, attempt_ok := runtime_decimal(row.attempt, arena)
			if !serial_ok || !attempt_ok { return {}, false }
			obj[2].value = gql.v_str(serial)
			obj[3].value = gql.v_str(attempt)
		}
		items[i] = gql.v_obj(obj)
	}
	fields[0] = {name = "sessionId", value = gql.v_str(id)}
	fields[1] = {name = "headRevision", value = gql.v_str(head)}
	fields[2] = {name = "nextAfter", value = gql.v_str(next)}
	fields[3] = {name = "hasMore", value = gql.v_bool(page.has_more)}
	fields[4] = {name = "events", value = gql.v_list(items)}
	return gql.v_obj(fields), true
}

// Only an accepted wrapper dispatch may call the page read. Any non-success is
// resolver .Failed with null data and no detail.
@(private = "file")
events_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Events_Server)host
	if server == nil { return {}, .Failed }
	after_i, limit_i := events_int_args(args)
	if !eventquery.admit(events_query_ctx(server, principal, kind, field), after_i, limit_i) { return {}, .Failed }
	after, limit, _ := eventquery.bounds_ok(after_i, limit_i)
	if !eventquery.may_read(true, server.reads) { return {}, .Failed }
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	server.reads += 1
	page, read_ok := server.read(server.read_ctx, server.root, server.run_id, after, limit)
	value: gql.Value
	projected := false
	if read_ok {
		value, projected = events_project(page, server.projection if server.projection.procedure != nil else arena)
	}
	publish := eventquery.may_publish(true, read_ok, projected, server.reads)
	_ = rs.rs_settle(&server.session, publish)
	if !publish { return {}, .Failed }
	return value, .None
}

// Production transport callback. Aliases are allowed here: the root budget of
// one root field occurrence bounds the request, and the engine plans every
// operation before authorization.
events_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Events_Server)ctx
	if server == nil || principal == nil || principal != events_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	mounted, err := gql.mount(server.schema.schema, events_authorize, rawptr(server), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_json(&mounted, principal, body, limits, allocator)
}
