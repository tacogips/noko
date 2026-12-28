#+build darwin
package main

// The server state of `noko events serve` and its three queries,
// eventsServeStatus, eventSources and eventSchedules.

import "core:mem"
import "core:strings"
import evs "../../eventsserve"
import oc "../../occurrence"
import gql "../../../vendor/odin-graphql/graphql"

Ees_Schema :: struct {
	status_fields: [7]gql.Field_Def,
	source_fields: [2]gql.Field_Def,
	row_fields:    [9]gql.Field_Def,
	types:         [3]gql.Type_Def,
	queries:       [3]gql.Root,
	schema:        gql.Schema,
}

Ees_Server :: struct {
	run:       Ees_Run,
	tracker:   evs.Limit_Tracker,
	schema:    Ees_Schema,
	principal: u8, // its address is the one principal of this host
	schedules: Ees_Schedules,
	sources: Ees_Sources,
}

ees_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, _: gql.Value) -> gql.Decision {
	server := (^Ees_Server)(host)
	if server == nil || principal != rawptr(&server.principal) || kind != .Query {
		return .Deny
	}
	known := field == "eventsServeStatus" || field == "eventSources" || field == "eventSchedules"
	return .Allow if known else .Deny
}

// Every allocation is checked before it is used. A refusal yields an empty value
// and .Failed, never a partial reply.
@(private)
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
		items, items_error := make([]gql.Value, len(config.sources), arena)
		if items_error != nil {
			return {}, .Failed
		}
		for source, i in config.sources {
			fields, fields_error := make([]gql.Field_Value, 2, arena)
			if fields_error != nil {
				return {}, .Failed
			}
			fields[0] = {"id", gql.v_str(source.id)}
			fields[1] = {"kind", gql.v_str(source.kind)}
			items[i] = gql.v_obj(fields)
		}
		return gql.v_list(items), .None
	}
	if field == "eventSchedules" {
		return ees_schedule_values(server, arena)
	}
	fields, fields_error := make([]gql.Field_Value, 7, arena)
	if fields_error != nil {
		return {}, .Failed
	}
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

// Every string of the reply lives in arena or in the command arena.
@(private = "file")
ees_schedule_values :: proc(server: ^Ees_Server, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	s := &server.schedules
	config := server.run.config
	read_only := server.run.opts.read_only
	items, items_error := make([]gql.Value, len(s.rows), arena)
	if items_error != nil {
		return {}, .Failed
	}
	for &row, i in s.rows {
		fields, fields_error := make([]gql.Field_Value, 9, arena)
		if fields_error != nil {
			return {}, .Failed
		}
		cron := row.source >= 0
		id: string
		if cron {
			id = config.sources[row.source].id
		} else {
			joined, join_error := strings.concatenate({row.routine.record.id, "-cron"}, arena)
			if join_error != nil {
				return {}, .Failed
			}
			id = joined
		}
		next := gql.v_null()
		if row.state.has_next {
			buf: [20]u8
			text, err := strings.clone(oc.format_second(row.state.next, buf[:]), arena)
			if err != nil {
				return {}, .Failed
			}
			next = gql.v_str(text)
		}
		firing := (s.events_held || read_only) if cron else (s.store_held || read_only) && s.readable
		fields[0] = {"id", gql.v_str(id)}
		fields[1] = {"kind", gql.v_str("cron" if cron else "routine")}
		fields[2] = {"nextFireTime", next}
		fields[3] = {"overlapPolicy", gql.v_str(oc.policy_name(row.spec.rule.policy))}
		fields[4] = {"active", gql.v_int(i64(ees_agents_tagged(&server.run.agents, row.tag)))}
		fields[5] = {"queued", gql.v_int(i64(row.state.queued))}
		fields[6] = {"fired", gql.v_int(i64(row.fired))}
		fields[7] = {"skipped", gql.v_int(i64(row.state.skipped))}
		fields[8] = {"firing", gql.v_bool(firing)}
		items[i] = gql.v_obj(fields)
	}
	return gql.v_list(items), .None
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
	s.row_fields = {
		{name = "id", type = gql.ty_nn("String")},
		{name = "kind", type = gql.ty_nn("String")},
		{name = "nextFireTime", type = gql.ty("String")},
		{name = "overlapPolicy", type = gql.ty_nn("String")},
		{name = "active", type = gql.ty_nn("Int")},
		{name = "queued", type = gql.ty_nn("Int")},
		{name = "fired", type = gql.ty_nn("Int")},
		{name = "skipped", type = gql.ty_nn("Int")},
		{name = "firing", type = gql.ty_nn("Boolean")},
	}
	s.types = {
		{name = "EventsServeStatus", kind = .Object, fields = s.status_fields[:]},
		{name = "EventSource", kind = .Object, fields = s.source_fields[:]},
		{name = "EventSchedule", kind = .Object, fields = s.row_fields[:]},
	}
	s.queries = {
		{name = "eventsServeStatus", result = gql.ty_nn("EventsServeStatus"), resolve = ees_resolve},
		{name = "eventSources", result = gql.ty_nn_list_nn_items("EventSource"), resolve = ees_resolve},
		{name = "eventSchedules", result = gql.ty_nn_list_nn_items("EventSchedule"), resolve = ees_resolve},
	}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}
