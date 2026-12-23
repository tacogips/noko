package flowapi

// Transport and admission for the one consolidation mutation. The host callback
// owns storage. Nothing here reads files, opens a store or sees a catalog type.

import "core:mem"
import "core:strings"
import gql "../../vendor/odin-graphql/graphql"

CONSOLIDATE_SOURCES_MIN :: 2
CONSOLIDATE_SOURCES_MAX :: 7

Consolidate_Refusal :: enum {
 None, Workflow_Not_Found, Immutable_Workflow, Duplicate_Workflow, Invalid_Workflow,
 Invalid_Origin, Invalid_Retire_Mode, Unsupported_Bundle_Reference,
 Workflow_Registry_Unavailable, Forbidden, Registry_Conflict, Registry_Io_Failure,
}

consolidate_refusal_code :: proc(refusal: Consolidate_Refusal) -> string {
 switch refusal {
 case .None: return ""
 case .Workflow_Not_Found: return "WORKFLOW_NOT_FOUND"
 case .Immutable_Workflow: return "IMMUTABLE_WORKFLOW"
 case .Duplicate_Workflow: return "DUPLICATE_WORKFLOW"
 case .Invalid_Workflow: return "INVALID_WORKFLOW"
 case .Invalid_Origin: return "INVALID_ORIGIN"
 case .Invalid_Retire_Mode: return "INVALID_RETIRE_MODE"
 case .Unsupported_Bundle_Reference: return "UNSUPPORTED_BUNDLE_REFERENCE"
 case .Workflow_Registry_Unavailable: return "WORKFLOW_REGISTRY_UNAVAILABLE"
 case .Forbidden: return "FORBIDDEN"
 case .Registry_Conflict: return "REGISTRY_CONFLICT"
 case .Registry_Io_Failure: return "REGISTRY_IO_FAILURE"
 }
 return ""
}

consolidate_refusal_message :: proc(refusal: Consolidate_Refusal) -> string {
 switch refusal {
 case .None: return ""
 case .Workflow_Not_Found: return "workflow was not found"
 case .Immutable_Workflow: return "workflow is immutable"
 case .Duplicate_Workflow: return "workflow already exists"
 case .Invalid_Workflow: return "workflow input is invalid"
 case .Invalid_Origin: return "workflow origin is invalid"
 case .Invalid_Retire_Mode: return "workflow retire mode is invalid"
 case .Unsupported_Bundle_Reference: return "workflow bundle reference is unavailable"
 case .Workflow_Registry_Unavailable: return "workflow registry is unavailable"
 case .Forbidden: return "workflow operation is forbidden"
 case .Registry_Conflict: return "workflow registry state has changed"
 case .Registry_Io_Failure: return "workflow registry operation failed"
 }
 return ""
}

// Strings borrow the request arena.
Consolidate_Target :: struct { workflow_id, origin_id: string }
Consolidate_Request :: struct {
 targets: [CONSOLIDATE_SOURCES_MAX]Consolidate_Target,
 count: int,
 handle, request: string,
 // False when the caller sent no key. The host then allocates one.
 keyed: bool,
 activate: bool,
}

// Committed facts of one revision. Strings are allocated in the request arena.
Consolidate_Entry :: struct { workflow_id, origin_id, revision: string, active: bool }
// entries[0] is the replacement when refusal is None.
Consolidate_Reply :: struct {
 refusal: Consolidate_Refusal,
 entries: [CONSOLIDATE_SOURCES_MAX+1]Consolidate_Entry,
 count: int,
}

Consolidate_Apply :: #type proc(host, principal: rawptr, request: ^Consolidate_Request, arena: mem.Allocator) -> Consolidate_Reply

@(private)
Consolidate_Execution :: struct {
 principal, host: rawptr,
 apply: Consolidate_Apply,
 probe: bool,
 authorized: int,
 called: bool,
}

