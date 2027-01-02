#+test
package main

import "core:crypto/ed25519"
import "core:crypto/hmac"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import ig "../../connectors/instagram"
import host "../../connectors/instagram/host"
import spec "../../connectors/instagram/spec"
import store "../../connectors/intentstore"
import sa "../../connectors/socialauth"
import secret "../../connectors/secret"
import soc "../../connectors/soceffects"
import transport "../../connectors/transport"

@(private)
Instagram_Test_Home :: struct {
 path: [4096]u8,
 size: int,
 now: i64,
}

@(private)
instagram_test_home :: proc(t: ^testing.T, fixture: ^Instagram_Test_Home, a: mem.Allocator) -> bool {
 root := os.get_env("TMPDIR", a)
 defer delete(root, a)
 if !testing.expect(t, root != "" && len(root) < 3900, "use a private coordinator TMPDIR") {return false}
 raw: [4096]u8
 template := fmt.bprintf(raw[:len(raw)-1], "%s/instagram.XXXXXXXX", root)
 name := posix.mkdtemp(raw_data(raw[:]))
 if !testing.expect(t, len(template) != 0 && name != nil) {return false}
 fixture.size = len(string(name))
 if !testing.expect(t, posix.realpath(name, raw_data(fixture.path[:])) != nil) {
  _ = os.remove_all(string(name))
  return false
 }
 fixture.size = len(string(cstring(&fixture.path[0])))
 fixture.now = time.time_to_unix(time.now())
 fd, status := approot.open(string(fixture.path[:fixture.size]), .App, true)
 if !testing.expect_value(t, status, approot.Status.Ready) {return false}
 app := posix.FD(fd)
 dir := ig.private_dir(app, "instagram", true)
 ok := testing.expect(t, dir >= 0)
 if ok {
  inputs := ig.private_dir(dir, "inputs", true)
  ok = testing.expect(t, inputs >= 0 && posix.close(inputs) == .OK)
  pins := ig.private_dir(dir, "test-pins", true)
  if testing.expect(t, pins >= 0) {
   for kind in Instagram_Pin {
    key: ed25519.Private_Key
    public: ed25519.Public_Key
    bytes: soc.Digest
    if !instagram_test_key(kind, &key) {ok = false; break}
    ed25519.public_key_set_priv(&public, &key)
    ed25519.private_key_clear(&key)
    ed25519.public_key_bytes(&public, bytes[:])
    if store.create_once(pins, instagram_test_pin_name(kind), bytes[:]) != .Durable {ok = false; break}
   }
   ok = (posix.close(pins) == .OK) && ok
  } else {ok = false}
  ok = (posix.close(dir) == .OK) && ok
 }
 return testing.expect(t, posix.close(app) == .OK && ok)
}

@(private)
instagram_test_pin_name :: proc(kind: Instagram_Pin) -> cstring {
 names := [Instagram_Pin]cstring{.Credential = "credential.pub", .Features = "features.pub", .Progress = "progress.pub"}
 return names[kind]
}

@(private)
instagram_test_pin :: proc(h: ^Instagram_Local, kind: Instagram_Pin, key: ^soc.Digest) -> bool {
 dir := ig.private_dir(h.dir, "test-pins")
 if dir < 0 {return false}
 bytes, read := ig.read_private(dir, instagram_test_pin_name(kind), key[:])
 same := ig.directory_current(h.dir, dir, "test-pins")
 return posix.close(dir) == .OK && read && same && len(bytes) == len(key)
}

@(private)
instagram_test_key :: proc(kind: Instagram_Pin, key: ^ed25519.Private_Key) -> bool {
 seed: [32]u8
 seed[0], seed[31] = 101, u8(kind)+7
 return ed25519.private_key_set_bytes(key, seed[:])
}

@(private)
instagram_test_open :: proc(t: ^testing.T, f: ^Instagram_Test_Home, env: ^host.Environment,
                             a: mem.Allocator, login: bool) -> bool {
 owned, copied := strings.clone(string(f.path[:f.size]), a)
 if !testing.expect(t, copied == nil) {return false}
 if !testing.expect(t, instagram_local_open_at(owned, nil, false, env, a, login, instagram_test_pin)) {return false}
 local := (^Instagram_Local)(env.user)
 local.auth_env.clock_ctx = f
 local.auth_env.now = proc(user: rawptr) -> i64 {return (^Instagram_Test_Home)(user).now}
 local.effects.wall_seconds = proc(user: rawptr) -> i64 {
  h := (^Instagram_Local)(user)
  return h.auth_env.now(h.auth_env.clock_ctx)
 }
 return true
}

