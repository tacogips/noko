package main

import catalog "../../catalog"
import flowapi "../../flowapi"
import ph "../../planhost"
import "core:mem"
import "core:fmt"
import gql "../../../vendor/odin-graphql/graphql"

// The root, caller, and caller principal are borrowed and must outlive the host.
// The owner of the root remains responsible for catalog_close_root.
Catalog_Server :: struct {
 root: ^catalog.Verified_Root,
 caller: ^catalog.Caller,
 grants: flowapi.Catalog_Grants,
 // Operator ceiling for request dependency permissions. Borrowed from the
 // serve options. Empty means no request may assert a permission. The
 // GraphQL stage checks each request subset with planhost.within_ceiling.
 ceiling: []string,
 // Operator selected private run store for workflowExecution. Empty means no
 // run permission. Borrowed from argv.
 run_store: string,
 // Set after a commit with an unknown outcome. Further registry mutations are
 // refused until a restart reopens the store.
 uncertain: bool,
}

// command is selected by the local host, never taken from a request body.
catalog_server_grants :: proc(command: string, caller: ^catalog.Caller) -> flowapi.Catalog_Grants {
 if caller == nil || len(caller.principal) == 0 { return {} }
 // Activation verbs are independent rights outside the catalog verb table.
 if command == "activate" {
  if !caller.activate { return {} }
  return {.Activate}
 }
 if command == "deactivate" {
  if !caller.deactivate { return {} }
  return {.Deactivate}
 }
 for descriptor in catalog.cli_descriptors {
  if descriptor.name != command { continue }
  allowed := false
  #partial switch descriptor.grant {
  case .Read: allowed = caller.read
  case .Source: allowed = caller.read && caller.source
  case .Author: allowed = caller.author
  case .Delete: allowed = caller.delete
  }
  if !allowed { return {} }
  #partial switch descriptor.grant {
  case .Read: return {.Read}
  case .Source: return {.Source}
  case .Author: return {.Author}
  case .Delete: return {.Delete}
  }
  return {}
 }
 return {}
}

catalog_server_init :: proc(server: ^Catalog_Server, root: ^catalog.Verified_Root, caller: ^catalog.Caller, command: string) -> bool {
 if server == nil { return false }
 server^ = {}
 if root == nil || caller == nil { return false }
 grants := catalog_server_grants(command, caller)
 if grants == {} { return false }
 server^ = {root = root, caller = caller, grants = grants}
 return true
}

catalog_server_destroy :: proc(server: ^Catalog_Server) {
 if server != nil { server^ = {} }
}

// The returned query borrows strings from args; args must outlive its use.
Catalog_Query_Field :: enum { Limit, Id, Cursor, Request }
Catalog_Detail_Field :: enum { Id, Snapshot, Left, Right }
Catalog_Mutation_Field :: enum { Request, Reason, Id, Expected, Target, Bytes, Items }

catalog_server_query :: proc(action: flowapi.Catalog_Action, args: gql.Value) -> (catalog.Query, bool) {
 if args.kind != .Object { return {}, false }
 q := catalog.Query{limit = CATALOG_DEFAULT_PAGE_LIMIT}
 #partial switch action {
 case .List: q.kind = .List
 case .Versions: q.kind = .Versions
 case .Receipt: q.kind = .Lookup
 case: return {}, false
 }
 seen: bit_set[Catalog_Query_Field]
 for field in args.fields {
  switch field.name {
  case "limit":
   if action == .Receipt || .Limit in seen || field.value.kind != .Int || field.value.i < 1 || field.value.i > i64(catalog.default_limits().max_page) { return {}, false }
   seen += {.Limit}; q.limit = int(field.value.i)
  case "id":
   if action != .Versions || .Id in seen || field.value.kind != .String || !catalog.valid_id(field.value.s) { return {}, false }
   seen += {.Id}; q.id = field.value.s
  case "after", "beforeSnapshot":
   if .Cursor in seen || field.value.kind != .String || (field.name == "after" && action != .List) || (field.name == "beforeSnapshot" && action != .Versions) { return {}, false }
   snap, ok := catalog.cli_snapshot(field.value.s); if !ok { return {}, false }
   seen += {.Cursor}; q.cursor.authority = snap.authority; q.cursor.id_len = len(snap.id); copy(q.cursor.id[:], snap.id)
   if action == .List { q.cursor.commit = snap.sequence } else { q.cursor.sequence = snap.sequence }
  case "request":
   if action != .Receipt || .Request in seen || field.value.kind != .String { return {}, false }
   request, ok := catalog_decode_request_id(field.value.s); if !ok { return {}, false }
   seen += {.Request}; q.request = request
  case: return {}, false
  }
 }
 if action == .Versions && (.Id not_in seen || (.Cursor in seen && string(q.cursor.id[:q.cursor.id_len]) != q.id)) { return {}, false }
 if action == .Receipt && .Request not_in seen { return {}, false }
 return q, true
}

