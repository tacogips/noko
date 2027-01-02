#+build darwin
package main

// The GraphQL side of `noko work serve --profile show|lanes`: one query root,
// `workShow` or `workLanes`, resolved from one committed read of the one
// launch-bound topic (and task). The mounted schema, principal, launch operands
// and the runtime session wrapper live in one stable Detail_Server for the whole
// run. Every transition goes through odin/runtimesession and only an accepted
// rs_dispatch that also satisfies workdetail.grant reaches the store read. The
// read is workcli.read_show or workcli.read_lanes, the same admitted owner as
// `noko work show` and `noko work lanes`. Nothing here parses CLI output, spawns
// a command or reaches a writer.

import "core:mem"
import rs "../../runtimesession"
import wb "../../workboard"
import workcli "../../workcli"
import wd "../../workdetail"
import wv "../../workview"
import gql "../../../vendor/odin-graphql/graphql"

// The decoded and typed page arguments of one admitted request.
Detail_Args :: struct {
	offset: i64,
	limit:  i64,
	guard:  workcli.Guard,
}

// The committed read, injected so tests can count and fail it. Production uses
// detail_read. Copies are made in the request arena.
Detail_Read_Proc :: #type proc(ctx: rawptr, server: ^Detail_Server, args: Detail_Args, arena: mem.Allocator) -> (gql.Value, bool)

// Keep this storage at a stable address until the mounted server is unused.
Detail_Schema :: struct {
	show_fields:    [6]gql.Field_Def,
	lanes_fields:   [5]gql.Field_Def,
	row_fields:     [7]gql.Field_Def,
	place_fields:   [3]gql.Field_Def,
	comment_fields: [2]gql.Field_Def,
	count_fields:   [2]gql.Field_Def,
	args:           [3]gql.Input_Field,
	types:          [4]gql.Type_Def,
	type_count:     int,
	queries:        [1]gql.Root,
	schema:         gql.Schema,
}

// All launch operands are immutable. The root is borrowed from argv and must
// stay stable for the whole run.
Detail_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Detail_Schema,
	principal: u8, // its address is the one read-only principal of this host
	profile:   wd.Profile,
	root:      string,
	topic:     wb.Topic_ID,
	task:      wb.Task_ID, // Show only
	read:      Detail_Read_Proc,
	read_ctx:  rawptr,
	reads:     int, // reads started at the resolver boundary
}

detail_principal :: proc(server: ^Detail_Server) -> rawptr {
	return rawptr(&server.principal)
}

@(private = "file")
detail_schema_init :: proc(server: ^Detail_Server) {
	s := &server.schema
	s^ = {}
	s.row_fields = {
		{name = "id", type = gql.ty_nn("String")},
		{name = "kind", type = gql.ty_nn("String")},
		{name = "title", type = gql.ty_nn("String")},
		{name = "status", type = gql.ty_nn("String")},
		{name = "revision", type = gql.ty_nn("String")},
		{name = "position", type = gql.ty_nn("String")},
		{name = "depth", type = gql.ty_nn("Int")},
	}
	s.args = {
		{name = "offset", type = gql.ty_nn("Int")},
		{name = "limit", type = gql.ty_nn("Int")},
		{name = "version", type = gql.ty("String")},
	}
	switch server.profile {
	case .Show:
		s.show_fields = {
			{name = "storeVersion", type = gql.ty_nn("String")},
			{name = "row", type = gql.ty_nn("WorkRow")},
			{name = "placements", type = gql.ty_nn_list_nn_items("WorkPlacement")},
			{name = "totalComments", type = gql.ty_nn("Int")},
			{name = "truncated", type = gql.ty_nn("Boolean")},
			{name = "comments", type = gql.ty_nn_list_nn_items("WorkComment")},
		}
		s.place_fields = {
			{name = "parent", type = gql.ty_nn("String")},
			{name = "position", type = gql.ty_nn("String")},
			{name = "primary", type = gql.ty_nn("Boolean")},
		}
		s.comment_fields = {
			{name = "id", type = gql.ty_nn("String")},
			{name = "body", type = gql.ty_nn("String")},
		}
		s.types = {
			{name = "WorkShow", kind = .Object, fields = s.show_fields[:]},
			{name = "WorkRow", kind = .Object, fields = s.row_fields[:]},
			{name = "WorkPlacement", kind = .Object, fields = s.place_fields[:]},
			{name = "WorkComment", kind = .Object, fields = s.comment_fields[:]},
		}
		s.type_count = 4
		s.queries = {{name = wd.SHOW_ROOT, args = s.args[:], result = gql.ty_nn("WorkShow"), resolve = detail_resolve}}
	case .Lanes:
		s.lanes_fields = {
			{name = "storeVersion", type = gql.ty_nn("String")},
			{name = "totalRows", type = gql.ty_nn("Int")},
			{name = "truncated", type = gql.ty_nn("Boolean")},
			{name = "counts", type = gql.ty_nn_list_nn_items("WorkCount")},
			{name = "rows", type = gql.ty_nn_list_nn_items("WorkRow")},
		}
		s.count_fields = {
			{name = "status", type = gql.ty_nn("String")},
			{name = "count", type = gql.ty_nn("Int")},
		}
		s.types = {
			{name = "WorkLanes", kind = .Object, fields = s.lanes_fields[:]},
			{name = "WorkRow", kind = .Object, fields = s.row_fields[:]},
			{name = "WorkCount", kind = .Object, fields = s.count_fields[:]},
			{},
		}
		s.type_count = 3
		s.queries = {{name = wd.LANES_ROOT, args = s.args[:], result = gql.ty_nn("WorkLanes"), resolve = detail_resolve}}
	}
	s.schema = {types = s.types[:s.type_count], queries = s.queries[:]}
}

