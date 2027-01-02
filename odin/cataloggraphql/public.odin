package cataloggraphql

// The public surface of the eight registry roots. It shares the type
// declarations of schema.odin, decodes into typed requests and projects typed
// results. The host owns storage, grants and admission.

import "core:fmt"
import "core:mem"
import "core:strings"
import gql "../../vendor/odin-graphql/graphql"
import pc "../publiccatalog"

TYPE_ACTIVATION :: "SetWorkflowActivationInput"
TYPE_CONSOLIDATE :: "ConsolidateWorkflowsInput"
TYPE_RETIRE_MODE :: "WorkflowRetireMode"

Public_Root :: enum u8 { Workflows, Workflow, Register, Update, Delete, Activate, Deactivate, Consolidate }

PUBLIC_NAMES := [Public_Root]string{
 .Workflows = "workflows", .Workflow = "workflow", .Register = "registerMutableWorkflow",
 .Update = "updateMutableWorkflow", .Delete = "deleteMutableWorkflow", .Activate = "activateWorkflow",
 .Deactivate = "deactivateWorkflow", .Consolidate = "consolidateWorkflows",
}

public_root :: proc(field: string) -> (Public_Root, bool) {
 for name, root in PUBLIC_NAMES { if name == field { return root, true } }
 return .Workflows, false
}

public_is_query :: proc(root: Public_Root) -> bool { return root == .Workflows || root == .Workflow }

// Keep at a stable address while the schema is mounted.
Public_Storage :: struct {
 base: Schema_Storage,
 activation: [3]gql.Input_Field,
 consolidate: [4]gql.Input_Field,
 modes: [2]string,
 types: [22]gql.Type_Def,
 type_count: int,
 args: [Public_Root][1]gql.Input_Field,
 roots: [Public_Root]gql.Root,
}

public_schema_init :: proc(s: ^Public_Storage, resolve: gql.Resolve_Proc) {
 s^ = {}
 schema_init(&s.base, resolve)
 for def in s.base.types {
  if def.name == TYPE_EXECUTION || def.name == TYPE_SESSION { continue }
  s.types[s.type_count] = def
  s.type_count += 1
 }
 s.activation = {
  {name = "target", type = gql.ty_nn(TYPE_TARGET)}, {name = "expectedDefinitionRevision", type = gql.ty("String")},
  {name = "expectedActivationState", type = gql.ty(TYPE_STATE)},
 }
 s.consolidate = {
  {name = "sources", type = gql.ty_nn_list_nn_items(TYPE_TARGET)}, {name = "replacement", type = gql.ty_nn(TYPE_BUNDLE)},
  {name = "retireMode", type = gql.ty_nn(TYPE_RETIRE_MODE)}, {name = "activateReplacement", type = gql.ty("Boolean")},
 }
 s.modes = {"DEACTIVATE", "DELETE"}
 added := [3]gql.Type_Def{
  {name = TYPE_ACTIVATION, kind = .Input_Object, inputs = s.activation[:]},
  {name = TYPE_CONSOLIDATE, kind = .Input_Object, inputs = s.consolidate[:]},
  {name = TYPE_RETIRE_MODE, kind = .Enum, values = s.modes[:]},
 }
 for def in added {
  s.types[s.type_count] = def
  s.type_count += 1
 }
 for root in Public_Root {
  argument, type_name, result := "input", "", TYPE_MUTATION_PAYLOAD
  required := true
  switch root {
  case .Workflows: argument, type_name, result, required = "filter", TYPE_FILTER, TYPE_LIST_PAYLOAD, false
  case .Workflow: argument, type_name, result = "target", TYPE_TARGET, TYPE_QUERY_PAYLOAD
  case .Register: type_name = TYPE_REGISTER
  case .Update: type_name = TYPE_UPDATE
  case .Delete: type_name = TYPE_DELETE
  case .Activate, .Deactivate: type_name = TYPE_ACTIVATION
  case .Consolidate: type_name = TYPE_CONSOLIDATE
  }
  s.args[root][0] = {name = argument, type = gql.ty_nn(type_name) if required else gql.ty(type_name)}
  s.roots[root] = {name = PUBLIC_NAMES[root], args = s.args[root][:], result = gql.ty_nn(result), resolve = resolve}
 }
}

public_type :: proc(s: ^Public_Storage, name: string) -> gql.Type_Def {
 for def in s.types[:s.type_count] { if def.name == name { return def } }
 return {}
}

