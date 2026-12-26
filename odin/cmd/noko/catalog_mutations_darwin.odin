package main

// The catalog host of the public workflow registry roots. It owns the store,
// authority and grants. odin/cataloggraphql owns the wire contract and
// odin/catalog owns the decision and the transaction.

import catalog "../../catalog"
import cg "../../cataloggraphql"
import runhost "../../runhost"
import "core:mem"
import "core:strings"
import gql "../../../vendor/odin-graphql/graphql"

CATALOG_RUN_STORE_FLAG :: "--run-store"
CATALOG_RUN_GRANT_FLAG :: "--allow-run-read"

// Remove the execution binding from the tail before the grant parser reads it.
// The store and the run permission are selected together or not at all. root
// borrows argv and out receives the remaining words.
catalog_run_store_split :: proc(tail: []string, out: []string) -> (rest: []string, root: string, ok: bool) {
 count := 0
 granted := false
 for i := 0; i < len(tail); i += 1 {
  switch tail[i] {
  case CATALOG_RUN_STORE_FLAG:
   if len(root) != 0 || i+1 >= len(tail) || !runhost.root_spelling_ok(tail[i+1]) { return nil, "", false }
   root = tail[i+1]
   i += 1
  case CATALOG_RUN_GRANT_FLAG:
   if granted { return nil, "", false }
   granted = true
  case:
   if count == len(out) { return nil, "", false }
   out[count] = tail[i]
   count += 1
  }
 }
 if granted != (len(root) != 0) { return nil, "", false }
 return out[:count], root, true
}

catalog_registry_grants :: proc(server: ^Catalog_Server) -> cg.Grants {
 caller := server.caller
 grants: cg.Grants
 if caller == nil || len(caller.principal) == 0 { return {} }
 if caller.read { grants += {.Read} }
 if caller.read && caller.source { grants += {.Source} }
 if caller.author { grants += {.Author} }
 if caller.delete { grants += {.Delete} }
 if len(server.run_store) != 0 { grants += {.Execution} }
 return grants
}

@(private="file")
registry_code :: proc(err: catalog.Error) -> cg.Code {
 #partial switch err {
 case .None: return .None
 case .Unknown: return .Uncertain
 case .Missing: return .Workflow_Not_Found
 case .Invalid_Input, .Invalid_Input_File, .Unsupported: return .Invalid_Workflow
 case .Unauthorized: return .Forbidden
 case .Conflict, .Reserved: return .Registry_Conflict
 case .Busy, .In_Use, .Full: return .Workflow_Registry_Unavailable
 }
 return .Registry_Io_Failure
}

@(private="file")
registry_outcome_code :: proc(outcome: catalog.Registry_Outcome) -> cg.Code {
 switch outcome {
 case .Publish: return .None
 case .Forbidden: return .Forbidden
 case .Invalid: return .Invalid_Workflow
 case .Full, .Pinned: return .Workflow_Registry_Unavailable
 case .Duplicate: return .Duplicate_Workflow
 case .Missing: return .Workflow_Not_Found
 case .Reserved, .Conflict: return .Registry_Conflict
 }
 return .Registry_Io_Failure
}

// originId is AUTHORITY/ID and a revision is AUTHORITY/ID/N.
@(private="file")
registry_entry :: proc(authority: [16]u8, id: string, sequence: i64, active: bool, with_revision: bool, arena: mem.Allocator) -> (cg.Entry, bool) {
 text, err := make([]u8, 256, arena)
 if err != nil { return {}, false }
 token, ok := snapshot_token(text, catalog.Snapshot{authority = authority, id = id, sequence = sequence})
 if !ok { return {}, false }
 entry := cg.Entry{workflow_id = id, origin_id = token[:32+1+len(id)], active = active}
 if with_revision { entry.revision = token }
 return entry, true
}