// Prepare the server in place. False for an unusable operand. The session is
// then still New and nothing was acquired.
detail_server_init :: proc(server: ^Detail_Server, profile: wd.Profile, root: string, topic: wb.Topic_ID, task: wb.Task_ID, read: Detail_Read_Proc, read_ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	if len(root) == 0 || !wb.topic_valid(topic) || read == nil { return false }
	if profile == .Show && task == 0 { return false }
	if profile == .Lanes && task != 0 { return false }
	server.profile, server.root, server.topic, server.task = profile, root, topic, task
	server.read, server.read_ctx = read, read_ctx
	rs.rs_init(&server.session)
	detail_schema_init(server)
	return true
}

// The mount check behind rs_prepare: the schema and limits must validate.
detail_server_mount_ok :: proc(server: ^Detail_Server) -> bool {
	_, err := gql.mount(server.schema.schema, detail_authorize, rawptr(server), work_limits())
	return err == .None
}

@(private = "file")
detail_scope_valid :: proc(server: ^Detail_Server) -> bool {
	if len(server.root) == 0 || !wb.topic_valid(server.topic) { return false }
	return server.task != 0 if server.profile == .Show else server.task == 0
}

// Decode the engine-coerced arguments. The version must be a String and a
// canonical decimal u64 when present, and an explicit null is refused. Omission
// is an absent member, so null and absence stay distinct.
detail_args :: proc(args: gql.Value) -> (out: Detail_Args, ok: bool) {
	offset, has_offset := gql.value_get(args, "offset")
	limit, has_limit := gql.value_get(args, "limit")
	if !has_offset || !has_limit || offset.kind != .Int || limit.kind != .Int { return {}, false }
	out.offset, out.limit = offset.i, limit.i
	if version, has := gql.value_get(args, "version"); has {
		if version.kind != .String { return {}, false }
		parsed, parsed_ok := wd.parse_u64(version.s)
		if !parsed_ok { return {}, false }
		out.guard = workcli.Guard{present = true, version = parsed}
	}
	for field in args.fields {
		if field.name != "offset" && field.name != "limit" && field.name != "version" { return {}, false }
	}
	if !wd.page_ok(out.offset, out.limit) || !wd.guard_present_ok(out.offset, out.guard.present) { return {}, false }
	return out, true
}

// Authorization admits only this host's principal, the query kind, the one
// profile root and valid typed arguments. The aggregate gate is one rs_check per
// request. A repeat of the same admitted root keeps the decision and never opens
// a second one.
@(private = "file")
detail_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Detail_Server)host
	if server == nil { return .Deny }
	identity := principal != nil && principal == detail_principal(server)
	allowed := wd.admit(server.profile, identity, kind == .Query, field)
	if allowed {
		_, allowed = detail_args(args)
	}
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// The consumer's destination: values copied into the request arena.
Detail_Copy :: struct {
	arena:   mem.Allocator,
	profile: wd.Profile,
	topic:   wb.Topic_ID,
	task:    wb.Task_ID,
	args:    Detail_Args,
	out:     gql.Value,
}

