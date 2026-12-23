package cataloggraphql

// Admission and dispatch. One request runs the same validated operation in
// this order with no effect before the last step:
//   1. route: does the document plan against this schema,
//   2. two equal size projections that differ only in protected values, which
//      finds protected selections, checks authority and bounds the response,
//   3. the one real dispatch.

import "core:mem"
import "core:strings"
import gql "../../vendor/odin-graphql/graphql"
import pc "../publiccatalog"

@(private) PROBE_MEMBER :: "$probe"
// Longest values a committed entry can carry: a 128 byte ID, its origin and its
// revision token with a 19 digit generation.
@(private) PROBE_ID_BYTES :: 128
@(private) PROBE_ORIGIN_BYTES :: 32 + 1 + PROBE_ID_BYTES
@(private) PROBE_REVISION_BYTES :: PROBE_ORIGIN_BYTES + 1 + 19

@(private)
Phase :: enum u8 { Route, Probe, Real }

@(private)
Execution :: struct {
 host: ^Host,
 principal: rawptr,
 grants: Grants,
 phase: Phase,
 marker: string,
 with_definition: bool,
 planned: bool,
 mutation_roots, mutation_calls: int,
 storage_failed: bool,
}

@(private)
find_descriptor :: proc(field: string, kind: gql.Op_Kind) -> (Descriptor, bool) {
 for descriptor in DESCRIPTORS {
  if descriptor.name == field && descriptor.kind == kind { return descriptor, true }
 }
 return {}, false
}

@(private)
authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
 execution := cast(^Execution)host
 if execution == nil || principal == nil || principal != execution.principal { return .Deny }
 descriptor, found := find_descriptor(field, kind)
 if !found { return .Deny }
 if execution.phase == .Route {
  execution.planned = true
  return .Deny
 }
 if descriptor.grants & execution.grants != descriptor.grants { return .Deny }
 if kind == .Mutation {
  // Every planned root is authorized before any resolver, so a second
  // mutation root rejects the whole document without an effect.
  if execution.mutation_roots != 0 { return .Deny }
  execution.mutation_roots += 1
 }
 return .Allow
}

@(private)
object :: proc(arena: mem.Allocator, fields: ..gql.Field_Value) -> (gql.Value, bool) {
 out, err := make([]gql.Field_Value, len(fields), arena)
 if err != nil { return {}, false }
 copy(out, fields)
 return gql.v_obj(out), true
}

@(private)
list_of :: proc(arena: mem.Allocator, values: ..gql.Value) -> (gql.Value, bool) {
 out, err := make([]gql.Value, len(values), arena)
 if err != nil { return {}, false }
 copy(out, values)
 return gql.v_list(out), true
}

@(private)
error_list :: proc(code: Code, arena: mem.Allocator) -> (gql.Value, bool) {
 if code == .None { return list_of(arena) }
 text := CODE_TEXT[code]
 if len(text.name) == 0 { return {}, false }
 item, ok := object(arena, {"code", gql.v_enum(text.name)}, {"message", gql.v_str(text.message)}, {"workflowId", gql.v_null()}, {"originId", gql.v_null()})
 if !ok { return {}, false }
 return list_of(arena, item)
}

@(private)
entry_value :: proc(entry: Entry, definition: gql.Value, arena: mem.Allocator) -> (gql.Value, bool) {
 revision := gql.v_str(entry.revision) if len(entry.revision) != 0 else gql.v_null()
 diagnostics, ok := list_of(arena)
 if !ok { return {}, false }
 return object(arena,
  {"originId", gql.v_str(entry.origin_id)},
  {"workflowId", gql.v_str(entry.workflow_id)},
  {"name", gql.v_str(entry.workflow_id)},
  {"description", gql.v_null()},
  {"scope", gql.v_enum(SCOPE_USER)},
  {"sourceKind", gql.v_enum(SOURCE_WORKFLOW)},
  {"provenance", gql.v_enum(PROVENANCE_MUTABLE)},
  {"mutable", gql.v_bool(true)},
  {"activationState", gql.v_enum(STATE_ACTIVE if entry.active else STATE_DEACTIVATED)},
  {"valid", gql.v_bool(true)},
  {"packageName", gql.v_null()},
  {"packageVersion", gql.v_null()},
  {"definition", definition},
  {"definitionRevision", revision},
  {"diagnostics", diagnostics},
 )
}

@(private)
loaded_entry :: proc(entry: Entry, arena: mem.Allocator) -> (gql.Value, bool) {
 definition := gql.v_null()
 if entry.definition != nil {
  ok: bool
  definition, ok = decode_definition(entry.definition, arena)
  if !ok { return {}, false }
 }
 return entry_value(entry, definition, arena)
}