// Decoded storage belongs to the caller and must be released with catalog_bridge_release.
catalog_server_source :: proc(value: gql.Value, allocator: mem.Allocator) -> (Catalog_Source, bool) {
 if value.kind != .String { return {}, false }
 return catalog_decode_base64(value.s, allocator)
}

// Project a detail while its inline ID is valid. All returned storage belongs
// to the supplied GraphQL allocator, independently of the detail lifetime.
catalog_server_project_detail :: proc(detail: ^catalog.Detail, allocator: mem.Allocator) -> (gql.Value, bool) {
 if detail == nil || detail.id_len < 1 || detail.id_len > len(detail.id) { return {}, false }
 id := string(detail.id[:detail.id_len])
 token_buf: [192]u8
 token, ok := snapshot_token(token_buf[:], catalog.Snapshot{authority = detail.authority, id = id, sequence = detail.sequence})
 if !ok { return {}, false }
 fields, e := make([]gql.Field_Value, 2, allocator); if e != nil { return {}, false }
 id_copy, ie := make([]u8, len(id), allocator); if ie != nil { delete(fields, allocator); return {}, false }
 token_copy, te := make([]u8, len(token), allocator); if te != nil { delete(id_copy, allocator); delete(fields, allocator); return {}, false }
 copy(id_copy, id); copy(token_copy, token)
 fields[0] = {name = "id", value = gql.v_str(string(id_copy))}
 fields[1] = {name = "snapshot", value = gql.v_str(string(token_copy))}
 return gql.v_obj(fields), true
}

// Resolve paginated catalog reads and receipts using the authenticated host.
// The result buffer belongs to the GraphQL request allocator.
catalog_server_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 if host == nil || principal == nil || (kind != .Query && kind != .Mutation) { return {}, .Failed }
 server := cast(^Catalog_Server)host
 if server.root == nil || server.caller == nil || principal != rawptr(server.caller) { return {}, .Failed }
 action: flowapi.Catalog_Action
 found := false
 for descriptor in flowapi.CATALOG_FIELDS {
  if descriptor.name == field && ((descriptor.kind == .Query && kind == .Query) || (descriptor.kind == .Mutation && kind == .Mutation)) && descriptor.grants != {} && descriptor.grants & server.grants == descriptor.grants {
   action = descriptor.action; found = true; break
  }
 }
 if !found || len(server.caller.principal) == 0 { return {}, .Failed }
 if kind == .Mutation && (action == .Activate || action == .Deactivate) { return catalog_server_activation(server, action, args, arena) }
 if kind == .Mutation { return catalog_server_mutation(server, action, args, arena) }
 if !server.caller.read { return {}, .Failed }
 if action != .List && action != .Versions && action != .Receipt { return catalog_server_resolve_detail(server, action, args, arena) }
 query, valid := catalog_server_query(action, args)
 if !valid { return {}, .Failed }
 owner, err := catalog.open(server.root^, .Existing, arena)
 if err != .None { return {}, .Failed }
 defer _ = catalog.close(&owner)
 reply, read_err := catalog.read(&owner, server.caller^, query, arena)
 if read_err != .None { return {}, .Failed }
 defer catalog.release_reply(&reply)
 buffer, alloc_err := make([]u8, CATALOG_PAGE_BUF_BYTES, arena)
 if alloc_err != nil { return {}, .Failed }
 encoded: string
 ok: bool
 if action == .Receipt { encoded, ok = receipt_json(buffer, reply.receipt) } else { encoded, ok = pages_json(buffer, reply, query.kind) }
 if !ok { return {}, .Failed }
 fields, fields_err := make([]gql.Field_Value, 1, arena)
 if fields_err != nil { return {}, .Failed }
 fields[0] = {name = "bytes", value = gql.v_str(encoded)}
 return gql.v_obj(fields), .None
}