@(private = "file")
detail_copy_text :: proc(text: string, arena: mem.Allocator) -> (string, bool) {
	if len(text) == 0 { return "", true }
	bytes, err := make([]u8, len(text), arena)
	if err != nil { return "", false }
	copy(bytes, text)
	return string(bytes), true
}

@(private = "file")
detail_id_value :: proc(v: u64, arena: mem.Allocator) -> (gql.Value, bool) {
	text, ok := runtime_decimal(v, arena)
	return gql.v_str(text), ok
}

@(private = "file")
DETAIL_KIND_NAMES := [wb.Kind]string {
	.Topic   = "topic",
	.Folder  = "folder",
	.Project = "project",
	.Task    = "task",
}

@(private = "file")
detail_row_value :: proc(row: wb.Row, arena: mem.Allocator) -> (gql.Value, bool) {
	id, id_ok := detail_id_value(u64(row.id), arena)
	rev, rev_ok := detail_id_value(row.revision, arena)
	pos, pos_ok := detail_id_value(row.position, arena)
	title, title_ok := detail_copy_text(row.title, arena)
	fields, err := make([]gql.Field_Value, 7, arena)
	if !id_ok || !rev_ok || !pos_ok || !title_ok || err != nil { return {}, false }
	fields[0] = {name = "id", value = id}
	fields[1] = {name = "kind", value = gql.v_str(DETAIL_KIND_NAMES[row.kind])}
	fields[2] = {name = "title", value = gql.v_str(title)}
	fields[3] = {name = "status", value = gql.v_str(wb.status_names[row.status])}
	fields[4] = {name = "revision", value = rev}
	fields[5] = {name = "position", value = pos}
	fields[6] = {name = "depth", value = gql.v_int(i64(row.depth))}
	return gql.v_obj(fields), true
}

// Copy the allowed values of one task detail into the request arena. The view is
// borrowed, so nothing here keeps a slice of it. The row must be exactly the
// bound task of the bound topic and the guard must match the confirmed version
// again. Any failed allocation fails the whole read, never a partial answer.
detail_copy_show :: proc(ctx: rawptr, view: ^wv.View, version: u64) -> bool {
	copy_to := cast(^Detail_Copy)ctx
	arena := copy_to.arena
	if view.kind != .Detail || view.status != .Ok || view.version != version { return false }
	if !wd.guard_ok(copy_to.args.guard.present, copy_to.args.guard.version, version) { return false }
	d := &view.detail
	if d.row.id != copy_to.task || d.row.topic != copy_to.topic || d.row.kind == .Topic { return false }
	page := wd.slice_of(copy_to.args.offset, copy_to.args.limit, len(d.comments))
	if !wd.page_ok(copy_to.args.offset, copy_to.args.limit) { return false }
	version_value, version_ok := detail_id_value(version, arena)
	row_value, row_ok := detail_row_value(d.row, arena)
	places, places_err := make([]gql.Value, len(d.placements), arena)
	comments, comments_err := make([]gql.Value, page.shown, arena)
	top, top_err := make([]gql.Field_Value, 6, arena)
	if !version_ok || !row_ok || places_err != nil || comments_err != nil || top_err != nil { return false }
	for p, i in d.placements {
		parent, parent_ok := detail_id_value(u64(p.parent), arena)
		position, position_ok := detail_id_value(p.position, arena)
		fields, err := make([]gql.Field_Value, 3, arena)
		if !parent_ok || !position_ok || err != nil { return false }
		fields[0] = {name = "parent", value = parent}
		fields[1] = {name = "position", value = position}
		fields[2] = {name = "primary", value = gql.v_bool(p.primary)}
		places[i] = gql.v_obj(fields)
	}
	for i in 0 ..< page.shown {
		c := d.comments[page.start + i]
		id, id_ok := detail_id_value(u64(c.id), arena)
		body, body_ok := detail_copy_text(c.body, arena)
		fields, err := make([]gql.Field_Value, 2, arena)
		if !id_ok || !body_ok || err != nil { return false }
		fields[0] = {name = "id", value = id}
		fields[1] = {name = "body", value = gql.v_str(body)}
		comments[i] = gql.v_obj(fields)
	}
	top[0] = {name = "storeVersion", value = version_value}
	top[1] = {name = "row", value = row_value}
	top[2] = {name = "placements", value = gql.v_list(places)}
	top[3] = {name = "totalComments", value = gql.v_int(i64(page.total))}
	top[4] = {name = "truncated", value = gql.v_bool(page.truncated)}
	top[5] = {name = "comments", value = gql.v_list(comments)}
	copy_to.out = gql.v_obj(top)
	return true
}