@(private="file")
registry_open :: proc(server: ^Catalog_Server, arena: mem.Allocator) -> (catalog.Owner, cg.Code) {
 owner, err := catalog.open(server.root^, .Existing, arena)
 return owner, registry_code(err)
}

@(private="file")
registry_list :: proc(data: rawptr, arena: mem.Allocator) -> ([]cg.Entry, cg.Code) {
 server := cast(^Catalog_Server)data
 owner, code := registry_open(server, arena)
 if code != .None { return nil, code }
 defer _ = catalog.close(&owner)
 heads, err := catalog.registry_heads(&owner, server.caller^, arena)
 if err != .None { return nil, registry_code(err) }
 entries, ae := make([]cg.Entry, len(heads), arena)
 if ae != nil { return nil, .Registry_Io_Failure }
 for head, i in heads {
  entry, ok := registry_entry(owner.root.authority, head.id, head.sequence, head.active, false, arena)
  if !ok { return nil, .Registry_Io_Failure }
  entries[i] = entry
 }
 return entries, .None
}

// The origin must name the bound authority and the same workflow.
@(private="file")
registry_target_ok :: proc(authority: [16]u8, target: cg.Target) -> bool {
 origin, ok := catalog.cli_origin(target.origin_id)
 return ok && origin.authority == authority && origin.id == target.workflow_id
}

@(private="file")
registry_detail_entry :: proc(data: rawptr, target: cg.Target, with_definition: bool, arena: mem.Allocator) -> (cg.Entry, cg.Code) {
 server := cast(^Catalog_Server)data
 owner, code := registry_open(server, arena)
 if code != .None { return {}, code }
 defer _ = catalog.close(&owner)
 if !registry_target_ok(owner.root.authority, target) { return {}, .Invalid_Origin }
 detail, err := catalog.registry_detail(&owner, server.caller^, target.workflow_id, with_definition, arena)
 if err != .None { return {}, registry_code(err) }
 entry, ok := registry_entry(owner.root.authority, detail.head.id, detail.head.sequence, detail.head.active, true, arena)
 if !ok { return {}, .Registry_Io_Failure }
 entry.definition = detail.bytes
 return entry, .None
}

// One publication and its committed entry. Every response string is allocated
// before the commit except the fixed size revision token.
@(private="file")
registry_commit :: proc(server: ^Catalog_Server, owner: ^catalog.Owner, request: catalog.Registry_Request, arena: mem.Allocator) -> (i64, cg.Code) {
 if server.uncertain { return 0, .Workflow_Registry_Unavailable }
 sequence, outcome, err := catalog.registry_publish(owner, server.caller^, request, arena)
 if err == .Unknown {
  server.uncertain = true
  return 0, .Uncertain
 }
 if err != .None { return 0, registry_code(err) }
 return sequence, registry_outcome_code(outcome)
}

