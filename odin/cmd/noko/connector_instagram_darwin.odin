package main

import "core:crypto/ed25519"
import "core:mem"
import "core:strings"
import registry "../../connectors/registry"
import ig "../../connectors/instagram/spec"
import host "../../connectors/instagram/host"
import sa "../../connectors/socialauth"
import rh "../../runhost"

@(init, private = "file")
register_instagram_cli :: proc "contextless" () {
 connector_cli_add({"instagram", instagram_family_help, instagram_family_run})
}

// The application host opens independently trusted stores and private input
// channels. This callback is installed at application composition time.
Instagram_Open_Host :: proc(dispatch: ^rh.Native_Dispatch, binding: bool, env: ^host.Environment,
                            allocator: mem.Allocator) -> bool
Instagram_Close_Host :: proc(env: ^host.Environment) -> bool

@(private)
instagram_open_host: Instagram_Open_Host = instagram_local_open
@(private)
instagram_close_host: Instagram_Close_Host = instagram_local_close

@(private)
INSTAGRAM_AUTH_HELP :: `noko connector instagram auth login --account ALIAS --role ROLE
noko connector instagram auth status --account ALIAS --role ROLE
noko connector instagram auth logout --account ALIAS --role ROLE
Roles: facebook:reader, facebook:writer, reader, writer, oembed, webhook.
Login imports the independently attested credential from the private Instagram directory.
`

@(private)
instagram_family_help :: proc(args: []string) -> (int, bool) {
 if len(args) < 3 || args[0] != "instagram" {return 0, false}
 if args[1] == "auth" {return help_write(INSTAGRAM_AUTH_HELP), true}
 if args[1] == "config" {return help_write("noko connector instagram config validate [--account ALIAS --role ROLE]\n"), true}
 if args[1] == "doctor" {return help_write("noko connector instagram doctor --offline\n"), true}
 return 2, true
}

@(private)
instagram_family_run :: proc(args: []string) -> (int, bool) {
 if len(args) == 0 || args[0] != "instagram" {return 0, false}
 if len(args) < 2 {return 2, true}
 if args[1] == "auth" {
  command, parsed := sa.parse_auth(.Instagram, args[2:])
  if !parsed {return 2, true}
  if command.verb == .Help {return help_write(INSTAGRAM_AUTH_HELP), true}
  env: host.Environment
  if !instagram_local_open_auth(command, &env, context.allocator) {return instagram_unavailable(), true}
  buffer: [128]u8
  code, n := sa.run_auth(env.auth_env, .Instagram, args[2:], buffer[:], env.private_login, env.user)
  if !instagram_close_host(&env) {return instagram_unavailable(), true}
  if n > 0 && help_write(string(buffer[:n])) != 0 {return 1, true}
  return code, true
 }
 if len(args) > 3 && args[1] == "config" && args[2] == "validate" {
  if len(args) != 7 {return 2, true}
  options := [5]string{"status", args[3], args[4], args[5], args[6]}
  if _, parsed := sa.parse_auth(.Instagram, options[:]); !parsed {return 2, true}
  env: host.Environment
  if !instagram_open(&env, nil, false, context.allocator) {return instagram_unavailable(), true}
  buffer: [128]u8
  code, written := sa.run_auth(env.auth_env, .Instagram, options[:], buffer[:])
  if !instagram_close_host(&env) {return instagram_unavailable(), true}
  if written > 0 && help_write(string(buffer[:written])) != 0 {return 1, true}
  return code, true
 }
 command, parsed := ig.parse(args[1:])
 if !parsed {return service_error("noko: instagram: invalid arguments or exact rights\n", 2), true}
 switch command.mode {
 case .Config, .Doctor:
  if !instagram_local_catalog_valid() {
   return service_error("noko: instagram: local catalog validation failed\n", 1), true
  }
  if command.mode == .Doctor {
   env: host.Environment
   if !instagram_open(&env, nil, true, context.allocator) {return instagram_unavailable(), true}
   healthy := instagram_local_diagnose((^Instagram_Local)(env.user))
   closed := instagram_close_host(&env)
   if !healthy || !closed {return instagram_unavailable(), true}
   return help_write("{\"valid\":true,\"check\":\"private host and trust pins\"}\n"), true
  }
  return help_write("{\"valid\":true,\"check\":\"local operation catalog\"}\n"), true
 case .Snapshot: return instagram_snapshot_preview(&command), true
 case .Read, .Verify, .Preview, .Apply, .Status:
  return instagram_execute_cli(command, {}), true
 case .Invalid: return 2, true
 }
 return 2, true
}

@(private)
instagram_unavailable :: proc() -> int {
 return service_error("noko: instagram: private host unavailable\n", 1)
}

@(private)
instagram_open :: proc(env: ^host.Environment, work: ^rh.Native_Dispatch, binding: bool, a: mem.Allocator) -> bool {
 return instagram_open_host != nil && instagram_close_host != nil && instagram_open_host(work, binding, env, a)
}

@(private)
instagram_execute_cli :: proc(command: ig.Command, preview: [32]u8) -> int {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 a := mem.dynamic_arena_allocator(&arena)
 out, err := make([]u8, ig.REPLY_LIMIT, a)
 if err != nil {return 1}
 env: host.Environment
 if !instagram_open(&env, nil, false, a) {return instagram_unavailable()}
 reply := host.execute(&env, command, preview, {}, out, a)
 if !instagram_close_host(&env) {return instagram_unavailable()}
 if reply.written > 0 && help_write(string(out[:reply.written])) != 0 {return 1}
 if reply.code != 0 && reply.written == 0 {return service_error("noko: instagram: operation refused or incomplete\n", reply.code)}
 return reply.code
}

@(private)
instagram_local_catalog_valid :: proc() -> bool {
 family, found := registry.find("instagram")
 if !found || family.social == nil || len(family.operations) != len(ig.ROWS) {return false}
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 a := mem.dynamic_arena_allocator(&arena)
 for row, i in ig.ROWS {
  if family.operations[i].id != row.name || family.social.operations[i].name != row.name ||
     ig.resolve(row.name) != row.id {return false}
  args, split := strings.split(row.example, " ", a)
  if split != nil || len(args) <= 3 {return false}
  command, parsed := ig.parse(args[3:])
  if !parsed || command.operation != row.id {return false}
 }
 return true
}

@(private)
instagram_local_diagnose :: proc(h: ^Instagram_Local) -> bool {
 if !instagram_local_live(h) {return false}
 for kind in Instagram_Pin {
  key: [32]u8
  public: ed25519.Public_Key
  if !h.read_pin(h, kind, &key) || !ed25519.public_key_set_bytes(&public, key[:]) {return false}
 }
 return true
}