// Copy the requested page of the lane order. Anchors and rows of another topic
// never pass, and the counts must account for exactly the sequence that was
// paged. Any failed allocation fails the whole read.
detail_copy_lanes :: proc(ctx: rawptr, view: ^wv.View, version: u64) -> bool {
	copy_to := cast(^Detail_Copy)ctx
	arena := copy_to.arena
	if view.kind != .Lanes || view.status != .Ok || view.version != version { return false }
	if !wd.guard_ok(copy_to.args.guard.present, copy_to.args.guard.version, version) { return false }
	if !wd.page_ok(copy_to.args.offset, copy_to.args.limit) { return false }
	sum := 0
	for status in wb.Status { sum += view.counts[status] }
	if sum != len(view.rows) { return false }
	for row in view.rows {
		if row.topic != copy_to.topic || row.kind == .Topic { return false }
	}
	page := wd.slice_of(copy_to.args.offset, copy_to.args.limit, len(view.rows))
	version_value, version_ok := detail_id_value(version, arena)
	rows, rows_err := make([]gql.Value, page.shown, arena)
	counts, counts_err := make([]gql.Value, wb.LANE_COUNT, arena)
	top, top_err := make([]gql.Field_Value, 5, arena)
	if !version_ok || rows_err != nil || counts_err != nil || top_err != nil { return false }
	for i in 0 ..< page.shown {
		value, ok := detail_row_value(view.rows[page.start + i], arena)
		if !ok { return false }
		rows[i] = value
	}
	for status in wb.Status {
		fields, err := make([]gql.Field_Value, 2, arena)
		if err != nil { return false }
		fields[0] = {name = "status", value = gql.v_str(wb.status_names[status])}
		fields[1] = {name = "count", value = gql.v_int(i64(view.counts[status]))}
		counts[int(status)] = gql.v_obj(fields)
	}
	top[0] = {name = "storeVersion", value = version_value}
	top[1] = {name = "totalRows", value = gql.v_int(i64(page.total))}
	top[2] = {name = "truncated", value = gql.v_bool(page.truncated)}
	top[3] = {name = "counts", value = gql.v_list(counts)}
	top[4] = {name = "rows", value = gql.v_list(rows)}
	copy_to.out = gql.v_obj(top)
	return true
}

// Production read: the one committed read of the bound topic or task.
detail_read :: proc(ctx: rawptr, server: ^Detail_Server, args: Detail_Args, arena: mem.Allocator) -> (gql.Value, bool) {
	copy_to := Detail_Copy{arena = arena, profile = server.profile, topic = server.topic, task = server.task, args = args}
	read_ok: bool
	switch server.profile {
	case .Show: read_ok = workcli.read_show(server.root, server.topic, server.task, args.guard, &copy_to, detail_copy_show)
	case .Lanes: read_ok = workcli.read_lanes(server.root, server.topic, args.guard, &copy_to, detail_copy_lanes)
	}
	if !read_ok { return {}, false }
	return copy_to.out, true
}

// Only a granted, accepted wrapper dispatch may call the store read. Any
// non-success is resolver .Failed (GraphQL RESOLVER, null data), the equivalent
// of a CLI refusal. No request or store bytes enter a diagnostic.
@(private = "file")
detail_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Detail_Server)host
	if server == nil { return {}, .Failed }
	typed, args_ok := detail_args(args)
	if !args_ok { return {}, .Failed }
	b := &server.session.base
	identity := principal != nil && principal == detail_principal(server)
	if !wd.grant(server.profile, detail_scope_valid(server), identity, kind == .Query, field, typed.offset, typed.limit, typed.guard.present, b.admitted, b.borrow, b.dispatches) { return {}, .Failed }
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	server.reads += 1
	value, read_ok := server.read(server.read_ctx, server, typed, arena)
	if !rs.rs_settle(&server.session, read_ok) || !read_ok { return {}, .Failed }
	return value, .None
}

// Production transport callback. ctx must be the Detail_Server and principal its
// own principal. Any other pair is refused before parsing. The engine expands
// fragments, checks aliases, coerces variables and preflights the whole
// operation against the budgets before any resolver runs.
detail_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Detail_Server)ctx
	if server == nil || principal == nil || principal != detail_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	mounted, err := gql.mount(server.schema.schema, detail_authorize, rawptr(server), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_json(&mounted, principal, body, limits, allocator)
}