// Decode coerced arguments. Domain refusals are decided before the host runs.
consolidate_decode :: proc(args: gql.Value) -> (Consolidate_Request, Consolidate_Refusal) {
 result := Consolidate_Request{activate = true}
 input, found := gql.value_get(args, "input")
 if !found || input.kind != .Object { return {}, .Invalid_Workflow }
 sources, _ := gql.value_get(input, "sources")
 replacement, _ := gql.value_get(input, "replacement")
 mode, _ := gql.value_get(input, "retireMode")
 activate, has_activate := gql.value_get(input, "activateReplacement")
 request, _ := gql.value_get(input, "request")
 // A singleton wrapped by coercion is not an explicit list of sources.
 if sources.kind != .List || sources.implicit_list || len(sources.items) < CONSOLIDATE_SOURCES_MIN || len(sources.items) > CONSOLIDATE_SOURCES_MAX { return {}, .Invalid_Workflow }
 if mode.kind != .Enum || mode.s != "DEACTIVATE" { return {}, .Invalid_Retire_Mode }
 if has_activate && activate.kind == .Bool { result.activate = activate.b }
 kind, _ := gql.value_get(replacement, "kind")
 value, _ := gql.value_get(replacement, "value")
 if kind.kind != .Enum || kind.s != "MANAGED_REFERENCE" || value.kind != .String || len(strings.trim_space(value.s)) == 0 { return {}, .Unsupported_Bundle_Reference }
 result.handle = value.s
 if request.kind == .String {
  result.keyed = true
  result.request = request.s
 }
 for item, i in sources.items {
  id, _ := gql.value_get(item, "workflowId")
  scope, _ := gql.value_get(item, "scope")
  origin, _ := gql.value_get(item, "originId")
  if id.kind != .String { return {}, .Invalid_Workflow }
  if scope.kind != .Enum || scope.s != "USER" || origin.kind != .String || len(strings.trim_space(origin.s)) == 0 { return {}, .Invalid_Origin }
  for previous in result.targets[:i] {
   if previous.workflow_id == id.s || previous.origin_id == origin.s { return {}, .Invalid_Workflow }
  }
  result.targets[i] = {workflow_id = id.s, origin_id = origin.s}
  result.count += 1
 }
 return result, .None
}

@(private)
consolidate_object :: proc(fields: []gql.Field_Value, arena: mem.Allocator) -> (gql.Value, bool) {
 out, err := make([]gql.Field_Value, len(fields), arena)
 if err != nil { return {}, false }
 copy(out, fields)
 return gql.v_obj(out), true
}

@(private)
consolidate_entry_value :: proc(entry: Consolidate_Entry, arena: mem.Allocator) -> (gql.Value, bool) {
 state := "DEACTIVATED"
 if entry.active { state = "ACTIVE" }
 fields := [4]gql.Field_Value{
  {"workflowId", gql.v_str(entry.workflow_id)},
  {"originId", gql.v_str(entry.origin_id)},
  {"activationState", gql.v_enum(state)},
  {"definitionRevision", gql.v_str(entry.revision)},
 }
 return consolidate_object(fields[:], arena)
}

@(private)
consolidate_payload :: proc(reply: Consolidate_Reply, arena: mem.Allocator) -> (gql.Value, bool) {
 accepted := reply.refusal == .None
 if accepted && (reply.count < 1 || reply.count > len(reply.entries)) { return {}, false }
 workflow := gql.v_null()
 retired_count := 0
 error_count := 1
 if accepted { retired_count = reply.count-1; error_count = 0 }
 retired, retired_err := make([]gql.Value, retired_count, arena)
 if retired_err != nil { return {}, false }
 errors, errors_err := make([]gql.Value, error_count, arena)
 if errors_err != nil { return {}, false }
 if accepted {
  ok: bool
  workflow, ok = consolidate_entry_value(reply.entries[0], arena)
  if !ok { return {}, false }
  for i in 0..<retired_count {
   retired[i], ok = consolidate_entry_value(reply.entries[i+1], arena)
   if !ok { return {}, false }
  }
 } else {
  fields := [2]gql.Field_Value{
   {"code", gql.v_enum(consolidate_refusal_code(reply.refusal))},
   {"message", gql.v_str(consolidate_refusal_message(reply.refusal))},
  }
  ok: bool
  errors[0], ok = consolidate_object(fields[:], arena)
  if !ok { return {}, false }
 }
 fields := [5]gql.Field_Value{
  {"accepted", gql.v_bool(accepted)},
  {"overwritten", gql.v_bool(false)},
  {"workflow", workflow},
  {"retiredWorkflows", gql.v_list(retired)},
  {"errors", gql.v_list(errors)},
 }
 return consolidate_object(fields[:], arena)
}