@(private)
list_payload :: proc(entries: []gql.Value, code: Code, arena: mem.Allocator) -> (gql.Value, bool) {
 errors, ok := error_list(code, arena)
 if !ok { return {}, false }
 return object(arena, {"workflows", gql.v_list(entries)}, {"errors", errors})
}

@(private)
query_payload :: proc(workflow: gql.Value, code: Code, arena: mem.Allocator) -> (gql.Value, bool) {
 errors, ok := error_list(code, arena)
 if !ok { return {}, false }
 return object(arena, {"workflow", workflow}, {"errors", errors})
}

@(private)
mutation_payload :: proc(workflow: gql.Value, code: Code, arena: mem.Allocator) -> (gql.Value, bool) {
 errors, ok := error_list(code, arena)
 if !ok { return {}, false }
 retired, rok := list_of(arena)
 if !rok { return {}, false }
 return object(arena, {"accepted", gql.v_bool(code == .None)}, {"overwritten", gql.v_bool(false)}, {"workflow", workflow}, {"retiredWorkflows", retired}, {"errors", errors})
}

@(private)
execution_payload :: proc(id: string, arena: mem.Allocator) -> (gql.Value, bool) {
 session, ok := object(arena, {"sessionId", gql.v_str(id)})
 if !ok { return {}, false }
 return object(arena, {"session", session})
}

@(private)
probe_text :: proc(marker: string, length: int, arena: mem.Allocator) -> string {
 return strings.repeat(marker, length, arena)
}

// The largest successful shape of each root, with protected values taken from
// the marker. A definition mutation projects the submitted document, so the
// projection also bounds the real response before any write.
@(private)
probe_value :: proc(execution: ^Execution, operation: Operation, args: gql.Value, arena: mem.Allocator) -> (gql.Value, bool) {
 entry := Entry{
  workflow_id = probe_text("a", PROBE_ID_BYTES, arena),
  origin_id = probe_text("a", PROBE_ORIGIN_BYTES, arena),
  revision = probe_text("a", PROBE_REVISION_BYTES, arena),
 }
 submitted: []gql.Field_Value
 if operation == .Register || operation == .Update {
  input, _ := gql.value_get(args, "input")
  definition, _ := gql.value_get(input, "definition")
  if definition.kind == .Object { submitted = definition.fields }
 }
 fields, err := make([]gql.Field_Value, len(submitted) + 1, arena)
 if err != nil { return {}, false }
 copy(fields, submitted)
 fields[len(submitted)] = {PROBE_MEMBER, gql.v_str(execution.marker)}
 switch operation {
 case .Workflows:
  // List entries never carry a definition or revision.
  entry.revision = ""
  item, ok := entry_value(entry, gql.v_null(), arena)
  if !ok { return {}, false }
  items, ie := make([]gql.Value, 1, arena)
  if ie != nil { return {}, false }
  items[0] = item
  return list_payload(items, .None, arena)
 case .Workflow, .Register, .Update:
  value, ok := entry_value(entry, gql.v_obj(fields), arena)
  if !ok { return {}, false }
  if operation == .Workflow { return query_payload(value, .None, arena) }
  return mutation_payload(value, .None, arena)
 case .Delete: return mutation_payload(gql.v_null(), .None, arena)
 case .Execution: return execution_payload(probe_text("9", 20, arena), arena)
 }
 return {}, false
}

// Absent and null are the same omission.
@(private)
member :: proc(value: gql.Value, name: string) -> (gql.Value, bool) {
 found, ok := gql.value_get(value, name)
 return found, ok && found.kind != .Null && found.kind != .Absent
}

@(private)
decode_filter :: proc(args: gql.Value) -> (Filter, Code) {
 result: Filter
 filter, present := member(args, "filter")
 if !present { return result, .None }
 if value, ok := member(filter, "scope"); ok && value.s != SCOPE_USER { return {}, .Invalid_Filter }
 if value, ok := member(filter, "sourceKind"); ok && value.s != SOURCE_WORKFLOW { return {}, .Invalid_Filter }
 if value, ok := member(filter, "provenance"); ok && value.s != PROVENANCE_MUTABLE { return {}, .Invalid_Filter }
 if value, ok := member(filter, "mutable"); ok && !value.b { return {}, .Invalid_Filter }
 if value, ok := member(filter, "query"); ok { result.query, result.has_query = value.s, true }
 if value, ok := member(filter, "description"); ok { result.description, result.has_description = value.s, true }
 if value, ok := member(filter, "activationState"); ok { result.active, result.has_active = value.s == STATE_ACTIVE, true }
 return result, .None
}

// Local entries are mutable user workflows without a description, so a
// description search matches none.
filter_matches :: proc(filter: Filter, entry: Entry, arena: mem.Allocator) -> bool {
 facts := pc.Facts{workflow_id = entry.workflow_id, origin_id = entry.origin_id, partition = .User, mutable = true, active = entry.active}
 return pc.filter_matches({
  query = filter.query, has_query = filter.has_query,
  description = filter.description, has_description = filter.has_description,
  active = filter.active, has_active = filter.has_active,
 }, facts, arena)
}

