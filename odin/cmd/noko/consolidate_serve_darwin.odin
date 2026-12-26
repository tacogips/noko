#+build darwin
package main

// One authenticated loopback request for consolidateWorkflows:
//
//   noko workflow serve --catalog --once --consolidate --replacement-bundle HANDLE=FILE
//
// The token, root, deadline and bearer checks are the catalog host's. The grant
// comes only from --consolidate. Bundle bytes are read after the request has
// passed authorization and input validation.

import "core:crypto"
import "core:mem"
import "core:net"
import "core:strings"
import "core:time"
import catalog "../../catalog"
import cg "../../cataloggraphql"
import flowapi "../../flowapi"
import pdfcli "../../pdfcli"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

// root and caller are borrowed and outlive the host.
Consolidate_Server :: struct {
 root: ^catalog.Verified_Root,
 caller: ^catalog.Caller,
 bundles: []Consolidate_Bundle,
}

consolidate_refusal_of :: proc(err: catalog.Error) -> flowapi.Consolidate_Refusal {
 #partial switch err {
 case .None: return .None
 case .Missing: return .Workflow_Not_Found
 case .Reserved: return .Duplicate_Workflow
 case .Invalid_Input, .Invalid_Input_File, .Full, .Unsupported: return .Invalid_Workflow
 case .Unauthorized: return .Forbidden
 case .Conflict, .Request_Conflict, .Busy, .In_Use: return .Registry_Conflict
 }
 return .Registry_Io_Failure
}

@(private="file")
consolidate_refuse :: proc(refusal: flowapi.Consolidate_Refusal) -> flowapi.Consolidate_Reply {
 return {refusal = refusal}
}

consolidate_server_apply :: proc(host, principal: rawptr, request: ^flowapi.Consolidate_Request, arena: mem.Allocator) -> flowapi.Consolidate_Reply {
 server := cast(^Consolidate_Server)host
 if server == nil || request == nil || server.root == nil || server.caller == nil || principal != rawptr(server.caller) { return consolidate_refuse(.Forbidden) }
 caller := server.caller^
 if !caller.consolidate || !caller.author || !caller.read { return consolidate_refuse(.Forbidden) }
 key: catalog.Request_ID
 key_ok := true
 // An unkeyed publication gets a fresh internal key once. An explicit key,
 // including an empty one, must be canonical.
 if request.keyed { key, key_ok = catalog.cli_key(request.request) } else { crypto.rand_bytes(key[:]) }
 if !key_ok ||request.count < catalog.CONSOLIDATE_MIN_SOURCES || request.count > catalog.CONSOLIDATE_MAX_SOURCES { return consolidate_refuse(.Invalid_Workflow) }
 sources: [catalog.CONSOLIDATE_MAX_SOURCES]catalog.Consolidate_Source
 for target, i in request.targets[:request.count] {
  expected, valid := consolidation_witness(target.origin_id, target.workflow_id)
  if !valid { return consolidate_refuse(.Invalid_Origin) }
  sources[i] = {id = target.workflow_id, expected = expected}
 }
 file := ""
 for bundle in server.bundles { if bundle.handle == request.handle { file = bundle.file } }
 if file == "" { return consolidate_refuse(.Unsupported_Bundle_Reference) }
 bytes, read_err := consolidate_read_replacement(file)
 if read_err != .None { return consolidate_refuse(.Unsupported_Bundle_Reference) }
 defer consolidate_wipe(bytes)
 owner, err := catalog.open(server.root^, .Existing, context.allocator)
 if err != .None { return consolidate_refuse(consolidate_refusal_of(err)) }
 defer _ = catalog.close(&owner)
 // The origin authority is compared inside the catalog against the bound root.
 receipt, apply_err := catalog.consolidate(&owner, caller, key, {sources = sources[:request.count], bytes = bytes, activate = request.activate}, context.allocator)
 if apply_err != .None { return consolidate_refuse(consolidate_refusal_of(apply_err)) }
 defer release_receipt(&receipt)
 reply := flowapi.Consolidate_Reply{}
 if len(receipt.items) > len(reply.entries) { return consolidate_refuse(.Registry_Io_Failure) }
 for item, i in receipt.items {
  facts, facts_err := catalog.revision_facts(&owner, caller, item.key)
  if facts_err != .None { return consolidate_refuse(.Registry_Io_Failure) }
  token_buf: [192]u8
  token, ok := snapshot_token(token_buf[:], item.key)
  if !ok { return consolidate_refuse(.Registry_Io_Failure) }
  // originId is AUTHORITY/ID and definitionRevision is AUTHORITY/ID/N.
  id, e1 := strings.clone(item.key.id, arena)
  revision, e2 := strings.clone(token, arena)
  origin, e3 := strings.concatenate({token[:32], "/", item.key.id}, arena)
  if e1 != nil || e2 != nil || e3 != nil { return consolidate_refuse(.Registry_Io_Failure) }
  reply.entries[i] = {workflow_id = id, origin_id = origin, revision = revision, active = facts.active}
  reply.count += 1
 }
 return reply
}

@(private="file")
consolidate_entry :: proc(entry: flowapi.Consolidate_Entry, arena: mem.Allocator) -> (gql.Value, bool) {
 return cg.public_entry_value({
  facts = {workflow_id = entry.workflow_id, origin_id = entry.origin_id, partition = .User, mutable = true, active = entry.active},
  revision = entry.revision,
 }, arena)
}

