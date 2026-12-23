#+build darwin
package main

// The GraphQL side of `noko workflow serve --configuration`.
//
// A read launch mounts one query root and its resolver inspects the profile
// once. A write launch mounts one mutation root and a query placeholder that
// always denies. The mutation resolver is a probe without any IO. It projects
// the view that a confirmed write must produce, so the engine serializes the
// success body before anything is written. One owner call follows. The probe
// body is sent only when the owner confirms that exact result.

import "core:mem"
import "core:strings"
import "core:time"
import cg "../../configgraph"
import flowapi "../../flowapi"
import lc "../../localconfig"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

CONFIG_READ_FIELD :: "configuration"
CONFIG_UPDATE_FIELD :: "updateAppearanceConfiguration"
CONFIG_QUERY_PLACEHOLDER :: "configurationUnavailable"
CONFIG_INPUT_TYPE :: "UpdateAppearanceConfigurationInput"
// The one redacted owner failure. It carries null data and no detail.
CONFIG_FAILURE_BODY :: `{"data":null,"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER"}}]}`

// Keep this storage at a stable address until the mounted server is unused.
Config_Schema :: struct {
	appearance_fields: [1]gql.Field_Def,
	view_fields:       [4]gql.Field_Def,
	input_fields:      [3]gql.Input_Field,
	types:             [3]gql.Type_Def,
	args:              [1]gql.Input_Field,
	queries:           [1]gql.Root,
	mutations:         [1]gql.Root,
	schema:            gql.Schema,
}

// The frozen launch: one locator and one grant.
Config_Server :: struct {
	session:     rs.Runtime_Session,
	gate:        cg.Gate,
	schema:      Config_Schema,
	principal:   u8, // its address is the one principal of this generation
	loc:         lc.Locator,
	start:       time.Tick,
	// The probe's admitted request, held by value.
	probe_calls: int,
	change:      lc.Appearance_Change,
	expect_name: [lc.MAX_NAME]u8,
	expect_n:    int,
	// Owner calls and the last distinct owner reason.
	reads:       int,
	writes:      int,
	reason:      lc.Reason,
}

@(private = "file")
config_generation_counter: u64

config_principal :: proc(server: ^Config_Server) -> rawptr {
	return rawptr(&server.principal)
}

config_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

@(private = "file")
config_schema_init :: proc(server: ^Config_Server) {
	s := &server.schema
	s^ = {}
	s.appearance_fields[0] = {name = "colorScheme", type = gql.ty_nn("String")}
	s.view_fields = {
		{name = "profile", type = gql.ty_nn("String")},
		{name = "revision", type = gql.ty_nn("String")},
		{name = "profiles", type = gql.ty_nn_list_nn_items("String")},
		{name = "appearance", type = gql.ty_nn("AppearanceConfiguration")},
	}
	s.types[0] = {name = "AppearanceConfiguration", kind = .Object, fields = s.appearance_fields[:]}
	s.types[1] = {name = "Configuration", kind = .Object, fields = s.view_fields[:]}
	if server.gate.grant == .Read {
		s.queries[0] = {name = CONFIG_READ_FIELD, result = gql.ty_nn("Configuration"), resolve = config_read_resolve}
		s.schema = {types = s.types[:2], queries = s.queries[:]}
		return
	}
	s.input_fields = {
		{name = "expectedProfile", type = gql.ty_nn("String")},
		{name = "expectedRevision", type = gql.ty_nn("String")},
		{name = "colorScheme", type = gql.ty_nn("String")},
	}
	s.types[2] = {name = CONFIG_INPUT_TYPE, kind = .Input_Object, inputs = s.input_fields[:]}
	s.args[0] = {name = "input", type = gql.ty_nn(CONFIG_INPUT_TYPE)}
	s.queries[0] = {name = CONFIG_QUERY_PLACEHOLDER, result = gql.ty("String"), resolve = config_probe_resolve}
	s.mutations[0] = {name = CONFIG_UPDATE_FIELD, args = s.args[:], result = gql.ty_nn("Configuration"), resolve = config_probe_resolve}
	s.schema = {types = s.types[:], queries = s.queries[:], mutations = s.mutations[:]}
}

// Prepare the server in place. Nothing is read.
config_server_init :: proc(server: ^Config_Server, loc: lc.Locator, grant: cg.Grant) -> bool {
	if server == nil { return false }
	server^ = {}
	config_generation_counter += 1
	if !loc.valid || !cg.gate_init(&server.gate, grant, config_generation_counter) { return false }
	server.loc = loc
	server.start = time.tick_now() // the host overwrites it with the process start
	rs.rs_init(&server.session)
	config_schema_init(server)
	return true
}

// The mount check behind rs_prepare.
config_server_mount_ok :: proc(server: ^Config_Server) -> bool {
	_, err := gql.mount(server.schema.schema, config_authorize, rawptr(server), config_limits())
	return err == .None
}

@(private = "file")
config_root :: proc(field: string) -> cg.Root {
	switch field {
	case CONFIG_READ_FIELD: return .Configuration
	case CONFIG_UPDATE_FIELD: return .Update_Appearance
	}
	return .Other
}