// Web detail, update and delete need the explicit user scope and exact origin.
@(private)
decode_target :: proc(value: gql.Value) -> (Target, Code) {
 id, has_id := member(value, "workflowId")
 scope, has_scope := member(value, "scope")
 origin, has_origin := member(value, "originId")
 if !has_id || !has_scope || !has_origin || scope.s != SCOPE_USER || len(strings.trim_space(origin.s)) == 0 { return {}, .Invalid_Workflow }
 return {workflow_id = id.s, origin_id = origin.s}, .None
}

// The canonical bytes and the identity the document itself declares.
@(private)
decode_document :: proc(value: gql.Value, arena: mem.Allocator) -> (bytes: []u8, id: string, code: Code) {
 encoded, ok := encode_definition(value, arena)
 if !ok { return nil, "", .Invalid_Workflow }
 declared, found := member(value, ID_MEMBER)
 if !found || declared.kind != .String { return nil, "", .Invalid_Workflow }
 return encoded, declared.s, .None
}

@(private)
decode_register :: proc(args: gql.Value, arena: mem.Allocator) -> (Register_Request, Code) {
 input, _ := gql.value_get(args, "input")
 definition, has_definition := member(input, "definition")
 _, has_bundle := member(input, "bundle")
 if has_definition == has_bundle { return {}, .Invalid_Workflow }
 // No trusted bundle resolver is mounted. A client path is never opened.
 if has_bundle { return {}, .Unsupported_Bundle_Reference }
 if overwrite, ok := member(input, "overwrite"); ok && overwrite.b { return {}, .Invalid_Workflow }
 bytes, id, code := decode_document(definition, arena)
 if code != .None { return {}, code }
 state, has_state := member(input, "activationState")
 return {workflow_id = id, definition = bytes, active = !has_state || state.s == STATE_ACTIVE}, .None
}

@(private)
decode_update :: proc(args: gql.Value, arena: mem.Allocator) -> (Update_Request, Code) {
 input, _ := gql.value_get(args, "input")
 target_value, _ := gql.value_get(input, "target")
 target, target_code := decode_target(target_value)
 if target_code != .None { return {}, target_code }
 definition, has_definition := member(input, "definition")
 _, has_bundle := member(input, "bundle")
 revision, has_revision := member(input, "expectedDefinitionRevision")
 if has_definition == has_bundle { return {}, .Invalid_Workflow }
 if has_bundle { return {}, .Invalid_Workflow if has_revision else .Unsupported_Bundle_Reference }
 if !has_revision || len(strings.trim_space(revision.s)) == 0 { return {}, .Invalid_Workflow }
 bytes, id, code := decode_document(definition, arena)
 if code != .None { return {}, code }
 if id != target.workflow_id { return {}, .Invalid_Workflow }
 return {target = target, revision = revision.s, workflow_id = id, definition = bytes}, .None
}

@(private)
decode_delete :: proc(args: gql.Value) -> (Delete_Request, Code) {
 input, _ := gql.value_get(args, "input")
 target_value, _ := gql.value_get(input, "target")
 target, code := decode_target(target_value)
 if code != .None { return {}, code }
 revision, has_revision := member(input, "expectedDefinitionRevision")
 if !has_revision || len(strings.trim_space(revision.s)) == 0 { return {}, .Invalid_Workflow }
 return {target = target, revision = revision.s}, .None
}