@(private="file")
registry_published :: proc(server: ^Catalog_Server, request: catalog.Registry_Request, target: ^cg.Target, revision: string, with_definition: bool, arena: mem.Allocator) -> (cg.Entry, cg.Code) {
 owner, code := registry_open(server, arena)
 if code != .None { return {}, code }
 // A committed publication stays committed whatever close reports.
 defer _ = catalog.close(&owner)
 publication := request
 authority := owner.root.authority
 if target != nil {
  if !registry_target_ok(authority, target^) { return {}, .Invalid_Origin }
  // A token that is not of this origin is stale or foreign.
  expected, ok := catalog.cli_snapshot(revision)
  if !ok || expected.authority != authority || expected.id != target.workflow_id { return {}, .Registry_Conflict }
  publication.expected = expected
 }
 if !catalog.valid_id(publication.id) { return {}, .Invalid_Workflow }
 id, ie := strings.clone(publication.id, arena)
 if ie != nil { return {}, .Registry_Io_Failure }
 text, te := make([]u8, 256, arena)
 if te != nil { return {}, .Registry_Io_Failure }
 // Activation is preserved by an update, so read it before the write. The owner
 // holds the writer lock, so nothing changes it in between.
 active := publication.active
 if publication.operation == .Update {
  detail, err := catalog.registry_detail(&owner, catalog.Caller{principal = server.caller.principal, read = true}, id, false, arena)
  #partial switch err {
  case .None:
   active = detail.head.active
  case .Missing:
   // The publication decides how a missing workflow is refused.
  case:
   // An unknown activation must not be reported, so nothing is written.
   if !server.uncertain { return {}, .Registry_Io_Failure if err == .Unknown else registry_code(err) }
  }
 }
 sequence, publish_code := registry_commit(server, &owner, publication, arena)
 if publish_code != .None { return {}, publish_code }
 if publication.operation == .Delete { return {}, .None }
 token, ok := snapshot_token(text, catalog.Snapshot{authority = authority, id = id, sequence = sequence})
 if !ok { return {}, .Uncertain }
 entry := cg.Entry{workflow_id = id, origin_id = token[:32+1+len(id)], revision = token, active = active}
 if with_definition { entry.definition = publication.bytes }
 return entry, .None
}

@(private="file")
registry_register :: proc(data: rawptr, request: cg.Register_Request, with_definition: bool, arena: mem.Allocator) -> (cg.Entry, cg.Code) {
 publication := catalog.Registry_Request{operation = .Register, id = request.workflow_id, bytes = request.definition, active = request.active}
 return registry_published(cast(^Catalog_Server)data, publication, nil, "", with_definition, arena)
}

@(private="file")
registry_update :: proc(data: rawptr, request: cg.Update_Request, with_definition: bool, arena: mem.Allocator) -> (cg.Entry, cg.Code) {
 target := request.target
 publication := catalog.Registry_Request{operation = .Update, id = request.workflow_id, bytes = request.definition}
 return registry_published(cast(^Catalog_Server)data, publication, &target, request.revision, with_definition, arena)
}

@(private="file")
registry_delete :: proc(data: rawptr, request: cg.Delete_Request, arena: mem.Allocator) -> cg.Code {
 target := request.target
 publication := catalog.Registry_Request{operation = .Delete, id = target.workflow_id}
 _, code := registry_published(cast(^Catalog_Server)data, publication, &target, request.revision, false, arena)
 return code
}

// Confirmed read only access to the operator selected run store. An ID that is
// not canonical or has no run is absent. Nothing is launched or repaired.
@(private="file")
registry_execution :: proc(data: rawptr, id: string, arena: mem.Allocator) -> (string, cg.Execution_Read) {
 server := cast(^Catalog_Server)data
 run, ok := runhost.canonical_run_id(id)
 if !ok || run == 0 { return "", .Missing }
 read := runhost.session_snapshot_read(server.run_store, run)
 switch read.outcome {
 case .Missing: return "", .Missing
 case .Failed: return "", .Failed
 case .Confirmed:
 }
 if read.id != run { return "", .Failed }
 text, err := strings.clone(id, arena)
 if err != nil { return "", .Failed }
 return text, .Confirmed
}

catalog_registry_host :: proc(server: ^Catalog_Server) -> cg.Host {
 return {data = rawptr(server), list = registry_list, detail = registry_detail_entry, register = registry_register, update = registry_update, delete = registry_delete, execution = registry_execution}
}

// principal was authenticated by the transport. handled is false when the
// document names no registry root, and then the strict routes own it.
catalog_registry_execute :: proc(server: ^Catalog_Server, principal: rawptr, body: []u8, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, bool) {
 if server == nil || server.root == nil || server.caller == nil || principal != rawptr(server.caller) { return {}, false }
 if response, handled := catalog_activation_execute(server, principal, body, limits, allocator); handled { return response, true }
 host := catalog_registry_host(server)
 return cg.execute(&host, principal, catalog_registry_grants(server), body, limits, allocator)
}