// Resolve source and detail requests after the descriptor grant has been checked.
catalog_server_resolve_detail :: proc(server: ^Catalog_Server, action: flowapi.Catalog_Action, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 if args.kind != .Object { return {}, .Failed }
 if action != .Show && (!server.caller.source || !server.caller.read) { return {}, .Failed }
 id: string
 key, left, right: catalog.Snapshot
 seen: bit_set[Catalog_Detail_Field]
 // Index zero is the only set for single-snapshot fields and the left side of compare.
 sets: [2]ph.Input_Set
 taken: [2]bit_set[flowapi.Catalog_Input_Kind]
 for field in args.fields {
  if kind, right := flowapi.catalog_input_kind(field.name); kind != .None {
   if flowapi.catalog_input_compare_field(field.name) != (action == .Compare) { return {}, .Failed }
   side := 1 if right else 0
   if !flowapi.catalog_decode_input(&sets[side], &taken[side], kind, field.value) { return {}, .Failed }
   continue
  }
  if field.value.kind != .String { return {}, .Failed }
  switch field.name {
  case "id":
   if .Id in seen || !catalog.valid_id(field.value.s) { return {}, .Failed }; seen += {.Id}; id = field.value.s
  case "snapshot":
   if .Snapshot in seen || action == .Compare { return {}, .Failed }; seen += {.Snapshot}
   parsed, ok := catalog.cli_snapshot(field.value.s); if !ok { return {}, .Failed }; key = parsed
  case "left":
   if .Left in seen || action != .Compare { return {}, .Failed }; seen += {.Left}
   parsed, ok := catalog.cli_snapshot(field.value.s); if !ok { return {}, .Failed }; left = parsed
  case "right":
   if .Right in seen || action != .Compare { return {}, .Failed }; seen += {.Right}
   parsed, ok := catalog.cli_snapshot(field.value.s); if !ok { return {}, .Failed }; right = parsed
  case: return {}, .Failed
  }
 }
 if .Id not_in seen || (.Snapshot in seen && key.id != id) || (action == .Compare && (.Left not_in seen || .Right not_in seen || left.id != id || right.id != id)) { return {}, .Failed }
 // Each side must stay inside the operator ceiling before the catalog opens.
 for &set in sets { if ph.within_ceiling(ph.input_view(&set), server.ceiling).code != .None { return {}, .Failed } }
 left_inputs, right_inputs := ph.input_view(&sets[0]), ph.input_view(&sets[1])
 owner, err := catalog.open(server.root^, .Existing, arena); if err != .None { return {}, .Failed }
 defer _ = catalog.close(&owner)
 buffer, alloc_err := make([]u8, CATALOG_LARGE_BUF_BYTES, arena); if alloc_err != nil { return {}, .Failed }
 encoded: string
 ok: bool
 #partial switch action {
 case .Show, .Export:
  detail, e := catalog.detail_inputs(&owner, server.caller^, id, key, action == .Export, left_inputs, arena); if e != .None { return {}, .Failed }
  defer catalog.release_detail(&detail)
  if action == .Show { encoded, ok = detail_json(buffer, detail) } else {
   if detail.kind == .Delete { return {}, .Failed }
   used := 0; ok = append_base64(buffer, &used, detail.bytes); encoded = string(buffer[:used])
  }
 case .Compare:
  comparison, e := catalog.compare_snapshots_inputs(&owner, server.caller^, left, right, left_inputs, right_inputs, arena); if e != .None { return {}, .Failed }
  defer catalog.release_comparison(&comparison)
  encoded, ok = comparison_json(buffer, comparison)
 case .Inspect, .Validate:
  view, e := catalog.inspect_inputs(&owner, server.caller^, id, key, left_inputs, arena); if e != .None { return {}, .Failed }
  if action == .Validate { encoded = "valid"; ok = true } else {
   encoded = fmt.bprintf(buffer, "nodes=%d steps=%d edges=%d entry=%d", view.node_count, view.step_count, view.edge_count, view.entry); ok = true
  }
 case: return {}, .Failed
 }
 if !ok { return {}, .Failed }
 fields, e := make([]gql.Field_Value, 1, arena); if e != nil { return {}, .Failed }
 fields[0] = {name = "bytes", value = gql.v_str(encoded)}
 return gql.v_obj(fields), .None
}