@(private)
real_value :: proc(execution: ^Execution, operation: Operation, args: gql.Value, arena: mem.Allocator) -> (gql.Value, bool) {
 host := execution.host
 switch operation {
 case .Workflows:
  filter, code := decode_filter(args)
  entries: []Entry
  if code == .None { entries, code = host.list(host.data, arena) }
  items, err := make([dynamic]gql.Value, arena)
  if err != nil { return {}, false }
  if code == .None {
   for entry in entries {
    if !filter_matches(filter, entry, arena) { continue }
    item, ok := entry_value(entry, gql.v_null(), arena)
    if !ok { return {}, false }
    if _, ae := append(&items, item); ae != nil { return {}, false }
   }
  }
  if code == .Uncertain { return {}, false }
  return list_payload(items[:], code, arena)
 case .Workflow:
  input, _ := gql.value_get(args, "target")
  target, code := decode_target(input)
  entry: Entry
  if code == .None { entry, code = host.detail(host.data, target, execution.with_definition, arena) }
  if code == .Uncertain { return {}, false }
  if code != .None { return query_payload(gql.v_null(), code, arena) }
  value, ok := loaded_entry(entry, arena)
  if !ok { return {}, false }
  return query_payload(value, .None, arena)
 case .Register, .Update:
  entry: Entry
  code: Code
  if operation == .Register {
   request: Register_Request
   request, code = decode_register(args, arena)
   if code == .None { entry, code = host.register(host.data, request, execution.with_definition, arena) }
  } else {
   request: Update_Request
   request, code = decode_update(args, arena)
   if code == .None { entry, code = host.update(host.data, request, execution.with_definition, arena) }
  }
  if code == .Uncertain { return {}, false }
  if code != .None { return mutation_payload(gql.v_null(), code, arena) }
  value, ok := loaded_entry(entry, arena)
  if !ok { return {}, false }
  return mutation_payload(value, .None, arena)
 case .Delete:
  request, code := decode_delete(args)
  if code == .None { code = host.delete(host.data, request, arena) }
  if code == .Uncertain { return {}, false }
  return mutation_payload(gql.v_null(), code, arena)
 case .Execution:
  id, _ := gql.value_get(args, "workflowExecutionId")
  found, outcome := host.execution(host.data, id.s, arena)
  switch outcome {
  case .Confirmed: return execution_payload(found, arena)
  case .Missing: return gql.v_null(), true
  case .Failed:
   execution.storage_failed = true
   return {}, false
  }
 }
 return {}, false
}

@(private)
resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 execution := cast(^Execution)host
 if execution == nil || principal == nil || principal != execution.principal || execution.phase == .Route { return {}, .Failed }
 descriptor, found := find_descriptor(field, kind)
 if !found || descriptor.grants & execution.grants != descriptor.grants { return {}, .Failed }
 if kind == .Mutation {
  if execution.mutation_calls != 0 { return {}, .Failed }
  execution.mutation_calls += 1
 }
 value: gql.Value
 ok: bool
 if execution.phase == .Probe { value, ok = probe_value(execution, descriptor.operation, args, arena) } else { value, ok = real_value(execution, descriptor.operation, args, arena) }
 if !ok { return {}, .Failed }
 return value, .None
}

@(private)
run :: proc(server: ^gql.Server, execution: ^Execution, phase: Phase, marker: string, body: []u8, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 execution.phase, execution.marker = phase, marker
 execution.mutation_roots, execution.mutation_calls = 0, 0
 return gql.execute_json(server, execution.principal, body, limits, allocator)
}

// principal is already authenticated. handled is false when the document does
// not plan against these roots, and then nothing was authorized or resolved.
// A handled response belongs to the caller.
execute :: proc(host: ^Host, principal: rawptr, grants: Grants, body: []u8, limits: gql.Limits, allocator := context.allocator) -> (response: gql.Response, handled: bool) {
 if host == nil || principal == nil { return {}, false }
 if host.list == nil || host.detail == nil || host.register == nil || host.update == nil || host.delete == nil || host.execution == nil { return {}, false }
 storage: Schema_Storage
 schema_init(&storage, resolve)
 execution := Execution{host = host, principal = principal, grants = grants}
 server, mount_error := gql.mount(storage.schema, authorize, rawptr(&execution), limits)
 if mount_error != .None { return {}, false }

 routed, route_error := run(&server, &execution, .Route, "", body, limits, allocator)
 if route_error == .None { gql.destroy_response(&routed, allocator) }
 if !execution.planned { return {}, false }

 first, first_error := run(&server, &execution, .Probe, "a", body, limits, allocator)
 if first_error != .None { return gql.error_response(.Internal, allocator = allocator), true }
 if first.outcome != .Data { return first, true }
 second, second_error := run(&server, &execution, .Probe, "b", body, limits, allocator)
 if second_error != .None {
  gql.destroy_response(&first, allocator)
  return gql.error_response(.Internal, allocator = allocator), true
 }
 protected := string(first.body) != string(second.body)
 complete := second.outcome == .Data
 gql.destroy_response(&first, allocator)
 gql.destroy_response(&second, allocator)
 if !complete { return gql.error_response(.Internal, allocator = allocator), true }
 if protected && grants & PROTECTED_GRANTS != PROTECTED_GRANTS { return gql.error_response(.Forbidden, allocator = allocator), true }

 execution.with_definition = protected
 result, result_error := run(&server, &execution, .Real, "", body, limits, allocator)
 // A failure here may follow a publication. It is never reported as a
 // domain rejection or a scope refusal.
 if result_error != .None { return gql.error_response(.Internal, allocator = allocator), true }
 if execution.storage_failed {
  replacement, err := make([]u8, len(EXECUTION_FAILURE_BODY), allocator)
  if err != nil { return result, true }
  copy(replacement, EXECUTION_FAILURE_BODY)
  gql.destroy_response(&result, allocator)
  return {body = replacement, outcome = .Failed, code = .Resolver}, true
 }
 return result, true
}
