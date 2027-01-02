#+build darwin
package main

// The resolvers behind POST /graphql of `noko serve`. webhost owns admission and
// the socket. This file composes one read-only schema per admitted request: the
// bounded webProbe sample and, with a store grant only, the instance queries of
// instance_serve_darwin.odin. Every store entry passes lw.graphql_read.
// See docs/migration/noko-graphql-host-and-probe.md.

import "core:mem"
import "core:strconv"
import ins "../../instances"
import lw "../../localweb"
import rs "../../runtimesession"
import "../../webcli"
import wg "../../webgraphql"
import "../../webhost"
import gql "../../../vendor/odin-graphql/graphql"

WEB_PROBE_TYPE :: "WebProbe"
@(private = "file")
SAMPLE_TYPE :: "WebProbeInstance"
@(private = "file")
REVISION_DIGITS_MAX :: 19

// The webProbe types, shared by both profiles. Keep at a stable address.
Web_Probe_Schema :: struct {
	sample_fields: [2]gql.Field_Def,
	probe_fields:  [3]gql.Field_Def,
	types:         [2]gql.Type_Def,
}

web_probe_schema_init :: proc(s: ^Web_Probe_Schema) {
	s.sample_fields = {
		{name = wg.IDENTITY_FIELD, type = gql.ty_nn("String")},
		{name = wg.REVISION_FIELD, type = gql.ty_nn("String")},
	}
	s.probe_fields = {
		{name = wg.PORT_FIELD, type = gql.ty_nn("Int")},
		{name = wg.STORE_FIELD, type = gql.ty_nn("Boolean")},
		{name = wg.INSTANCES_FIELD, type = gql.ty_list_nn_items(SAMPLE_TYPE)},
	}
	s.types = {
		{name = SAMPLE_TYPE, kind = .Object, fields = s.sample_fields[:]},
		{name = WEB_PROBE_TYPE, kind = .Object, fields = s.probe_fields[:]},
	}
}

// The store operation behind the sample.
web_probe_operation :: proc() -> ins.Operation {
	return {verb = .List, limit = wg.SAMPLE_LIMIT, has_limit = true}
}

// The sample rows of a successful list.
web_probe_rows :: proc(items: []ins.Instance, arena: mem.Allocator) -> ([]gql.Value, bool) {
	rows, err := make([]gql.Value, len(items), arena)
	if err != nil { return nil, false }
	for &item, i in items {
		digits: [24]u8
		ok: bool
		rows[i], ok = web_sample_row(ins.text_string(&item.identity), strconv.write_uint(digits[:], item.revision, 10), arena)
		if !ok { return nil, false }
	}
	return rows, true
}

// Keep at a stable address while mounted. server is first because the reused
// instance resolver reads the mounted host as an Instance_Server.
Web_Graphql :: struct {
	server:       Instance_Server,
	port:         u16,
	granted:      bool,
	attempt:      ^lw.Graphql_Attempt, // borrowed from the connection
	run:          Instance_Execute_Proc, // the domain read, counted in tests
	probe:        Web_Probe_Schema,
	types:        [5]gql.Type_Def,
	queries:      [3]gql.Root,
	schema:       gql.Schema,
}

#assert(offset_of(Web_Graphql, server) == 0)

// The only store entry of this mount. context.user_ptr names the live request.
@(private = "file")
web_instance_run :: proc(target: ins.Target, op: ins.Operation, allocator: mem.Allocator) -> ins.Result {
	web := cast(^Web_Graphql)context.user_ptr
	if web == nil || !lw.graphql_read(web.attempt, web.granted) {
		return {allocator = allocator, error = .Resource}
	}
	return web.run(target, op, allocator)
}

@(private = "file")
web_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	web := cast(^Web_Graphql)host
	if web == nil { return .Deny }
	allowed := false
	if principal != nil && principal == instance_principal(&web.server) && kind == .Query {
		switch field {
		case wg.PROBE_ROOT: allowed = true
		case "workflowInstance", "workflowInstances": allowed = web.granted
		}
	}
	if !allowed {
		_ = rs.rs_check(&web.server.session, false)
		return .Deny
	}
	if web.server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&web.server.session, true) else .Deny
}

// The sample answer of both profiles. rows is nil without a grant.
web_probe_value :: proc(port: u16, granted: bool, rows: []gql.Value, arena: mem.Allocator) -> (gql.Value, bool) {
	fields, err := make([]gql.Field_Value, 3, arena)
	if err != nil { return {}, false }
	fields[0] = {name = wg.PORT_FIELD, value = gql.v_int(i64(port))}
	fields[1] = {name = wg.STORE_FIELD, value = gql.v_bool(granted)}
	fields[2] = {name = wg.INSTANCES_FIELD, value = gql.v_list(rows) if granted else gql.v_null()}
	return gql.v_obj(fields), true
}

@(private = "file")
web_sample_row :: proc(identity, revision: string, arena: mem.Allocator) -> (gql.Value, bool) {
	fields, err := make([]gql.Field_Value, 2, arena)
	name, name_err := make([]u8, len(identity), arena)
	version, version_err := make([]u8, len(revision), arena)
	if err != nil || name_err != nil || version_err != nil { return {}, false }
	copy(name, identity)
	copy(version, revision)
	fields[0] = {name = wg.IDENTITY_FIELD, value = gql.v_str(string(name))}
	fields[1] = {name = wg.REVISION_FIELD, value = gql.v_str(string(version))}
	return gql.v_obj(fields), true
}