@(private)
instagram_test_sign :: proc(kind: Instagram_Pin, buffer: []u8, used: int) -> ([]u8, bool) {
 if used <= 0 || used > len(buffer)-64 {return nil, false}
 key: ed25519.Private_Key
 if !instagram_test_key(kind, &key) {return nil, false}
 defer ed25519.private_key_clear(&key)
 ed25519.sign(&key, buffer[:used], buffer[used:used+64])
 return buffer[:used+64], true
}

// Generate fixture frames independently of the production record codecs.
@(private)
instagram_test_frame :: proc(out: []u8, at: ^int, value: []u8) {
 size := u64le(len(value))
 at^ += copy(out[at^:], ([^]u8)(&size)[:8])
 at^ += copy(out[at^:], value)
}

@(private)
instagram_test_text :: proc(out: []u8, at: ^int, value: string) {
 instagram_test_frame(out, at, transmute([]u8)value)
}

@(private)
instagram_test_number :: proc(out: []u8, at: ^int, value: u64) {
 integer := u64le(value)
 instagram_test_frame(out, at, ([^]u8)(&integer)[:8])
}

@(private)
instagram_test_attestation :: proc(out: []u8, policy, token: string, now: i64,
                                    expires: u64, kind: Instagram_Pin) -> ([]u8, bool) {
 policy_sha := ig.sha256(transmute([]u8)policy)
 token_sha := ig.sha256(transmute([]u8)token)
 n := 0
 instagram_test_text(out, &n, "noko.instagram.credential.v1")
 instagram_test_frame(out, &n, policy_sha[:])
 instagram_test_frame(out, &n, token_sha[:])
 instagram_test_number(out, &n, expires)
 instagram_test_number(out, &n, u64(now-1))
 instagram_test_number(out, &n, u64(now+600))
 return instagram_test_sign(kind, out, n)
}

@(private)
instagram_test_policy :: proc(h: ^Instagram_Local, profile: sa.Profile, origin: sa.Origin,
                               kind: sa.Credential_Kind, alias, issuer, scopes: string,
                               rights: []sa.Right, roots, targets: []string) -> sa.Policy {
 return {
  version = sa.POLICY_VERSION, profile = profile, origin = origin, credential = kind,
  account = alias, owner = h.auth_env.owner, issuer = issuer, subject = "123", client = "fixture-client",
  scopes = scopes, rights = rights, roots = roots, targets = targets,
  limits = {request_bytes = spec.UPLOAD_LIMIT, file_bytes = spec.UPLOAD_LIMIT,
            response_bytes = spec.REPLY_LIMIT, requests = 1, seconds = 120},
 }
}

@(private)
instagram_test_right :: proc(id: spec.ID) -> sa.Right {
 return {sa.Operation(id), spec.get(id).name}
}

@(private)
instagram_test_import :: proc(h: ^Instagram_Local, policy: sa.Policy, token, signed_token: string,
                               kind: Instagram_Pin) -> bool {
 canonical, encoded := sa.policy_encode(policy, ig.catalog, h.allocator)
 if encoded != .Ok {return false}
 defer delete(canonical, h.allocator)
 attest: [1024]u8
 signed, ok := instagram_test_attestation(attest[:], canonical, signed_token, h.auth_env.now(h.auth_env.clock_ctx), 0, kind)
 if !ok {return false}
 imports := ig.private_dir(h.dir, "imports", true)
 if imports < 0 {return false}
 name: [256]u8
 copy(name[:], policy.account)
 owned := ig.private_dir(imports, cstring(&name[0]), true)
 kept := owned >= 0
 if kept {
  kept = store.create_once(owned, "policy", transmute([]u8)canonical) == .Durable &&
         store.create_once(owned, "access", transmute([]u8)token) == .Durable &&
         store.create_once(owned, "expires-at", transmute([]u8)string("0\n")) == .Durable &&
         store.create_once(owned, "attestation", signed) == .Durable
  kept = (posix.close(owned) == .OK) && kept
 }
 return (posix.close(imports) == .OK) && kept
}

