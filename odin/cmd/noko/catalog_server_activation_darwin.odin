#+build darwin
package main

import catalog "../../catalog"
import cg "../../cataloggraphql"
import flowapi "../../flowapi"
import "core:mem"
import "core:strings"
import gql "../../../vendor/odin-graphql/graphql"

// The decoded strings borrow the request value for the call.
catalog_server_activation_request :: proc(active: bool, args: gql.Value) -> (request: catalog.Activation_Request, scope: string, ok: bool) {
 if args.kind != .Object || len(args.fields) != 1 || args.fields[0].name != "input" { return {}, "", false }
 input := args.fields[0].value
 if input.kind != .Object || len(input.fields) != 3 { return {}, "", false }
 target, has_target := gql.value_get(input, "target")
 revision, has_revision := gql.value_get(input, "expectedDefinitionRevision")
 state, has_state := gql.value_get(input, "expectedActivationState")
 if !has_target || !has_revision || !has_state || target.kind != .Object || len(target.fields) != 3 { return {}, "", false }
 id, has_id := gql.value_get(target, "workflowId")
 scope_value, has_scope := gql.value_get(target, "scope")
 origin, has_origin := gql.value_get(target, "originId")
 if !has_id || !has_scope || !has_origin || id.kind != .String || origin.kind != .String || revision.kind != .String { return {}, "", false }
 if (state.kind != .Enum && state.kind != .String) || (scope_value.kind != .Enum && scope_value.kind != .String) { return {}, "", false }
 if state.s != "ACTIVE" && state.s != "DEACTIVATED" { return {}, "", false }
 request = {id = id.s, active = active, expected_active = state.s == "ACTIVE", has_expected_active = true, has_origin = true, has_expected = true}
 // Blank or malformed tokens stay zero and are refused by the caller.
 if parsed, valid := catalog.cli_origin(origin.s); valid { request.origin = parsed }
 if parsed, valid := catalog.cli_snapshot(revision.s); valid { request.expected = parsed }
 return request, scope_value.s, true
}

activation_error_code :: proc(err: catalog.Error) -> (code, message: string) {
 #partial switch err {
 case .Missing: return "WORKFLOW_NOT_FOUND", "workflow was not found"
 case .Invalid_Input: return "INVALID_WORKFLOW", "workflow input is invalid"
 case .Invalid_Target: return "INVALID_ORIGIN", "workflow origin is invalid"
 case .Unauthorized: return "FORBIDDEN", "workflow operation is forbidden"
 case .Conflict, .Reserved: return "REGISTRY_CONFLICT", "workflow registry state has changed"
 case .Busy, .In_Use: return "WORKFLOW_REGISTRY_UNAVAILABLE", "workflow registry is unavailable"
 case .Unknown: return "REGISTRY_IO_FAILURE", "workflow registry operation outcome is unknown"
 }
 return "REGISTRY_IO_FAILURE", "workflow registry operation failed"
}

// entry is null for a refusal. All storage belongs to the request arena.
activation_payload :: proc(entry: gql.Value, err: catalog.Error, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 fields, fe := make([]gql.Field_Value, 5, arena)
 if fe != nil { return {}, .Failed }
 errors: []gql.Value
 if err != .None {
  list, le := make([]gql.Value, 1, arena)
  if le != nil { return {}, .Failed }
  parts, pe := make([]gql.Field_Value, 2, arena)
  if pe != nil { return {}, .Failed }
  code, message := activation_error_code(err)
  parts[0] = {name = "code", value = gql.v_enum(code)}
  parts[1] = {name = "message", value = gql.v_str(message)}
  list[0] = gql.v_obj(parts)
  errors = list
 }
 fields[0] = {name = "accepted", value = gql.v_bool(err == .None)}
 fields[1] = {name = "overwritten", value = gql.v_bool(false)}
 fields[2] = {name = "workflow", value = entry}
 fields[3] = {name = "retiredWorkflows", value = gql.v_list(nil)}
 fields[4] = {name = "errors", value = gql.v_list(errors)}
 return gql.v_obj(fields), .None
}

