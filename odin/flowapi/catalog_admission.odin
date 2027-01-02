package flowapi

import "core:mem"
import gql "../../vendor/odin-graphql/graphql"

Catalog_Probe :: struct {
 principal: rawptr,
 action: Catalog_Action,
 grants: Catalog_Grants,
 called: bool,
}

@(private)
catalog_probe_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
 if host == nil || principal == nil || (cast(^Catalog_Probe)host).principal != principal { return .Deny }
 probe := cast(^Catalog_Probe)host
 for descriptor in CATALOG_FIELDS {
  if descriptor.name != field { continue }
  if (descriptor.kind == .Query && kind != .Query) || (descriptor.kind == .Mutation && kind != .Mutation) { return .Deny }
  if descriptor.grants == {} || descriptor.grants & probe.grants != descriptor.grants { return .Deny }
  return .Allow
 }
 return .Deny
}

@(private)
catalog_probe_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 if host == nil { return {}, .Failed }
 probe := cast(^Catalog_Probe)host
 if probe.called || catalog_probe_authorize(host, principal, kind, field, args) != .Allow { return {}, .Failed }
 for descriptor in CATALOG_FIELDS {
  if descriptor.name == field { probe.action = descriptor.action; probe.called = true; return gql.v_null(), .None }
 }
 return {}, .Failed
}

// principal must already have been authenticated by the caller. This probe never
// invokes a catalog operation; its response and request arena are discarded.
catalog_admit :: proc(principal: rawptr, grants: Catalog_Grants, body: []byte, bounds: Catalog_Projection_Bounds, limits: gql.Limits) -> (Catalog_Action, bool) {
 if principal == nil { return {}, false }
 probe := Catalog_Probe{principal = principal, grants = grants}
 storage: Catalog_Schema_Storage
 if !catalog_schema_init(&storage, grants, catalog_probe_resolve) { return {}, false }
 server, mount_err := gql.mount(storage.schema, catalog_probe_authorize, rawptr(&probe), limits)
 if mount_err != .None { return {}, false }
 response, err := gql.execute_single_json(&server, principal, body, limits)
 if err != .None { return {}, false }
 defer gql.destroy_response(&response, context.allocator)
 if response.outcome != .Data || !probe.called { return {}, false }
 if probe.action == .Import || probe.action == .Update || probe.action == .Restore || probe.action == .Delete {
  _, ok := catalog_mutation_capacity(probe.action, bounds, limits.response_bytes)
  if !ok { return {}, false }
 }
 // Activation has a fixed payload bound that is reserved before any effect.
 if (probe.action == .Activate || probe.action == .Deactivate) && limits.response_bytes < CATALOG_ACTIVATION_RESPONSE_BYTES { return {}, false }
 return probe.action, true
}

Catalog_Execution :: struct {
 principal: rawptr,
 grants: Catalog_Grants,
 action: Catalog_Action,
 called: bool,
 host: rawptr,
 resolve: gql.Resolve_Proc,
}

@(private)
catalog_execution_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 execution := cast(^Catalog_Execution)host
 if execution.called || catalog_execute_authorize(host, principal, kind, field, args) != .Allow { return {}, .Failed }
 execution.called = true
 return execution.resolve(execution.host, principal, kind, field, args, arena)
}

// Executes an admitted catalog operation through the host's typed resolver.
// The host serializes calls and keeps its principal, grants and bounds stable
// across admission and execution.
catalog_execute :: proc(principal: rawptr, grants: Catalog_Grants, body: []byte, bounds: Catalog_Projection_Bounds, limits: gql.Limits, host: rawptr, resolve: gql.Resolve_Proc, allocator := context.allocator) -> (gql.Response, bool) {
 if principal == nil || host == nil || resolve == nil { return {}, false }
 action, admitted := catalog_admit(principal, grants, body, bounds, limits)
 if !admitted { return {}, false }
 storage: Catalog_Schema_Storage
 if !catalog_schema_init(&storage, grants, catalog_execution_resolve) { return {}, false }
 // Authorization is supplied by the grant-filtered schema. The resolver host
 // is independent of the authenticated principal and cannot add fields.
 execution := Catalog_Execution{principal = principal, grants = grants, action = action, host = host, resolve = resolve}
 server, err := gql.mount(storage.schema, catalog_execute_authorize, rawptr(&execution), limits)
 if err != .None { return {}, false }
 response, exec_err := gql.execute_single_json(&server, principal, body, limits, allocator)
 if exec_err != .None { return {}, false }
 return response, true
}

@(private)
catalog_execute_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
 if host == nil || principal == nil { return .Deny }
 execution := cast(^Catalog_Execution)host
 if principal != execution.principal { return .Deny }
 for descriptor in CATALOG_FIELDS {
  if descriptor.action != execution.action || descriptor.name != field { continue }
  if (descriptor.kind == .Query && kind != .Query) || (descriptor.kind == .Mutation && kind != .Mutation) { return .Deny }
  if descriptor.grants == {} || descriptor.grants & execution.grants != descriptor.grants { return .Deny }
  return .Allow
 }
 return .Deny
}