// A receipt holds at most eight snapshot tokens of under 200 bytes each; six
// escaped bytes per receipt byte plus the envelope must fit the 65536 response budget.
CATALOG_SERVER_RECEIPT_BYTES :: CATALOG_RECEIPT_BUF_BYTES

// All inputs are validated before opening the owner. Decoded bytes live in the
// request allocator and remain valid until apply returns.
catalog_server_mutation :: proc(server: ^Catalog_Server, action: flowapi.Catalog_Action, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 if args.kind != .Object { return {}, .Failed }
 change: catalog.Change
 #partial switch action {
 case .Import: change.intent = .Import
 case .Update: change.intent = .Update
 case .Restore: change.intent = .Restore
 case .Delete: change.intent = .Delete
 case: return {}, .Failed
 }
 items: [CATALOG_MAX_BATCH_ITEMS]catalog.Change_Item
 sources: [CATALOG_MAX_BATCH_ITEMS]Catalog_Source
 defer for &source in sources { if source.bytes != nil { catalog_bridge_release(&source) } }
 // One input set per item. Items borrow these sets until apply returns.
 sets: [CATALOG_MAX_BATCH_ITEMS]ph.Input_Set
 taken: [CATALOG_MAX_BATCH_ITEMS]bit_set[flowapi.Catalog_Input_Kind]
 count := 1
 seen: bit_set[Catalog_Mutation_Field]
 request: catalog.Request_ID
 for field in args.fields {
  if kind, _ := flowapi.catalog_input_kind(field.name); kind != .None {
   // Single-item fields only. Import carries its inputs on each item.
   if action == .Import || action == .Delete || flowapi.catalog_input_compare_field(field.name) { return {}, .Failed }
   if !flowapi.catalog_decode_input(&sets[0], &taken[0], kind, field.value) { return {}, .Failed }
   continue
  }
  switch field.name {
  case "request":
   if .Request in seen || field.value.kind != .String { return {}, .Failed }; seen += {.Request}
   key, ok := catalog_decode_request_id(field.value.s); if !ok { return {}, .Failed }; request = key
  case "reason":
   if .Reason in seen || field.value.kind != .String { return {}, .Failed }; seen += {.Reason}; change.reason = field.value.s
  case "id":
   if .Id in seen || action == .Import || field.value.kind != .String { return {}, .Failed }; seen += {.Id}; items[0].id = field.value.s
  case "expected":
   if .Expected in seen || action == .Import || field.value.kind != .String { return {}, .Failed }; seen += {.Expected}
   snap, ok := catalog.cli_snapshot(field.value.s); if !ok { return {}, .Failed }; items[0].expected = snap
  case "target":
   if .Target in seen || action != .Restore || field.value.kind != .String { return {}, .Failed }; seen += {.Target}
   snap, ok := catalog.cli_snapshot(field.value.s); if !ok { return {}, .Failed }; items[0].target = snap
  case "bytes":
   if .Bytes in seen || action != .Update { return {}, .Failed }; seen += {.Bytes}
   source, ok := catalog_server_source(field.value, arena); if !ok { return {}, .Failed }; sources[0] = source; items[0].bytes = source.bytes
  case "items":
   if .Items in seen || action != .Import || field.value.kind != .List || len(field.value.items) == 0 || len(field.value.items) > len(items) { return {}, .Failed }; seen += {.Items}
   count = len(field.value.items)
   for value, i in field.value.items {
    if value.kind != .Object { return {}, .Failed }
    id_seen, bytes_seen := false, false
    for part in value.fields {
     if kind, _ := flowapi.catalog_input_kind(part.name); kind != .None && !flowapi.catalog_input_compare_field(part.name) {
      if !flowapi.catalog_decode_input(&sets[i], &taken[i], kind, part.value) { return {}, .Failed }
      continue
     }
     switch part.name {
     case "id": if id_seen || part.value.kind != .String { return {}, .Failed }; id_seen = true; items[i].id = part.value.s
     case "bytes":
      if bytes_seen { return {}, .Failed }; bytes_seen = true
      source, ok := catalog_server_source(part.value, arena); if !ok { return {}, .Failed }; sources[i] = source; items[i].bytes = source.bytes
     case: return {}, .Failed
     }
    }
    if !id_seen || !bytes_seen { return {}, .Failed }
   }
  case: return {}, .Failed
  }
 }
 required: bit_set[Catalog_Mutation_Field] = {.Request, .Reason}
 #partial switch action {
 case .Import: required += {.Items}
 case .Update: required += {.Id, .Expected, .Bytes}
 case .Restore: required += {.Id, .Expected, .Target}
 case .Delete: required += {.Id, .Expected}
 }
 if seen & required != required { return {}, .Failed }
 // Every item's inputs are decoded and inside the ceiling before the catalog opens.
 for i in 0..<count {
  inputs := ph.input_view(&sets[i])
  if ph.within_ceiling(inputs, server.ceiling).code != .None { return {}, .Failed }
  items[i].inputs = inputs
 }
 change.items = items[:count]
 buffer, be := make([]u8, CATALOG_SERVER_RECEIPT_BYTES, arena); if be != nil { return {}, .Failed }
 fields, fe := make([]gql.Field_Value, 1, arena); if fe != nil { return {}, .Failed }
 owner, err := catalog.open(server.root^, .Existing, arena); if err != .None { return {}, .Failed }
 // The store binds the authority at open, so admission follows open and precedes any write.
 if catalog.validate_change_authority(owner.root.authority, server.caller^, request, change) != .None { _ = catalog.close(&owner); return {}, .Failed }
 receipt, apply_err := catalog.apply(&owner, server.caller^, request, change, arena)
 close_err := catalog.close(&owner)
 if apply_err != .None { return {}, .Failed }
 defer catalog.release_receipt(&receipt)
 if close_err != .None { return {}, .Failed }
 encoded, ok := receipt_json(buffer, receipt); if !ok { return {}, .Failed }
 fields[0] = {name = "bytes", value = gql.v_str(encoded)}
 return gql.v_obj(fields), .None
}