Public_Target :: struct {
 workflow_id, origin_id: string,
 scope: pc.Scope,
 has_origin: bool,
}

// Strings and values borrow the request arguments.
Public_Request :: struct {
 root: Public_Root,
 filter: pc.Filter,
 target: Public_Target,
 definition: gql.Value,
 has_definition, has_bundle: bool,
 bundle_kind: pc.Bundle_Kind,
 bundle_value, revision: string,
 has_revision, overwrite: bool,
 active, has_active: bool, // register
 expected_active, has_expected_active: bool,
 sources: []Public_Target,
 mode: pc.Retire_Mode,
 activate: bool,
}

@(private)
public_target :: proc(value: gql.Value) -> (Public_Target, Code) {
 id, has_id := member(value, "workflowId")
 if !has_id { return {}, .Invalid_Workflow }
 target := Public_Target{workflow_id = id.s}
 if scope, ok := member(value, "scope"); ok {
  switch scope.s {
  case "PROJECT": target.scope = .Project
  case SCOPE_USER: target.scope = .User
  }
 }
 if origin, ok := member(value, "originId"); ok { target.origin_id, target.has_origin = origin.s, true }
 return target, .None
}

@(private)
public_filter :: proc(args: gql.Value) -> (result: pc.Filter, code: Code) {
 filter, present := member(args, "filter")
 if !present { return }
 if value, ok := member(filter, "scope"); ok {
  switch value.s {
  case "PROJECT": result.scope = .Project
  case SCOPE_USER: result.scope = .User
  }
 }
 if value, ok := member(filter, "sourceKind"); ok { result.source_kind, result.has_source_kind = .Workflow if value.s == SOURCE_WORKFLOW else .Package, true }
 if value, ok := member(filter, "provenance"); ok { result.provenance, result.has_provenance = .Mutable if value.s == PROVENANCE_MUTABLE else .Immutable, true }
 if value, ok := member(filter, "mutable"); ok { result.mutable, result.has_mutable = value.b, true }
 if value, ok := member(filter, "activationState"); ok { result.active, result.has_active = value.s == STATE_ACTIVE, true }
 if value, ok := member(filter, "query"); ok { result.query, result.has_query = value.s, true }
 if value, ok := member(filter, "description"); ok { result.description, result.has_description = value.s, true }
 if (result.has_query && len(strings.trim_space(result.query)) == 0) || (result.has_description && len(strings.trim_space(result.description)) == 0) {
  return {}, .Invalid_Filter
 }
 return
}

@(private)
public_bundle :: proc(value: gql.Value, request: ^Public_Request) {
 kind, _ := gql.value_get(value, "kind")
 text, _ := gql.value_get(value, "value")
 request.has_bundle = true
 request.bundle_kind = .Local_Path if kind.s == "LOCAL_PATH" else .Managed_Reference
 request.bundle_value = text.s
}

public_decode :: proc(root: Public_Root, args: gql.Value, arena: mem.Allocator) -> (request: Public_Request, code: Code) {
 request.root = root
 request.activate = true
 if root == .Workflows {
  request.filter, code = public_filter(args)
  return
 }
 if root == .Workflow {
  value, _ := gql.value_get(args, "target")
  request.target, code = public_target(value)
  return
 }
 input, _ := gql.value_get(args, "input")
 if value, ok := member(input, "expectedDefinitionRevision"); ok { request.revision, request.has_revision = value.s, true }
 if value, ok := member(input, "target"); ok {
  request.target, code = public_target(value)
  if code != .None { return }
 }
 if value, ok := member(input, "definition"); ok { request.definition, request.has_definition = value, true }
 if value, ok := member(input, "bundle"); ok { public_bundle(value, &request) }
 #partial switch root {
 case .Register, .Update:
  if request.has_definition == request.has_bundle { return request, .Invalid_Workflow }
  if root == .Update && request.has_bundle && request.has_revision { return request, .Invalid_Workflow }
  if value, ok := member(input, "overwrite"); ok { request.overwrite = value.b }
  if value, ok := member(input, "activationState"); ok { request.active, request.has_active = value.s == STATE_ACTIVE, true }
 case .Activate, .Deactivate:
  if value, ok := member(input, "expectedActivationState"); ok { request.expected_active, request.has_expected_active = value.s == STATE_ACTIVE, true }
 case .Consolidate:
  replacement, _ := gql.value_get(input, "replacement")
  public_bundle(replacement, &request)
  mode, _ := gql.value_get(input, "retireMode")
  if mode.s != "DEACTIVATE" && mode.s != "DELETE" { return request, .Invalid_Retire_Mode }
  request.mode = .Delete if mode.s == "DELETE" else .Deactivate
  if value, ok := member(input, "activateReplacement"); ok { request.activate = value.b }
  sources, _ := gql.value_get(input, "sources")
  if sources.kind != .List || len(sources.items) > pc.SOURCES_CEILING { return request, .Invalid_Workflow }
  targets, err := make([]Public_Target, len(sources.items), arena)
  if err != nil { return request, .Registry_Io_Failure }
  for item, i in sources.items {
   targets[i], code = public_target(item)
   if code != .None { return }
  }
  request.sources = targets
 }
 return
}