// The strict decode and apply of the host, projected as complete entries.
@(private="file")
consolidate_widen :: proc(ctx, principal: rawptr, _: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 request, refusal := flowapi.consolidate_decode(args)
 reply := flowapi.Consolidate_Reply{refusal = refusal}
 if refusal == .None { reply = consolidate_server_apply(ctx, principal, &request, arena) }
 accepted := reply.refusal == .None
 if accepted && (reply.count < 1 || reply.count > len(reply.entries)) { return {}, .Failed }
 workflow := gql.v_null()
 retired, re := make([]gql.Value, reply.count - 1 if accepted else 0, arena)
 errors, ee := make([]gql.Value, 0 if accepted else 1, arena)
 fields, fe := make([]gql.Field_Value, 5, arena)
 if re != nil || ee != nil || fe != nil { return {}, .Failed }
 if accepted {
  ok: bool
  workflow, ok = consolidate_entry(reply.entries[0], arena)
  if !ok { return {}, .Failed }
  for &item, i in retired {
   item, ok = consolidate_entry(reply.entries[i+1], arena)
   if !ok { return {}, .Failed }
  }
 } else {
  parts, pe := make([]gql.Field_Value, 2, arena)
  if pe != nil { return {}, .Failed }
  parts[0] = {"code", gql.v_enum(flowapi.consolidate_refusal_code(reply.refusal))}
  parts[1] = {"message", gql.v_str(flowapi.consolidate_refusal_message(reply.refusal))}
  errors[0] = gql.v_obj(parts)
 }
 fields[0] = {"accepted", gql.v_bool(accepted)}
 fields[1] = {"overwritten", gql.v_bool(false)}
 fields[2] = {"workflow", workflow}
 fields[3] = {"retiredWorkflows", gql.v_list(retired)}
 fields[4] = {"errors", gql.v_list(errors)}
 return gql.v_obj(fields), .None
}

// Replaced by the shared executor before the schema is mounted.
@(private="file")
consolidate_no_resolve :: proc(_, _: rawptr, _: gql.Op_Kind, _: string, _: gql.Value, _: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 return {}, .Failed
}

consolidate_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 server := cast(^Consolidate_Server)ctx
 if server == nil || server.caller == nil || principal != rawptr(server.caller) {
  return gql.error_response(.Unauthenticated, allocator = allocator), .None
 }
 if !server.caller.consolidate { return gql.error_response(.Forbidden, allocator = allocator), .None }
 strict: flowapi.Consolidate_Schema_Storage
 if !flowapi.consolidate_schema_init(&strict, consolidate_no_resolve) { return gql.error_response(.Forbidden, allocator = allocator), .None }
 shared: cg.Public_Storage
 extra: [5]gql.Type_Def
 standalone_entry_types(&shared, extra[:])
 types: [15]gql.Type_Def
 copy(types[:], strict.types[:])
 for &def in types[:len(strict.types)] { if def.name == extra[0].name { def = extra[0] } }
 copy(types[len(strict.types):], extra[1:])
 m := Standalone_Mutation{ctx = server, principal = principal, fields = {flowapi.CONSOLIDATE_FIELD, ""}, aliases = true, perform = consolidate_widen}
 response, _, ok := standalone_execute(&m, types[:], strict.mutations[:], body, limits, allocator)
 if !ok { return gql.error_response(.Forbidden, allocator = allocator), .None }
 return response, .None
}

consolidate_serve_main :: proc(tail: []string) -> int {
 opts, ok := consolidate_serve_parse(tail)
 if !ok {
  _ = pdfcli.write_all(.Err, CONSOLIDATE_SERVE_USAGE)
  return 2
 }
 start := time.tick_now()
 if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
 catalog_serve_arm_backstop()
 serve: Catalog_Serve
 defer mem.zero_explicit(&serve, size_of(serve))
 if !catalog_serve_secret(&serve.token) { return catalog_serve_fail("secret", 1) }
 root, valid_root := catalog_read_root()
 if !valid_root { return catalog_serve_fail("root", 1) }
 defer catalog_close_root(root)
 caller := catalog.Caller{principal = "local", read = true, author = true, consolidate = true}
 // The bearer check reads only the server caller of the shared structure.
 serve.server.caller = &caller
 host := Consolidate_Server{root = &root, caller = &caller, bundles = opts.bundles[:opts.count]}

 listener, port, lerr := transport.listen(0)
 if lerr != nil { return catalog_serve_fail("bind", 1) }
 defer transport.close_listener(listener)
 ep, eerr := net.bound_endpoint(listener)
 addr, is4 := ep.address.(net.IP4_Address)
 if eerr != nil || !is4 || addr != net.IP4_Loopback || ep.port != port || port < 1 || port > 65535 { return catalog_serve_fail("bind", 1) }
 serve.authority_len = catalog_serve_authority(serve.authority[:], port)
 line: [64]u8
 n := 0
 for s in ([]string{"http://", string(serve.authority[:serve.authority_len]), "/graphql\n"}) { copy(line[n:], s); n += len(s) }
 if !pdfcli.write_all(.Out, string(line[:n])) { return catalog_serve_fail("announce", 1) }

 for {
  switch catalog_serve_wait(listener, start) {
  case .Expired: return 124
  case .Failed: return catalog_serve_fail("accept", 1)
  case .Idle: continue
  case .Ready:
  }
  _, serr := transport.serve_one_with_executor(listener, consolidate_server_execute_proc, rawptr(&host), catalog_serve_identify, rawptr(&serve), flowapi.service_limits(), context.allocator)
  if serr != .None && serr != .Io { return catalog_serve_fail("serve", 1) }
  return 1 if serr == .Io else 0
 }
}
