#+build darwin
package main

// The one dispatch hook of the shared workflow lifecycle and its shared
// authenticated endpoint:
//
//   noko workflow serve --catalog --lifecycle [--once] [grants] [--replacement-bundle HANDLE=FILE ...]
//
// The endpoint composes the registry mutations, consolidation and definition
// edits over one private root. Each schema keeps its own authorization. The
// restricted serve forms are unchanged.

import "core:mem"
import "core:net"
import "core:time"
import definitionapi "../../definitionapi"
import dc "../../definitioncli"
import flowapi "../../flowapi"
import ph "../../planhost"
import pdfcli "../../pdfcli"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

LIFECYCLE_SERVE_USAGE :: "usage: noko workflow serve --catalog --lifecycle [--once] [--read] [--source] [--author] [--delete] [--activate] [--deactivate] [--consolidate --replacement-bundle HANDLE=FILE ...] [--allow-dependency ID ...]\n"

// Exact words only. Every other tail stays with the existing routes.
lifecycle_selected :: proc(args: []string) -> bool {
 if len(args) == 0 { return false }
 switch args[0] {
 case "activate", "deactivate", "consolidate", "versions", "restore", "register", "self-improve": return true
 // The version grammar reports its own unknown subcommand.
 case "version": return len(args) >= 2
 case "definition":
  if len(args) < 2 { return false }
  if _, history := dc.definition_action(args[1]); history { return true }
  return args[1] == "serve" || args[1] == "update-prompt" || args[1] == "undo" || args[1] == "redo" || args[1] == "prune" || args[1] == "purge-history"
 }
 return false
}

// args starts at the word after `workflow` and passed lifecycle_selected.
lifecycle_main :: proc(args: []string) -> int {
 switch args[0] {
 case "activate", "deactivate": return activation_main(args)
 case "consolidate": return consolidate_main(args[1:])
 case "versions", "version", "restore": return definition_cli_main(args)
 case "register": return workflow_register_main(args[1:])
 case "self-improve": return workflow_self_improve_main(args[1:])
 }
 if _, history := dc.definition_action(args[1]); history { return definition_cli_main(args) }
 if args[1] == "serve" { return definition_serve_main(args[2:]) }
 if args[1] == "prune" || args[1] == "purge-history" { return retention_main(args[1:]) }
 return definition_main(args[1:])
}

Lifecycle_Serve_Options :: struct {
 catalog: Catalog_Serve_Options,
 bundles: Consolidate_Serve_Options,
 consolidate: bool,
}

// Strings borrow argv. Consolidation needs its flag, at least one bundle and
// the explicit read and author grants. Nothing is implied.
lifecycle_serve_parse :: proc(tail: []string) -> (opts: Lifecycle_Serve_Options, ok: bool) {
 if len(tail) < 3 || tail[0] != "--catalog" || tail[1] != "--lifecycle" { return {}, false }
 // The longest tail the catalog parser admits.
 plain: [8 + 2*ph.MAX_INPUT_DEPENDENCIES]string
 bundles: [3 + 2*CONSOLIDATE_MAX_BUNDLES]string
 plain[0] = "--catalog"
 bundles[0], bundles[1], bundles[2] = "--catalog", "--once", "--consolidate"
 plain_count, bundle_count := 1, 3
 for i := 2; i < len(tail); i += 1 {
  switch tail[i] {
  case "--consolidate":
   if opts.consolidate { return {}, false }
   opts.consolidate = true
  case "--replacement-bundle":
   if i+1 >= len(tail) || bundle_count+2 > len(bundles) { return {}, false }
   bundles[bundle_count], bundles[bundle_count+1] = tail[i], tail[i+1]
   bundle_count += 2
   i += 1
  case:
   if plain_count == len(plain) { return {}, false }
   plain[plain_count] = tail[i]
   plain_count += 1
  }
 }
 parsed, help, valid := catalog_serve_parse(plain[:plain_count])
 if !valid || help { return {}, false }
 opts.catalog = parsed
 if opts.consolidate != (bundle_count > 3) { return {}, false }
 if opts.consolidate {
  if !parsed.caller.read || !parsed.caller.author { return {}, false }
  opts.bundles = consolidate_serve_parse(bundles[:bundle_count]) or_return
  opts.catalog.caller.consolidate = true
 }
 return opts, true
}

Lifecycle_Server :: struct {
 registry: Catalog_Server,
 consolidation: Consolidate_Server,
 definitions: definitionapi.Api,
}

// principal is the one authenticated caller of the registry. The schema that
// knows the operation executes it under its own grants.
lifecycle_execute_proc :: proc(ctx, principal: rawptr, body: []byte, _: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 server := cast(^Lifecycle_Server)ctx
 if server == nil || server.registry.caller == nil || principal != rawptr(server.registry.caller) {
  return gql.error_response(.Unauthenticated, allocator = allocator), .None
 }
 if definitionapi.admits(&server.definitions, body, allocator) {
  return definitionapi.execute(&server.definitions, definitionapi.principal(&server.definitions), body, allocator)
 }
 limits := flowapi.service_limits()
 if flowapi.consolidate_admits(principal, body, limits, allocator) {
  return consolidate_server_execute_proc(rawptr(&server.consolidation), principal, body, limits, allocator)
 }
 return catalog_server_execute_proc(rawptr(&server.registry), principal, body, limits, allocator)
}

lifecycle_serve_main :: proc(tail: []string) -> int {
 options, ok := lifecycle_serve_parse(tail)
 if !ok {
  _ = pdfcli.write_all(.Err, LIFECYCLE_SERVE_USAGE)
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
 caller := options.catalog.caller
 // The bearer check reads only the server caller of the shared structure.
 serve.server.caller = &caller
 host := new(Lifecycle_Server)
 defer free(host)
 host.registry = Catalog_Server{root = &root, caller = &caller, grants = catalog_serve_grants(&caller), ceiling = catalog_serve_ceiling(&options.catalog)}
 host.consolidation = Consolidate_Server{root = &root, caller = &caller, bundles = options.bundles.bundles[:options.bundles.count]}
 definitionapi.init(&host.definitions, root, caller, context.allocator)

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

 // Definition documents need the larger response bound.
 transport_limits := flowapi.service_limits()
 transport_limits.response_bytes = max(transport_limits.response_bytes, definitionapi.limits().response_bytes)
 attempts := 1 if options.catalog.once else CATALOG_SERVE_MAX_ATTEMPTS
 code := 0
 for served := 0; served < attempts; {
  switch catalog_serve_wait(listener, start) {
  case .Expired: return 124
  case .Failed: return catalog_serve_fail("accept", 1)
  case .Idle: continue
  case .Ready:
  }
  _, serr := transport.serve_one_with_executor(listener, lifecycle_execute_proc, rawptr(host), catalog_serve_identify, rawptr(&serve), transport_limits, context.allocator)
  if serr != .None && serr != .Io { return catalog_serve_fail("serve", 1) }
  code = 1 if serr == .Io else 0
  served += 1
 }
 return code
}