// The widest possible answer, so budgets fail before the store is entered.
@(private = "file")
web_probe_sizing :: proc(web: ^Web_Graphql, arena: mem.Allocator) -> (gql.Value, bool) {
	if !web.granted { return web_probe_value(web.port, false, nil, arena) }
	identity: [ins.TEXT_BYTES]u8
	revision: [REVISION_DIGITS_MAX]u8
	for &b in identity { b = 'x' }
	for &b in revision { b = '9' }
	rows, err := make([]gql.Value, wg.SAMPLE_LIMIT, arena)
	if err != nil { return {}, false }
	for &row in rows {
		ok: bool
		row, ok = web_sample_row(string(identity[:]), string(revision[:]), arena)
		if !ok { return {}, false }
	}
	return web_probe_value(web.port, true, rows, arena)
}

// The first instance in service order, or an empty list from a readable store.
// An unavailable store fails the query.
@(private = "file")
web_probe_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	web := cast(^Web_Graphql)host
	if web == nil || principal == nil || principal != instance_principal(&web.server) || !web.server.session.base.admitted {
		return {}, .Failed
	}
	if web.server.probing {
		value, ok := web_probe_sizing(web, arena)
		return value, .None if ok else .Failed
	}
	if !web.granted {
		value, ok := web_probe_value(web.port, false, nil, arena)
		return value, .None if ok else .Failed
	}
	if !rs.rs_dispatch(&web.server.session) { return {}, .Failed }
	web.server.calls += 1
	result := web.server.run(web.server.target, web_probe_operation(), context.allocator)
	defer ins.result_release(&result)
	value: gql.Value
	ok := result.error == .None && len(result.items) <= wg.SAMPLE_LIMIT
	if ok {
		rows: []gql.Value
		rows, ok = web_probe_rows(result.items, arena)
		if ok { value, ok = web_probe_value(web.port, true, rows, arena) }
		if !ok { web.server.failure = .Resource }
	} else {
		web.server.failure = result.error if result.error != .None else .Corrupt
	}
	if !rs.rs_settle(&web.server.session, ok) || !ok { return {}, .Failed }
	return value, .None
}

@(private = "file")
web_graphql_init :: proc(web: ^Web_Graphql, request: ^webhost.Graphql_Request, run: Instance_Execute_Proc) -> bool {
	web^ = {}
	granted := request.store.root != ""
	if granted {
		target := ins.Target{root = request.store.root, profile = request.profile, scope = request.store.scope}
		if !instance_server_init(&web.server, target, .Read, "", web_instance_run) { return false }
	} else {
		rs.rs_init(&web.server.session)
	}
	web.port, web.granted, web.attempt, web.run = request.port, granted, request.attempt, run

	web_probe_schema_init(&web.probe)
	types, queries := copy(web.types[:], web.probe.types[:]), 1
	web.queries[0] = {name = wg.PROBE_ROOT, result = gql.ty_nn(WEB_PROBE_TYPE), resolve = web_probe_resolve}
	if granted {
		types += copy(web.types[types:], web.server.schema.types[:])
		queries += copy(web.queries[queries:], web.server.schema.queries[:])
	}
	web.schema = {types = web.types[:types], queries = web.queries[:queries]}
	return true
}

// A sizing pass that touches nothing, then at most one real resolution. Sizing
// output is never published.
@(private = "file")
web_graphql_execute :: proc(web: ^Web_Graphql, body: []u8, allocator: mem.Allocator) -> (gql.Response, bool) {
	limits := instance_limits()
	mounted, err := gql.mount(web.schema, web_authorize, rawptr(web), limits)
	if err != .None { return {}, false }
	context.user_ptr = web
	principal := instance_principal(&web.server)
	for probing in ([2]bool{true, false}) {
		web.server.probing = probing
		response, exec_err := gql.execute_single_json(&mounted, principal, body, limits, allocator)
		if exec_err != .None { return {}, false }
		if web.server.failure != .None {
			gql.destroy_response(&response, allocator)
			return instance_error_response(web.server.failure, web.server.failure_revision, allocator), true
		}
		if !probing || response.outcome != .Data { return response, true }
		gql.destroy_response(&response, allocator)
	}
	return {}, false
}

// One request on a fresh admitted runtime session. run is the domain read.
web_graphql_answer :: proc(request: ^webhost.Graphql_Request, run: Instance_Execute_Proc, allocator: mem.Allocator) -> (body: []u8, ok: bool) {
	if request == nil || request.attempt == nil || request.attempt.phase != .Dispatched || run == nil { return nil, false }
	web, err := new(Web_Graphql, allocator)
	if err != nil { return nil, false }
	defer {
		mem.zero_explicit(web, size_of(Web_Graphql))
		free(web, allocator)
	}
	if !web_graphql_init(web, request, run) { return nil, false }
	session := &web.server.session
	if !rs.rs_prepare(session, true) || !rs.rs_bind(session, true) || !rs.rs_begin(session) || !rs.rs_identify(session, true) {
		return nil, false
	}
	response, answered := web_graphql_execute(web, request.body, allocator)
	_ = rs.rs_finish(session, answered)
	_ = rs.rs_stop(session)
	if !answered { return nil, false }
	return response.body, true
}

@(private = "file")
web_graphql_handle :: proc(request: ^webhost.Graphql_Request, allocator: mem.Allocator) -> ([]u8, bool) {
	// Only the public profile mounts a context. The profile is fixed at launch.
	if request.ctx != nil { return web_public_answer(request, allocator) }
	return web_graphql_answer(request, instance_execute_native, allocator)
}

@(private = "file")
web_graphql_limit :: proc() -> int {
	return instance_limits().body_bytes
}

// Installed before main, so `noko serve` needs no change to mount the route.
@(init)
web_graphql_install :: proc "contextless" () {
	webcli.graphql_install({handle = web_graphql_handle, limit = web_graphql_limit, open = web_public_open, close = web_public_close})
}