@(private)
instagram_test_login :: proc(env: ^host.Environment, alias, role: string) -> int {
 buffer: [128]u8
 code, _ := sa.run_auth(env.auth_env, .Instagram, {"login", "--account", alias, "--role", role},
                        buffer[:], env.private_login, env.user)
 return code
}

@(test)
instagram_private_signed_imports_and_lease :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 a := mem.dynamic_arena_allocator(&arena)
 fixture: Instagram_Test_Home
 defer if fixture.size != 0 {testing.expect(t, os.remove_all(string(fixture.path[:fixture.size])) == nil)}
 if !instagram_test_home(t, &fixture, a) {return}
 absent: host.Environment
 owned, err := strings.clone(string(fixture.path[:fixture.size]), a)
 if !testing.expect(t, err == nil) {return}
 opened := instagram_local_open_at(owned, nil, false, &absent, a, false, instagram_test_pin)
 if opened {_ = instagram_local_close(&absent)}
 if !testing.expect(t, !opened, "ordinary host cannot create credentials") {return}

 env: host.Environment
 if !instagram_test_open(t, &fixture, &env, a, true) {return}
 defer testing.expect(t, instagram_local_close(&env))
 h := (^Instagram_Local)(env.user)
 rows := [?]struct {
  profile: sa.Profile,
  origin: sa.Origin,
  kind: sa.Credential_Kind,
  alias, issuer, scopes: string,
  operation: spec.ID,
 }{
  {.Instagram_Facebook_Reader, .Facebook, .Bearer, "fr", "https://graph.facebook.com", "instagram_basic", .Media_List},
  {.Instagram_Facebook_Writer, .Facebook, .Bearer, "fw", "https://graph.facebook.com", "instagram_basic instagram_content_publish", .Upload},
  {.Instagram_Reader, .Instagram, .Bearer, "ir", "https://graph.instagram.com", "instagram_business_basic", .Media_List},
  {.Instagram_Writer, .Instagram, .Bearer, "iw", "https://graph.instagram.com", "instagram_business_basic instagram_business_content_publish", .Upload},
  {.Instagram_Writer, .Instagram_Upload, .Bearer, "up", "https://graph.instagram.com", "instagram_business_basic instagram_business_content_publish", .Upload},
  {.Instagram_OEmbed, .Facebook, .Application, "app", "https://graph.instagram.com", "", .OEmbed},
  {.Instagram_Webhook, .Instagram, .Webhook_Secret, "hook", "https://graph.instagram.com", "", .Challenge},
 }
 for row in rows {
  rights := [1]sa.Right{instagram_test_right(row.operation)}
  policy := instagram_test_policy(h, row.profile, row.origin, row.kind, row.alias,
   row.issuer, row.scopes, rights[:], {""}, {"123"})
  token_buffer: [128]u8
  token := fmt.bprintf(token_buffer[:], "fixture-%s-access", row.alias)
  if !testing.expect(t, instagram_test_import(h, policy, token, token, .Credential)) {return}
  if !testing.expect_value(t, instagram_test_login(&env, row.alias, sa.role_text(row.profile)), 0) {return}
  bound, status := sa.bind(env.auth_env, {profile = row.profile, origin = row.origin,
   credential = row.kind, account = row.alias, right = rights[0], grant = rights[0],
   target = "123", limits = {requests = 1, seconds = 120}}, a)
  defer sa.binding_destroy(&bound)
  if !testing.expect_value(t, status, auth.Status.Ok) {return}
  leased, acquired := sa.lease(env.auth_env, &bound)
  defer sa.lease_destroy(&leased)
  if !testing.expect_value(t, acquired, auth.Status.Ok) {return}
  testing.expect(t, env.verify_lease(env.user, &bound, &leased))
  wrong, copied := secret.make_secret("fixture-unattested", a)
  if !testing.expect(t, copied) {return}
  defer secret.destroy(&wrong)
  substituted := sa.Lease{value = {access = wrong}}
  testing.expect(t, !env.verify_lease(env.user, &bound, &substituted))
 }
 for alias in ([3]string{"wrong-token", "wrong-key", "wrong-scope"}) {
  rights := [1]sa.Right{instagram_test_right(.Media_List)}
  policy := instagram_test_policy(h, .Instagram_Reader, .Instagram, .Bearer, alias,
   "https://graph.instagram.com", "instagram_business_basic" if alias != "wrong-scope" else "bogus",
   rights[:], {""}, {"123"})
  token := "fixture-actual"
  if !testing.expect(t, instagram_test_import(h, policy, token,
   "fixture-signed" if alias == "wrong-token" else token, .Features if alias == "wrong-key" else .Credential)) {return}
  testing.expect_value(t, instagram_test_login(&env, alias, "reader"), 1)
  absent, state := sa.observe(env.auth_env, .Instagram_Reader, alias)
  defer auth.summary_destroy(&absent)
  testing.expect_value(t, state, auth.Status.Absent)
 }
 summary, inspected := sa.observe(env.auth_env, .Instagram_Reader, "ir")
 defer auth.summary_destroy(&summary)
 if !testing.expect_value(t, inspected, auth.Status.Ok) {return}
 verified := ig.private_dir(h.dir, "verified")
 if !testing.expect(t, verified >= 0) {return}
 leaf: [130]u8
 policy_hash := ig.sha256(transmute([]u8)summary.policy)
 access_hash := ig.sha256(transmute([]u8)string("fixture-ir-access"))
 removed := posix.unlinkat(verified, instagram_verified_leaf(leaf[:], policy_hash, access_hash), {}) == .OK
 if !testing.expect(t, posix.close(verified) == .OK && removed) {return}
 // Even if a regression skips the attestation check, this fixture cannot dial.
 no_network := transport.Test_Setup{resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
 h.effects.test_transport = &no_network
 command, parsed := spec.parse({"media.list", "--account", "ir", "--grant", "media.list", "--login", "instagram", "--target-account", "123"})
 if !testing.expect(t, parsed) {return}
 result := host.execute(&env, command, {}, {}, nil, a)
 testing.expect_value(t, result.code, 4)

}