// Every input is decoded before the catalog opens. The catalog entry checks the
// same right again under the writer lock.
catalog_server_activation :: proc(server: ^Catalog_Server, action: flowapi.Catalog_Action, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 if action != .Activate && action != .Deactivate { return {}, .Failed }
 request, scope, decoded := catalog_server_activation_request(action == .Activate, args)
 if !decoded { return {}, .Failed }
 if scope != "USER" || request.origin == (catalog.Snapshot{}) { return activation_payload(gql.v_null(), .Invalid_Target, arena) }
 if !catalog.valid_id(request.id) || request.expected == (catalog.Snapshot{}) { return activation_payload(gql.v_null(), .Invalid_Input, arena) }
 // Reserve the success projection before any effect.
 entry, ee := make([]gql.Field_Value, 4, arena)
 if ee != nil { return {}, .Failed }
 text, te := make([]u8, 512, arena)
 if te != nil { return {}, .Failed }
 id, ie := strings.clone(request.id, arena)
 if ie != nil { return {}, .Failed }
 owner, open_error := catalog.open(server.root^, .Existing, arena)
 if open_error != .None { return activation_payload(gql.v_null(), open_error, arena) }
 result, set_error := catalog.set_activation(&owner, server.caller^, request, arena)
 close_error := catalog.close(&owner)
 if set_error != .None { return activation_payload(gql.v_null(), set_error, arena) }
 if close_error != .None { return activation_payload(gql.v_null(), .Unknown, arena) }
 token, ok := snapshot_token(text[:256], catalog.Snapshot{authority = result.key.authority, id = id, sequence = result.key.sequence})
 if !ok { return {}, .Failed }
 origin := text[256:]
 used := 0
 if !response_append(origin, &used, token[:32]) || !response_append(origin, &used, "/") || !response_append(origin, &used, id) { return {}, .Failed }
 entry[0] = {name = "workflowId", value = gql.v_str(id)}
 entry[1] = {name = "originId", value = gql.v_str(string(origin[:used]))}
 entry[2] = {name = "definitionRevision", value = gql.v_str(token)}
 entry[3] = {name = "activationState", value = gql.v_enum("ACTIVE" if result.active else "DEACTIVATED")}
 return activation_payload(gql.v_obj(entry), .None, arena)
}

// The standalone activation and consolidation hosts keep their strict inputs
// and answer with the complete 15 member entry. The first run sizes the largest
// reply without any effect. Only a document that passes it is executed.
Standalone_Perform :: #type proc(ctx, principal: rawptr, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error)

Standalone_Mutation :: struct {
 ctx, principal: rawptr,
 fields: [2]string, // the granted roots, empty when not granted
 perform: Standalone_Perform,
 probe, called: bool,
 // The contract of the host honors aliases and merged selections. The zero
 // value is the strict policy: one plain root and no alias anywhere.
 aliases: bool,
 authorized: int,
}

// The engine requires one query root. This one is never authorized.
@(private="file")
STANDALONE_NO_QUERY :: "standaloneBoundary"

@(private="file")
standalone_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
 m := cast(^Standalone_Mutation)host
 if m == nil || principal == nil || principal != m.principal || kind != .Mutation || len(field) == 0 { return .Deny }
 if (field != m.fields[0] && field != m.fields[1]) || m.authorized != 0 { return .Deny }
 m.authorized += 1
 return .Allow
}

@(private="file")
standalone_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 m := cast(^Standalone_Mutation)host
 if m == nil || principal != m.principal || kind != .Mutation || m.called { return {}, .Failed }
 m.called = true
 if !m.probe { return m.perform(m.ctx, principal, field, args, arena) }
 root, found := cg.public_root(field)
 if !found { return {}, .Failed }
 value, ok := cg.public_probe(root, args, false, arena)
 return value, .None if ok else .Failed
}

// The entry type and the types it names that the strict schemas lack.
standalone_entry_types :: proc(shared: ^cg.Public_Storage, types: []gql.Type_Def) {
 cg.public_schema_init(shared, standalone_resolve)
 names := [5]string{cg.TYPE_ENTRY, cg.TYPE_DIAGNOSTIC, cg.TYPE_SOURCE_KIND, cg.TYPE_PROVENANCE, cg.TYPE_JSON_OBJECT}
 for name, i in names { types[i] = cg.public_type(shared, name) }
}