// Execute one request against the already authenticated, locally selected caller.
// The mutation resolver emits only a receipt in its bytes field, backed by a
// fixed CATALOG_SERVER_RECEIPT_BYTES buffer; admission reserves for its worst-case JSON escaping.
catalog_server_execute :: proc(server: ^Catalog_Server, body: []byte, limits: gql.Limits, allocator := context.allocator) -> (gql.Response, bool) {
 if server == nil || server.root == nil || server.caller == nil || len(server.caller.principal) == 0 || server.grants == {} { return {}, false }
 bounds := flowapi.Catalog_Projection_Bounds{known = true, bytes = CATALOG_SERVER_RECEIPT_BYTES}
 return flowapi.catalog_execute(rawptr(server.caller), server.grants, body, bounds, limits, rawptr(server), catalog_server_resolve, allocator)
}

// Production transport callback. ctx must be the Catalog_Server and principal
// the caller it was initialized with; any other pair is refused before parsing.
// Admission failure yields a typed rejected response, never a success body.
catalog_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 server := cast(^Catalog_Server)ctx
 if server == nil || server.caller == nil || principal != rawptr(server.caller) {
  return gql.error_response(.Unauthenticated, allocator = allocator), .None
 }
 // Registry roots have their own schema. A document that does not plan there
 // falls through to the strict typed route with no effect.
 if registry, handled := catalog_registry_execute(server, principal, body, limits, allocator); handled { return registry, .None }
 response, ok := catalog_server_execute(server, body, limits, allocator)
 if !ok { return gql.error_response(.Forbidden, allocator = allocator), .None }
 return response, .None
}