// Only this generation's principal, the granted kind and the granted root.
@(private = "file")
config_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Config_Server)host
	if server == nil { return .Deny }
	op: cg.Kind = .Query if kind == .Query else .Mutation
	if principal == nil || principal != config_principal(server) || !cg.gate_allows(&server.gate, server.gate.generation, op, config_root(field)) {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// The one view of both roots. The name is the granted one and the list holds
// exactly that name.
@(private = "file")
config_view :: proc(server: ^Config_Server, revision: u64, color: lc.Color, arena: mem.Allocator) -> (gql.Value, bool) {
	digits: [20]u8
	text, terr := strings.clone(lc.format_u64(&digits, revision), arena)
	fields, ferr := make([]gql.Field_Value, 4, arena)
	appearance, aerr := make([]gql.Field_Value, 1, arena)
	profiles, perr := make([]gql.Value, 1, arena)
	if terr != nil || ferr != nil || aerr != nil || perr != nil { return {}, false }
	name := lc.locator_name(&server.loc)
	profiles[0] = gql.v_str(name)
	appearance[0] = {"colorScheme", gql.v_str(lc.color_text(color))}
	fields[0] = {"profile", gql.v_str(name)}
	fields[1] = {"revision", gql.v_str(text)}
	fields[2] = {"profiles", gql.v_list(profiles)}
	fields[3] = {"appearance", gql.v_obj(appearance)}
	return gql.v_obj(fields), true
}

@(private = "file")
config_read_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Config_Server)host
	if server == nil || principal == nil || principal != config_principal(server) || kind != .Query || field != CONFIG_READ_FIELD { return {}, .Failed }
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	if config_expired(server) || !cg.gate_dispatch(&server.gate, server.gate.generation, .Query, .Configuration) {
		_ = rs.rs_settle(&server.session, false)
		return {}, .Failed
	}
	server.reads += 1
	s, r := lc.inspect(&server.loc)
	server.reason = r
	view: gql.Value
	ok := r == .None
	if ok { view, ok = config_view(server, s.revision, s.color, arena) }
	_ = cg.gate_settle(&server.gate, server.gate.generation, ok)
	_ = rs.rs_settle(&server.session, ok)
	if !ok { return {}, .Failed }
	return view, .None
}

// The probe never touches a file. It admits the typed request once and
// projects the view of the successor revision.
@(private = "file")
config_probe_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Config_Server)host
	if server == nil || principal == nil || principal != config_principal(server) || kind != .Mutation || field != CONFIG_UPDATE_FIELD { return {}, .Failed }
	if server.probe_calls != 0 { return {}, .Failed }
	input, found := gql.value_get(args, "input")
	if !found || input.kind != .Object || len(input.fields) != 3 { return {}, .Failed }
	profile, pok := gql.value_get(input, "expectedProfile")
	revision, rok := gql.value_get(input, "expectedRevision")
	color, cok := gql.value_get(input, "colorScheme")
	if !pok || !rok || !cok || profile.kind != .String || revision.kind != .String || color.kind != .String { return {}, .Failed }
	change, r := lc.admit_appearance(lc.locator_name(&server.loc), profile.s, revision.s, color.s)
	server.reason = r
	if r != .None || len(profile.s) > len(server.expect_name) { return {}, .Failed }
	view, ok := config_view(server, change.expected + 1, change.color, arena)
	if !ok { return {}, .Failed }
	server.change = change
	server.expect_n = copy(server.expect_name[:], profile.s)
	server.probe_calls = 1
	return view, .None
}

// The request lifetime. Signals and the hard alarm end the process themselves.
@(private = "file")
config_expired :: proc(server: ^Config_Server) -> bool {
	return server.gate.retired || time.tick_diff(server.start, time.tick_now()) >= time.Duration(CATALOG_SERVE_RUN_NS)
}

// The fixed failure envelope. A nil body means the allocation failed.
@(private = "file")
config_failure :: proc(allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	body, err := make([]u8, len(CONFIG_FAILURE_BODY), allocator)
	if err != nil { return {}, .Out_Of_Memory }
	copy(body, CONFIG_FAILURE_BODY)
	return gql.Response{body = body, outcome = .Failed, code = .Resolver}, .None
}

// Spend the one dispatch and enter the owner once. True only for the exact
// projected result.
@(private = "file")
config_write :: proc(server: ^Config_Server) -> bool {
	if !rs.rs_dispatch(&server.session) { return false }
	if config_expired(server) || !cg.gate_dispatch(&server.gate, server.gate.generation, .Mutation, .Update_Appearance) {
		_ = rs.rs_settle(&server.session, false)
		return false
	}
	server.writes += 1
	s, r := lc.set_appearance(&server.loc, string(server.expect_name[:server.expect_n]), server.change)
	server.reason = r
	confirmed := r == .None && s.revision == server.change.expected + 1 && s.color == server.change.color
	_ = cg.gate_settle(&server.gate, server.gate.generation, confirmed)
	_ = rs.rs_settle(&server.session, confirmed)
	return confirmed && cg.gate_reply(&server.gate, server.gate.generation)
}

// Production transport callback. ctx must be the Config_Server and principal
// its own principal. The response body belongs to the caller.
config_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Config_Server)ctx
	if server == nil || principal == nil || principal != config_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	if !cg.gate_reserve(&server.gate, server.gate.generation) {
		return gql.error_response(.Forbidden, allocator = allocator), .None
	}
	lim := limits
	lim.root_fields = 1
	mounted, err := gql.mount(server.schema.schema, config_authorize, rawptr(server), lim)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	response, exec_err := gql.execute_single_json(&mounted, principal, body, lim, allocator)
	if exec_err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	// A fixed engine or resolver refusal. No write was dispatched.
	if response.outcome != .Data { return response, .None }
	if server.gate.grant == .Read {
		if cg.gate_reply(&server.gate, server.gate.generation) { return response, .None }
		gql.destroy_response(&response, allocator)
		return config_failure(allocator)
	}
	// Reserve the failure before the owner call so nothing can fail after it.
	failure, ferr := config_failure(allocator)
	if ferr != .None || server.probe_calls != 1 || len(response.body) > lim.response_bytes || !config_write(server) {
		gql.destroy_response(&response, allocator)
		return failure, ferr
	}
	gql.destroy_response(&failure, allocator)
	return response, .None
}