// Both passes run under the same policy.
@(private="file")
standalone_run :: proc(server: ^gql.Server, m: ^Standalone_Mutation, body: []u8, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 if m.aliases { return gql.execute_json(server, m.principal, body, limits, allocator) }
 return gql.execute_single_json(server, m.principal, body, limits, allocator)
}

// planned is false when the document never reached a granted root, and then
// response is the probe response. The response belongs to the caller when ok.
standalone_execute :: proc(m: ^Standalone_Mutation, types: []gql.Type_Def, mutations: []gql.Root, body: []u8, limits: gql.Limits, allocator: mem.Allocator) -> (response: gql.Response, planned, ok: bool) {
 mounted: [2]gql.Root
 count := min(len(mutations), len(mounted))
 for i in 0..<count {
  mounted[i] = mutations[i]
  mounted[i].resolve = standalone_resolve
 }
 queries := [1]gql.Root{{name = STANDALONE_NO_QUERY, result = gql.ty("Boolean"), resolve = standalone_resolve}}
 server, mount_error := gql.mount({types = types, queries = queries[:], mutations = mounted[:count]}, standalone_authorize, rawptr(m), limits)
 if mount_error != .None { return {}, false, false }
 m.probe, m.called, m.authorized = true, false, 0
 first, err := standalone_run(&server, m, body, limits, allocator)
 if err != .None { return {}, false, false }
 if first.outcome != .Data || !m.called { return first, false, true }
 gql.destroy_response(&first, allocator)
 m.probe, m.called, m.authorized = false, false, 0
 second, second_error := standalone_run(&server, m, body, limits, allocator)
 if second_error != .None { return {}, true, false }
 return second, true, true
}

// Widen the four member entry of the strict activation reply.
@(private="file")
activation_widen :: proc(ctx, _: rawptr, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 action: flowapi.Catalog_Action = .Activate if field == cg.PUBLIC_NAMES[.Activate] else .Deactivate
 payload, failure := catalog_server_activation(cast(^Catalog_Server)ctx, action, args, arena)
 if failure != .None { return {}, failure }
 for &part in payload.fields {
  if part.name != "workflow" || part.value.kind != .Object { continue }
  id, _ := gql.value_get(part.value, "workflowId")
  origin, _ := gql.value_get(part.value, "originId")
  revision, _ := gql.value_get(part.value, "definitionRevision")
  state, _ := gql.value_get(part.value, "activationState")
  entry := cg.Public_Entry{
   facts = {workflow_id = id.s, origin_id = origin.s, partition = .User, mutable = true, active = state.s == cg.STATE_ACTIVE},
   revision = revision.s,
  }
  value, ok := cg.public_entry_value(entry, arena)
  if !ok { return {}, .Failed }
  part.value = value
 }
 return payload, .None
}

// handled is false unless the document is one granted activation mutation. Every
// other document keeps the behavior of the typed catalog route.
catalog_activation_execute :: proc(server: ^Catalog_Server, principal: rawptr, body: []u8, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, bool) {
 caller := server.caller
 if len(caller.principal) == 0 || (!caller.activate && !caller.deactivate) { return {}, false }
 strict: flowapi.Catalog_Activation_Types
 shared: cg.Public_Storage
 types: [12]gql.Type_Def
 flowapi.catalog_activation_types(&strict, types[:8])
 extra: [5]gql.Type_Def
 standalone_entry_types(&shared, extra[:])
 types[6] = extra[0]
 copy(types[8:], extra[1:])
 args := [1]gql.Input_Field{{name = "input", type = gql.ty_nn(flowapi.ACTIVATION_INPUT_TYPE)}}
 mutations: [2]gql.Root
 m := Standalone_Mutation{ctx = server, principal = principal, perform = activation_widen}
 roots := [2]cg.Public_Root{.Activate, .Deactivate}
 for root, i in roots {
  mutations[i] = {name = cg.PUBLIC_NAMES[root], args = args[:], result = gql.ty_nn(flowapi.ACTIVATION_PAYLOAD_TYPE)}
  if (root == .Activate && caller.activate) || (root == .Deactivate && caller.deactivate) { m.fields[i] = cg.PUBLIC_NAMES[root] }
 }
 response, planned, ok := standalone_execute(&m, types[:], mutations[:], body, limits, allocator)
 if !ok { return {}, false }
 if !planned {
  gql.destroy_response(&response, allocator)
  return {}, false
 }
 return response, true
}
