#+build darwin
package main

// The server state of `noko events serve` and its two queries,
// eventsServeStatus and eventSources.

import "core:mem"
import evs "../../eventsserve"
import gql "../../../vendor/odin-graphql/graphql"

Ees_Schema :: struct {
	status_fields: [7]gql.Field_Def,
	source_fields: [2]gql.Field_Def,
	types:         [2]gql.Type_Def,
	queries:       [2]gql.Root,
	schema:        gql.Schema,
}

Ees_Server :: struct {
	run:       Ees_Run,
	tracker:   evs.Limit_Tracker,
	schema:    Ees_Schema,
	principal: u8, // its address is the one principal of this host
}

ees_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, _: gql.Value) -> gql.Decision {
	server := (^Ees_Server)(host)
	if server == nil || principal != rawptr(&server.principal) || kind != .Query {
		return .Deny
	}
	return .Allow if field == "eventsServeStatus" || field == "eventSources" else .Deny
}

@(private = "file")
ees_resolve :: proc(
	host, principal: rawptr,
	kind: gql.Op_Kind,
	field: string,
	_: gql.Value,
	arena: mem.Allocator,
) -> (
	gql.Value,
	gql.Resolver_Error,
) {
	server := (^Ees_Server)(host)
	if server == nil || principal != rawptr(&server.principal) || kind != .Query {
		return {}, .Failed
	}
	config := server.run.config
	if field == "eventSources" {
		items := make([]gql.Value, len(config.sources), arena)
		for source, i in config.sources {
			fields := make([]gql.Field_Value, 2, arena)
			fields[0] = {"id", gql.v_str(source.id)}
			fields[1] = {"kind", gql.v_str(source.kind)}
			items[i] = gql.v_obj(fields)
		}
		return gql.v_list(items), .None
	}
	fields := make([]gql.Field_Value, 7, arena)
	fields[0] = {"readOnly", gql.v_bool(server.run.opts.read_only)}
	remaining := gql.v_int(i64(server.tracker.remaining)) if server.tracker.enabled else gql.v_null()
	fields[1] = {"limitRemaining", remaining}
	fields[2] = {"processedCount", gql.v_int(i64(server.tracker.processed))}
	fields[3] = {"sourceCount", gql.v_int(i64(len(config.sources)))}
	fields[4] = {"ruleCount", gql.v_int(i64(len(config.rules)))}
	agents := &server.run.agents
	ceiling := gql.v_str(evs.agent_access_name(agents.limit)) if agents.granted else gql.v_null()
	fields[5] = {"agentSandboxLimit", ceiling}
	fields[6] = {"agentRunsActive", gql.v_int(i64(ees_agents_active(agents)))}
	return gql.v_obj(fields), .None
}

ees_schema_init :: proc(s: ^Ees_Schema) {
	s.status_fields = {
		{name = "readOnly", type = gql.ty_nn("Boolean")},
		{name = "limitRemaining", type = gql.ty("Int")},
		{name = "processedCount", type = gql.ty_nn("Int")},
		{name = "sourceCount", type = gql.ty_nn("Int")},
		{name = "ruleCount", type = gql.ty_nn("Int")},
		{name = "agentSandboxLimit", type = gql.ty("String")},
		{name = "agentRunsActive", type = gql.ty_nn("Int")},
	}
	s.source_fields = {{name = "id", type = gql.ty_nn("String")}, {name = "kind", type = gql.ty_nn("String")}}
	s.types = {
		{name = "EventsServeStatus", kind = .Object, fields = s.status_fields[:]},
		{name = "EventSource", kind = .Object, fields = s.source_fields[:]},
	}
	s.queries = {
		{name = "eventsServeStatus", result = gql.ty_nn("EventsServeStatus"), resolve = ees_resolve},
		{name = "eventSources", result = gql.ty_nn_list_nn_items("EventSource"), resolve = ees_resolve},
	}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}