// The largest successful reply the host can produce.
@(private)
consolidate_worst_reply :: proc(arena: mem.Allocator) -> (Consolidate_Reply, bool) {
 text, err := make([]u8, 181, arena)
 if err != nil { return {}, false }
 for &c in text { c = 'a' }
 reply := Consolidate_Reply{count = CONSOLIDATE_SOURCES_MAX+1}
 for &entry in reply.entries {
  entry = {workflow_id = string(text[:128]), origin_id = string(text), revision = string(text), active = false}
 }
 return reply, true
}

@(private)
consolidate_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
 if host == nil || principal == nil { return .Deny }
 execution := cast(^Consolidate_Execution)host
 if principal != execution.principal || kind != .Mutation || field != CONSOLIDATE_FIELD { return .Deny }
 // Every planned root is authorized before any resolver, so a second
 // invocation rejects the whole document without an effect.
 if execution.authorized != 0 { return .Deny }
 execution.authorized += 1
 return .Allow
}

@(private)
consolidate_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 if host == nil || principal == nil { return {}, .Failed }
 execution := cast(^Consolidate_Execution)host
 if execution.called || principal != execution.principal || kind != .Mutation || field != CONSOLIDATE_FIELD { return {}, .Failed }
 execution.called = true
 reply: Consolidate_Reply
 if execution.probe {
  ok: bool
  reply, ok = consolidate_worst_reply(arena)
  if !ok { return {}, .Failed }
 } else {
  request, refusal := consolidate_decode(args)
  if refusal != .None { reply.refusal = refusal } else {
   reply = execution.apply(execution.host, principal, &request, arena)
  }
 }
 value, ok := consolidate_payload(reply, arena)
 if !ok { return {}, .Failed }
 return value, .None
}

// True when the body is an operation of the consolidation schema. The probe
// never reaches a host and grants nothing. A shared endpoint uses it to route.
consolidate_admits :: proc(principal: rawptr, body: []byte, limits: gql.Limits, allocator := context.allocator) -> bool {
 if principal == nil { return false }
 storage: Consolidate_Schema_Storage
 if !consolidate_schema_init(&storage, consolidate_resolve) { return false }
 execution := Consolidate_Execution{principal = principal, probe = true}
 server, mount_err := gql.mount(storage.schema, consolidate_authorize, rawptr(&execution), limits)
 if mount_err != .None { return false }
 response, err := gql.execute_json(&server, principal, body, limits, allocator)
 if err != .None { return false }
 defer gql.destroy_response(&response, allocator)
 return response.outcome == .Data && execution.called
}

// principal is already authenticated and granted is the local operator flag.
// The document first runs against a worst-case probe without effects. The host
// runs only when that probe fits every limit. A rejected probe response is
// returned unchanged, which keeps transport and validation errors.
consolidate_execute :: proc(principal: rawptr, granted: bool, body: []byte, limits: gql.Limits, host: rawptr, apply: Consolidate_Apply, allocator := context.allocator) -> (gql.Response, bool) {
 if principal == nil || !granted || host == nil || apply == nil { return {}, false }
 storage: Consolidate_Schema_Storage
 if !consolidate_schema_init(&storage, consolidate_resolve) { return {}, false }
 execution := Consolidate_Execution{principal = principal, host = host, apply = apply, probe = true}
 server, mount_err := gql.mount(storage.schema, consolidate_authorize, rawptr(&execution), limits)
 if mount_err != .None { return {}, false }
 response, err := gql.execute_json(&server, principal, body, limits, allocator)
 if err != .None { return {}, false }
 if response.outcome != .Data || !execution.called { return response, true }
 gql.destroy_response(&response, allocator)
 execution.probe = false
 execution.authorized = 0
 execution.called = false
 response, err = gql.execute_json(&server, principal, body, limits, allocator)
 if err != .None { return {}, false }
 return response, true
}