// definition is already projected. It is null unless has_definition.
Public_Entry :: struct {
 facts: pc.Facts,
 revision: string,
 definition: gql.Value,
 has_definition: bool,
}

// entry is the mutated or inspected workflow. entries are the listed or the
// retired workflows.
Public_Result :: struct {
 code: Code,
 entry: Public_Entry,
 has_entry, overwritten: bool,
 entries: []Public_Entry,
}

public_entry_value :: proc(entry: Public_Entry, arena: mem.Allocator) -> (gql.Value, bool) {
 facts := entry.facts
 diagnostics, ok := list_of(arena)
 if !ok { return {}, false }
 return object(arena,
  {"originId", gql.v_str(facts.origin_id)},
  {"workflowId", gql.v_str(facts.workflow_id)},
  {"name", gql.v_str(facts.workflow_id)},
  {"description", gql.v_str(facts.description) if facts.has_description else gql.v_null()},
  {"scope", gql.v_enum("PROJECT" if facts.partition == .Project else SCOPE_USER)},
  {"sourceKind", gql.v_enum(SOURCE_WORKFLOW if facts.source_kind == .Workflow else "PACKAGE")},
  {"provenance", gql.v_enum(PROVENANCE_MUTABLE if facts.provenance == .Mutable else "IMMUTABLE")},
  {"mutable", gql.v_bool(facts.mutable)},
  {"activationState", gql.v_enum(STATE_ACTIVE if facts.active else STATE_DEACTIVATED)},
  {"valid", gql.v_bool(true)},
  {"packageName", gql.v_null()},
  {"packageVersion", gql.v_null()},
  {"definition", entry.definition if entry.has_definition else gql.v_null()},
  {"definitionRevision", gql.v_str(entry.revision) if len(entry.revision) != 0 else gql.v_null()},
  {"diagnostics", diagnostics},
 )
}

public_payload :: proc(root: Public_Root, result: Public_Result, arena: mem.Allocator) -> (gql.Value, bool) {
 accepted := result.code == .None
 count := len(result.entries) if accepted else 0
 items, err := make([]gql.Value, count, arena)
 if err != nil { return {}, false }
 for i in 0..<count {
  value, ok := public_entry_value(result.entries[i], arena)
  if !ok { return {}, false }
  items[i] = value
 }
 workflow := gql.v_null()
 if accepted && result.has_entry {
  value, ok := public_entry_value(result.entry, arena)
  if !ok { return {}, false }
  workflow = value
 }
 if root == .Workflows { return list_payload(items, result.code, arena) }
 if root == .Workflow { return query_payload(workflow, result.code, arena) }
 errors, ok := error_list(result.code, arena)
 if !ok { return {}, false }
 return object(arena,
  {"accepted", gql.v_bool(accepted)}, {"overwritten", gql.v_bool(accepted && result.overwritten)},
  {"workflow", workflow}, {"retiredWorkflows", gql.v_list(items)}, {"errors", errors})
}