@(private, thread_local)
instagram_test_pipe_fd: posix.FD

@(private)
instagram_test_challenge :: proc(user: rawptr, command: spec.Command, binding: ^sa.Binding) -> (string, secret.Secret, bool) {
 return instagram_challenge_from((^Instagram_Local)(user), instagram_test_pipe_fd, command, binding)
}

@(test)
instagram_private_webhook_challenge_and_decode :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 a := mem.dynamic_arena_allocator(&arena)
 fixture: Instagram_Test_Home
 defer if fixture.size != 0 {testing.expect(t, os.remove_all(string(fixture.path[:fixture.size])) == nil)}
 if !instagram_test_home(t, &fixture, a) {return}
 env: host.Environment
 if !instagram_test_open(t, &fixture, &env, a, true) {return}
 defer testing.expect(t, instagram_local_close(&env))
 h := (^Instagram_Local)(env.user)
 secret_challenge :: "fixture-challenge-secret"
 secret_decode :: "fixture-signature-secret"
 verify_right := [1]sa.Right{instagram_test_right(.Challenge)}
 decode_right := [1]sa.Right{instagram_test_right(.Decode)}
 policy := instagram_test_policy(h, .Instagram_Webhook, .Instagram, .Webhook_Secret, "challenge",
  "https://graph.instagram.com", "", verify_right[:], {""}, {"123"})
 if !testing.expect(t, instagram_test_import(h, policy, secret_challenge, secret_challenge, .Credential)) {return}
 if !testing.expect_value(t, instagram_test_login(&env, "challenge", "webhook"), 0) {return}
 policy.account, policy.rights, policy.roots = "decode", decode_right[:], {h.root_name}
 if !testing.expect(t, instagram_test_import(h, policy, secret_decode, secret_decode, .Credential)) {return}
 if !testing.expect_value(t, instagram_test_login(&env, "decode", "webhook"), 0) {return}
 command, parsed := spec.parse({"webhooks.challenge", "--account", "challenge", "--grant", "webhooks.challenge",
  "--login", "instagram", "--target-account", "123", "--mode", "subscribe"})
 if !testing.expect(t, parsed) {return}
 env.private_challenge = instagram_test_challenge
 good :: `{"account":"challenge","login":"instagram","targetAccount":"123","mode":"subscribe","challenge":"fixture-echo","presentedToken":"fixture-challenge-secret"}`
 for input, i in ([5]string{
  good,
  `{"account":"wrong","login":"instagram","targetAccount":"123","mode":"subscribe","challenge":"fixture-echo","presentedToken":"fixture-challenge-secret"}`,
  `{"account":"challenge","login":"instagram","targetAccount":"123","mode":"subscribe","challenge":"fixture-echo","presentedToken":"fixture-signature-secret"}`,
  `{"account":"challenge","account":"challenge","login":"instagram","targetAccount":"123","mode":"subscribe","challenge":"fixture-echo","presentedToken":"fixture-challenge-secret"}`,
  good[:len(good)-1],
 }) {
  h.challenge_seen = false
  var: [2]posix.FD
  if !testing.expect(t, posix.pipe(&var) == .OK) {return}
  instagram_test_pipe_fd = var[0]
  wrote := store.write_all(var[1], transmute([]u8)input)
  closed := posix.close(var[1]) == .OK
  if !testing.expect(t, wrote && closed) {_ = posix.close(var[0]); return}
  output: [4096]u8
  result := host.execute(&env, command, {}, {}, output[:], a)
  is_closed := posix.fcntl(var[0], .GETFD) < 0
  if !is_closed {_ = posix.close(var[0])}
  testing.expect(t, is_closed)
  if i == 0 {
   testing.expect_value(t, result.code, 0)
   testing.expect_value(t, string(output[:result.written]), "fixture-echo")
  } else {
   testing.expect(t, result.code != 0)
   testing.expect_value(t, result.written, 0)
  }
 }

 h.challenge_seen = false
 instagram_test_pipe_fd = -1
 denied := host.execute(&env, command, {}, {}, nil, a)
 testing.expect(t, denied.code != 0 && denied.written == 0)
 stalled: [2]posix.FD
 if !testing.expect(t, posix.pipe(&stalled) == .OK) {return}
 original_deadline := h.deadline
 h.deadline = time.tick_add(time.tick_now(), 20*time.Millisecond)
 _, presented, within := instagram_challenge_pipe(h, stalled[0], command, "123")
 secret.destroy(&presented)
 h.deadline = original_deadline
 testing.expect(t, !within && posix.fcntl(stalled[0], .GETFD) < 0)
 testing.expect(t, posix.close(stalled[1]) == .OK)

 raw :: `{"changes":[{"field":"story_insights","value":{"future":"kept"},"extra":7}]}`
 if !testing.expect_value(t, store.create_once(h.input, "story", transmute([]u8)string(raw)), store.Publication.Durable) {return}
 mac: hmac.Context
 hmac.init(&mac, .SHA256, transmute([]u8)string(secret_decode))
 hmac.update(&mac, transmute([]u8)string(raw))
 digest: soc.Digest
 hmac.final(&mac, digest[:])
 signature_buffer: [72]u8
 signature := string(ig.record_leaf(signature_buffer[:], "sha256=", digest[:]))
 decode, valid := spec.parse({"webhooks.decode", "--account", "decode", "--grant", "webhooks.decode", "--login", "instagram",
  "--target-account", "123", "--input", "story", "--body-grant", "story", "--signature", signature})
 if !testing.expect(t, valid) {return}
 output: [4096]u8
 result := host.execute(&env, decode, {}, {}, output[:], a)
 testing.expect_value(t, result.code, 0)
 testing.expect(t, strings.contains(string(output[:result.written]), `"additional_fields":{"extra":7}`))
 changed :: `{"changes":[{"field":"story_insights","value":{"future":"Kept"},"extra":7}]}`
 removed := posix.unlinkat(h.input, "story", {}) == .OK
 if !testing.expect(t, removed && instagram_test_input(h, "story", changed)) {return}
 result = host.execute(&env, decode, {}, {}, output[:], a)
 testing.expect(t, result.code != 0 && result.written == 0)

}

@(test)
instagram_direct_vocabulary :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 a := mem.dynamic_arena_allocator(&arena)
 testing.expect(t, instagram_local_catalog_valid())
 for alias in spec.ALIASES {
  row := spec.get(alias.id)
  words, err := strings.split(row.example, " ", a)
  if !testing.expect(t, err == nil && len(words) > 4) {return}
  args: [48]string
  if !testing.expect(t, len(alias.words)+len(words)-4 <= len(args)) {return}
  n := copy(args[:], alias.words)
  n += copy(args[n:], words[4:])
  parsed, valid := spec.parse(args[:n])
  testing.expect(t, valid && parsed.operation == row.id)
 }
 for selector in ([2][]string{{"publish.upload"}, {"publish", "upload"}}) {
  _, valid := spec.parse(selector)
  testing.expect(t, !valid)
 }
}
