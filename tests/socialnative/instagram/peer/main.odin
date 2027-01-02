// End-to-end external driver for the native Instagram host. The peer may only
// resolve through an explicitly supplied loopback fixture configuration.
package main

import "core:crypto/cert_store"
import "core:crypto/hash"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import ig "../../../../odin/connectors/instagram"
import host "../../../../odin/connectors/instagram/host"
import spec "../../../../odin/connectors/instagram/spec"
import writer "../../../../odin/connectors/instagram/writer"
import auth "../../../../odin/connectors/auth"
import sa "../../../../odin/connectors/socialauth"
import secret "../../../../odin/connectors/secret"
import soc "../../../../odin/connectors/soceffects"
import store "../../../../odin/connectors/intentstore"
import transport "../../../../odin/connectors/transport"

fail :: proc(what: string) -> ! {
 fmt.eprintln(what)
 os.exit(1)
}

Fixture :: struct {dir: posix.FD, cut: string, effects: ^soc.Context}

payload :: proc(_: rawptr, root: posix.FD, file: soc.File_Ref, out: []u8) -> bool {
 if strings.contains(file.path, "/") || len(file.path) > 255 {return false}
 path: [256]u8
 copy(path[:], file.path)
 return store.read(root, cstring(&path[0]), out)
}

account :: proc(env: ^sa.Env, name, token, scopes: string, p: sa.Profile, audience: sa.Origin,
                ids: []spec.ID, root: string, credential := sa.Credential_Kind.Bearer) {
 rights: [len(spec.ROWS)]sa.Right
 for id, i in ids {rights[i] = {sa.Operation(id), spec.get(id).name}}
 slice.sort_by(rights[:len(ids)], proc(a, b: sa.Right) -> bool {return a.name < b.name})
 roots: []string = {""}
 if root != "" {roots = []string{"", root}}
 policy := sa.Policy{
  version = sa.POLICY_VERSION, profile = p, origin = audience, credential = credential,
  account = name, owner = env.owner, issuer = "fixture-meta", subject = "123", client = "fixture-client",
  scopes = scopes, rights = rights[:len(ids)], roots = roots, targets = {"123", "15"},
  limits = {request_bytes = spec.UPLOAD_LIMIT, response_bytes = spec.REPLY_LIMIT,
   file_bytes = spec.UPLOAD_LIMIT, requests = 1, seconds = 120},
 }
 value, made := secret.make_secret(token)
 if !made {fail("make fixture secret")}
 defer secret.destroy(&value)
 summary, seen := sa.observe(env, p, name)
 defer auth.summary_destroy(&summary)
 if seen == .Ok {return}
 if seen != .Absent {fail("observe fixture")}
 grant := auth.Grant{subject = policy.subject, client_id = policy.client, scopes = scopes,
  access = value, expires_at = 2000}
 _, logged := sa.login(env, policy, grant, auth.Observed{summary.state, summary.generation, summary.login})
 if logged != .Ok {fail("login fixture")}
}

