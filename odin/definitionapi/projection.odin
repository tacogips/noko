package definitionapi

// Which values a request can observe is decided by the GraphQL engine itself.
// The same operation and variables run against a pure schema twice. Only the
// protected value differs between the runs, at equal length. A different
// response means the selection reaches the value through some field, alias or
// fragment. Comments, strings and excluded selections cannot change it. No
// store is opened and no query text is read here.

import "core:mem"
import gql "../../vendor/odin-graphql/graphql"

@(private)
Probe :: struct {
	api:    ^Api,
	mark:   string,
	called: bool,
	// Routing asks only whether this schema knows the operation.
	any_grant: bool,
}

@(private)
probe_authorize :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	probe := cast(^Probe)host
	if probe == nil || who != principal(probe.api) {return .Deny}
	if !probe.any_grant && !allowed(probe.api, kind, field) {return .Deny}
	return .Allow
}

@(private)
probe_resolve :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	probe := cast(^Probe)host
	if probe == nil {return {}, .Failed}
	probe.called = true
	mark := transmute([]u8)probe.mark
	value, ok := project({version = 1, revision = 1, document = mark}, arena)
	if !ok {return {}, .Failed}
	return value, .None
}

@(private)
probe_run :: proc(probe: ^Probe, body: []byte, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	storage: Schema_Storage
	schema_init(&storage, probe_resolve)
	lim := limits()
	server, err := gql.mount(storage.schema, probe_authorize, rawptr(probe), lim)
	if err != .None {return refuse(.Internal, allocator)}
	return gql.execute_json(&server, principal(probe.api), body, lim, allocator)
}

// True when the body is an operation of this schema. No effect and no grant
// follows from the answer.
admits :: proc(api: ^Api, body: []byte, allocator := context.allocator) -> bool {
	if api == nil || len(body) > limits().body_bytes {return false}
	probe := Probe{api = api, mark = "a", any_grant = true}
	response, err := probe_run(&probe, body, allocator)
	if err != .None {return false}
	defer gql.destroy_response(&response, allocator)
	return response.outcome == .Data && probe.called
}

// cleared is true when execution may proceed for a caller without the source
// right. Otherwise response is the refusal to return.
@(private)
without_source :: proc(api: ^Api, body: []byte, allocator: mem.Allocator) -> (response: gql.Response, err: gql.Exec_Error, cleared: bool) {
	first := Probe{api = api, mark = "a"}
	response, err = probe_run(&first, body, allocator)
	// A rejected or denied probe never reached a value and is returned as is.
	if err != .None || response.outcome != .Data || !first.called {return}
	second := Probe{api = api, mark = "b"}
	other, other_err := probe_run(&second, body, allocator)
	if other_err != .None {
		gql.destroy_response(&response, allocator)
		return {}, other_err, false
	}
	same := second.called && other.outcome == .Data && string(other.body) == string(response.body)
	gql.destroy_response(&other, allocator)
	gql.destroy_response(&response, allocator)
	if same {return {}, .None, true}
	response, err = refuse(.Forbidden, allocator)
	return
}