// The largest successful mutation reply, built without any read or write.
public_probe :: proc(root: Public_Root, args: gql.Value, with_source: bool, arena: mem.Allocator) -> (gql.Value, bool) {
 entry := Public_Entry{
  facts = {
   workflow_id = strings.repeat("a", PROBE_ID_BYTES, arena),
   origin_id = strings.repeat("a", PROBE_ORIGIN_BYTES, arena),
  },
  revision = strings.repeat("a", PROBE_REVISION_BYTES, arena),
 }
 result := Public_Result{entry = entry, has_entry = root != .Delete}
 if root == .Consolidate {
  retired, err := make([]Public_Entry, pc.SOURCES_CEILING, arena)
  if err != nil { return {}, false }
  for &item in retired { item = entry }
  result.entries = retired
 }
 if with_source && result.has_entry {
  input, _ := gql.value_get(args, "input")
  definition, given := member(input, "definition")
  if !given {
   fields, err := make([]gql.Field_Value, 1, arena)
   if err != nil { return {}, false }
   fields[0] = {PROBE_MEMBER, gql.v_str(strings.repeat("a", DEFINITION_MAX_BYTES, arena))}
   definition = gql.v_obj(fields)
  }
  result.entry.definition, result.entry.has_definition = definition, true
 }
 return public_payload(root, result, arena)
}

// Members of a local definition that carry authored text.
@(private)
withheld :: proc(name: string) -> bool {
 return name == "text" || name == "value" || name == "equals"
}

@(private)
protect_value :: proc(value: gql.Value, ctx: pc.Retain_Context, pointer: string, arena: mem.Allocator) -> (gql.Value, bool) {
 #partial switch value.kind {
 case .Object:
  fields, err := make([]gql.Field_Value, len(value.fields), arena)
  if err != nil { return {}, false }
  for field, i in value.fields {
   at := fmt.aprintf("%s/%s", pointer, field.name, allocator = arena)
   if withheld(field.name) && field.value.kind == .String {
    handle, ok := pc.retain_handle(ctx, at, field.value.s, arena)
    if !ok { return {}, false }
    inner, ie := make([]gql.Field_Value, 1, arena)
    if ie != nil { return {}, false }
    inner[0] = {pc.RETAIN_MEMBER, gql.v_str(handle)}
    fields[i] = {field.name, gql.v_obj(inner)}
    continue
   }
   child, ok := protect_value(field.value, ctx, at, arena)
   if !ok { return {}, false }
   fields[i] = {field.name, child}
  }
  return gql.v_obj(fields), true
 case .List:
  items, err := make([]gql.Value, len(value.items), arena)
  if err != nil { return {}, false }
  for item, i in value.items {
   child, ok := protect_value(item, ctx, fmt.aprintf("%s/%d", pointer, i, allocator = arena), arena)
   if !ok { return {}, false }
   items[i] = child
  }
  return gql.v_list(items), true
 }
 return value, true
}

// A stored document with every authored text replaced by a handle.
protect_definition :: proc(bytes: []u8, ctx: pc.Retain_Context, arena: mem.Allocator) -> (gql.Value, bool) {
 value, ok := decode_definition(bytes, arena)
 if !ok { return {}, false }
 return protect_value(value, ctx, "", arena)
}

// Replace every handle of a submission with the stored text at its position.
// stored is the live document, or null when none may be borrowed.
expand_definition :: proc(submitted, stored: gql.Value, ctx: pc.Retain_Context, pointer: string, arena: mem.Allocator) -> (gql.Value, Code) {
 #partial switch submitted.kind {
 case .Object:
  for field in submitted.fields {
   if field.name != pc.RETAIN_MEMBER && field.name != pc.LEGACY_RETAIN_MEMBER { continue }
   if len(submitted.fields) != 1 || field.value.kind != .String || stored.kind != .String || !pc.retain_verify(ctx, pointer, stored.s, field.value.s) {
    return {}, .Invalid_Workflow
   }
   return stored, .None
  }
  fields, err := make([]gql.Field_Value, len(submitted.fields), arena)
  if err != nil { return {}, .Registry_Io_Failure }
  for field, i in submitted.fields {
   previous, _ := gql.value_get(stored, field.name)
   child, code := expand_definition(field.value, previous, ctx, fmt.aprintf("%s/%s", pointer, field.name, allocator = arena), arena)
   if code != .None { return {}, code }
   fields[i] = {field.name, child}
  }
  return gql.v_obj(fields), .None
 case .List:
  items, err := make([]gql.Value, len(submitted.items), arena)
  if err != nil { return {}, .Registry_Io_Failure }
  for item, i in submitted.items {
   previous: gql.Value
   if stored.kind == .List && i < len(stored.items) { previous = stored.items[i] }
   child, code := expand_definition(item, previous, ctx, fmt.aprintf("%s/%d", pointer, i, allocator = arena), arena)
   if code != .None { return {}, code }
   items[i] = child
  }
  return gql.v_list(items), .None
 }
 return submitted, .None
}