main :: proc() {
 if len(os.args) < 6 {fail("fixture arguments")}
 command, valid := spec.parse(os.args[5:])
 if !valid {fmt.println("2 Invalid"); return}
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 a := mem.dynamic_arena_allocator(&arena)
 path, path_err := strings.clone_to_cstring(os.args[1], a)
 if path_err != nil {fail("fixture store path")}
 dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
 if !store.private_directory(dir) {fail("fixture directory")}
 defer if posix.close(dir) != .OK {fail("close fixture directory")}
 credentials, path_join := strings.concatenate({os.args[1], "/credentials"}, a)
 if path_join != nil {fail("fixture auth path")}
 database, opened := auth.open(credentials, true)
 if opened != .Ok {fail("fixture auth store")}
 defer auth.close(&database)
 deadline := time.tick_add(time.tick_now(), 15*time.Second)
 fixture := Fixture{dir = dir, cut = os.args[4]}
 always :: proc(_: rawptr) -> bool {return true}
 clock :: proc(_: rawptr) -> i64 {return 1000}
 env := sa.Env{
  store = &database, owner = "fixture-owner", catalog = ig.catalog, scopes_allow = ig.scopes_allow,
  now = clock, gate = {ctx = &fixture, live = always, active = always, deadline = deadline},
  provider = {verify = proc(_: rawptr, expected: sa.Identity, _: sa.Credential_Kind, token: secret.Secret, expiry: i64) -> bool {
   return expected.issuer == "fixture-meta" && expected.client == "fixture-client" &&
          expected.subject == "123" && strings.has_prefix(secret.expose(token), "synthetic-") && expiry == 2000
  }},
 }
 account(&env, "fb", "synthetic-facebook", "instagram_basic instagram_manage_messages pages_manage_metadata",
  .Instagram_Facebook_Reader, .Facebook, {.Account, .Media_List, .Messages_List, .OEmbed}, os.args[1])
 account(&env, "ir", "synthetic-reader", "instagram_business_basic",
  .Instagram_Reader, .Instagram, {.Account, .Media_List, .Business_Discovery, .OEmbed}, os.args[1])
 account(&env, "iw", "synthetic-writer",
  "instagram_business_basic instagram_business_content_publish instagram_business_manage_messages",
  .Instagram_Writer, .Instagram, {.Create, .Publish, .Upload, .Subscribe, .Unsubscribe}, os.args[1])
 account(&env, "up", "synthetic-upload", "instagram_business_basic instagram_business_content_publish",
  .Instagram_Writer, .Instagram_Upload, {.Upload}, os.args[1])
 account(&env, "app", "synthetic-facebook", "", .Instagram_OEmbed, .Facebook, {.OEmbed}, os.args[1], .Application)
 port, port_ok := strconv.parse_u64(os.args[3], 10)
 if !port_ok || port == 0 || port > 65535 {fail("fixture port")}
 ca, err := os.read_entire_file(os.args[2], a)
 if err != nil {fail("fixture certificate")}
 roots: cert_store.Store
 cert_store.init(&roots)
 defer cert_store.destroy(&roots)
 if cert_store.append_pem(&roots, ca) != nil {fail("parse fixture certificate")}
 grants := [3]transport.Test_Grant{
  {host = "graph.facebook.com", address = {127, 0, 0, 1}, port = u16(port)},
  {host = "graph.instagram.com", address = {127, 0, 0, 1}, port = u16(port)},
  {host = "rupload.facebook.com", address = {127, 0, 0, 1}, port = u16(port)},
 }
 network := transport.Test_Setup{grants = grants[:], roots = &roots,
  resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
 key := ig.digest("synthetic", "instagram journal key")
 effects := soc.Context{
  user = &fixture, dir = dir, key = &key, deadline = deadline, live = always, wall_seconds = clock,
  test_transport = &network,
  authorize = proc(_: rawptr, request: soc.Authorization) -> bool {
   return request.access.family == .Instagram && (request.http_authority == "" || request.http_authority == "graph.instagram.com" ||
    request.http_authority == "graph.facebook.com" || request.http_authority == "rupload.facebook.com")
  },
  fault = proc(user: rawptr, point: soc.Fault, phase: u32) -> bool {
   return !((^Fixture)(user).cut == "lost" && point == .After_Wire && phase == 1)
  },
 }
 fixture.effects = &effects
 native := host.Environment{auth_env = &env, effects = &effects, root = dir, root_name = os.args[1],
  user = &fixture, read_file = payload,
  features = proc(_: rawptr, _: ^sa.Binding) -> host.Capabilities {return {oembed = true}}}
 if fixture.cut == "offset-proof" {native.prior = offset_proof}
 out, alloc_err := make([]u8, spec.REPLY_LIMIT, a)
 if alloc_err != nil {fail("fixture output")}
 result := host.execute(&native, command, {}, {}, out, a)
 fmt.printf("%d %v\n", result.code, result.outcome.category)
 if result.written != 0 {fmt.print(string(out[:result.written]))}
}

// The scoped peer supplies independent progress for this one synthetic
// session. The production writer pins and compares the actual file and
// commits the remainder to its own shared approval and submission.
offset_proof :: proc(user: rawptr, command: spec.Command, access: soc.Access, generation: soc.Digest,
                     intent: soc.Intent_ID) -> (writer.Predecessor, bool) {
 fixture := (^Fixture)(user)
 _, _, values, _ := spec.parts(command.operands)
 fixed_id := soc.Intent_ID{0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88,
                           0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88}
 uri :: "https://rupload.facebook.com/ig-api-upload/v26.0/654"
 if command.operation != .Upload || values.values[.Creation_Id] != "654" ||
    values.values[.Uri] != uri || values.values[.Offset] != "3" || intent != fixed_id {return {}, false}
 ref, matched := soc.file_preview(fixture.effects, access, fixture.dir, "offset-video", 8, context.allocator)
 digest: soc.Digest
 hash.hash_string_to_buffer(.SHA256, "abcdefgh", digest[:])
 if matched != .Complete || ref.digest != digest || ref.length != 8 {return {}, false}
 return {intent = intent, owner = access.owner, generation = generation, operation = .Upload,
  container = "654", session = uri, file = ref, acknowledged = 3, resumable = true, complete = true}, true
}
