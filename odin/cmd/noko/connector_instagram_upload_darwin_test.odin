#+test
package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import ig "../../connectors/instagram"
import host "../../connectors/instagram/host"
import spec "../../connectors/instagram/spec"
import writer "../../connectors/instagram/writer"
import store "../../connectors/intentstore"
import sa "../../connectors/socialauth"
import soc "../../connectors/soceffects"
import transport "../../connectors/transport"

@(private)
Instagram_Test_Approval :: struct {intent, confirm: string}

@(private)
instagram_test_command :: proc(operation, account: string, operands: []string) -> (spec.Command, bool) {
 args: [48]string
 n := copy(args[:], {operation, "--account", account, "--grant", operation,
                     "--login", "instagram", "--account-id", "123"})
 if len(operands) > len(args)-n {return {}, false}
 n += copy(args[n:], operands)
 return spec.parse(args[:n])
}

@(private)
instagram_test_preview :: proc(t: ^testing.T, env: ^host.Environment, operation, account: string,
                                operands: []string, snapshot: soc.Digest,
                                a: mem.Allocator) -> (Instagram_Test_Approval, bool) {
 args: [40]string
 if len(operands) >= len(args) {return {}, false}
 n := copy(args[:], operands)
 args[n] = "--plan"
 command, parsed := instagram_test_command(operation, account, args[:n+1])
 if !testing.expect(t, parsed) {return {}, false}
 out: [4096]u8
 result := host.execute(env, command, snapshot, {}, out[:], a)
 if !testing.expect_value(t, result.code, 0) {return {}, false}
 root, valid := soc.decode_json(string(out[:result.written]), soc.json_bounds(len(out)), a)
 if !testing.expect_value(t, valid, soc.JSON_Result.Valid) {return {}, false}
 id, id_ok := soc.json_member(root, "intent")
 confirm, confirm_ok := soc.json_member(root, "confirm")
 if !testing.expect(t, id_ok && confirm_ok && spec.hex_text(id.text, 32) && spec.hex_text(confirm.text, 64)) {
  return {}, false
 }
 return {id.text, confirm.text}, true
}

@(private)
instagram_test_apply :: proc(operation, account: string, operands: []string,
                              approval: Instagram_Test_Approval) -> (spec.Command, bool) {
 args: [40]string
 if len(operands) > len(args)-5 {return {}, false}
 n := copy(args[:], operands)
 n += copy(args[n:], {"--apply", approval.intent, "--confirm", approval.confirm, "--yes"})
 return instagram_test_command(operation, account, args[:n])
}

@(private)
instagram_test_progress_record :: proc(t: ^testing.T, h: ^Instagram_Local, id_text: string,
                                        offset: u64, audit_text: string, cutoff: i64) -> bool {
 id: soc.Intent_ID
 if !testing.expect(t, writer.decode_hex(id[:], id_text)) {return false}
 metadata_bytes: [32768]u8
 claim_bytes: [soc.ATTEMPT_BYTES+128]u8
 leaf: [64]u8
 metadata, md_ok := ig.read_private(h.dir, ig.record_leaf(leaf[:], "upload-v1-", id[:]), metadata_bytes[:])
 claim, cl_ok := ig.read_private(h.dir, ig.record_leaf(leaf[:], "upload-claim-v1-", id[:]), claim_bytes[:])
 if !testing.expect(t, md_ok && cl_ok && len(metadata) > 32 && len(claim) > 32) {return false}
 m := ig.sha256(metadata[:len(metadata)-32])
 tuple := ig.Record_Decoder{remaining = claim[:len(claim)-32]}
 if !testing.expect_value(t, string(ig.take_field(&tuple)), "noko.instagram.upload-claim.v1") {return false}
 if !testing.expect_value(t, ig.take_digest(&tuple), m) {return false}
 attempt_bytes := ig.take_field(&tuple)
 attempt, decoded := soc.attempt_decode(attempt_bytes)
 if !testing.expect(t, decoded && ig.record_done(tuple) && attempt.intent == id && attempt.family == .Instagram &&
    attempt.operation == 41 && attempt.ordinal == 1) {return false}
 d := ig.sha256(attempt_bytes)
 audit := ig.sha256(transmute([]u8)audit_text)
 now := h.auth_env.now(h.auth_env.clock_ctx)
 signed_buffer: [1024]u8
 n := 0
 instagram_test_text(signed_buffer[:], &n, "noko.instagram.progress.v1")
 instagram_test_frame(signed_buffer[:], &n, d[:])
 instagram_test_frame(signed_buffer[:], &n, m[:])
 instagram_test_number(signed_buffer[:], &n, offset)
 instagram_test_text(signed_buffer[:], &n, "settledPrefix")
 instagram_test_frame(signed_buffer[:], &n, audit[:])
 instagram_test_number(signed_buffer[:], &n, u64(now))
 instagram_test_number(signed_buffer[:], &n, u64(cutoff))
 signed, ok := instagram_test_sign(.Progress, signed_buffer[:], n)
 if !testing.expect(t, ok) {return false}
 dir := ig.private_dir(h.dir, "progress", true)
 if !testing.expect(t, dir >= 0) {return false}
 key: [65]u8
 kept := store.create_once(dir, ig.record_leaf(key[:], "", d[:]), signed) == .Durable
 return testing.expect(t, posix.close(dir) == .OK && kept)
}

@(private)
instagram_test_provider :: proc(t: ^testing.T, h: ^Instagram_Local, roots: ^cert_store.Store,
                                io: ^transport.Test_Setup, grants: []transport.Test_Grant,
                                a: mem.Allocator) -> bool {
 pem_path := os.get_env("NOKO_INSTAGRAM_TEST_PEM", a)
 port_text := os.get_env("NOKO_INSTAGRAM_TEST_PORT", a)
 defer delete(pem_path, a)
 defer delete(port_text, a)
 port, number := spec.decimal(port_text)
 if !testing.expect(t, number && port != 0 && port <= u64(max(u16)) && len(grants) == 3) {return false}
 pem, err := os.read_entire_file(pem_path, a)
 if !testing.expect(t, err == nil) {return false}
 defer delete(pem, a)
 if !testing.expect(t, cert_store.append_pem(roots, pem) == nil) {return false}
 names := [3]string{"graph.instagram.com", "graph.facebook.com", "rupload.facebook.com"}
 for &grant, i in grants {grant = {host = names[i], address = {127, 0, 0, 1}, port = u16(port)}}
 io^ = {grants = grants, roots = roots, resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
 h.effects.test_transport = io
 return true
}

@(private)
instagram_test_audit :: proc(t: ^testing.T, expected: string, a: mem.Allocator) -> (string, bool) {
 path := os.get_env("NOKO_INSTAGRAM_TEST_AUDIT", a)
 defer delete(path, a)
 bytes, err := os.read_entire_file(path, a)
 if !testing.expect(t, err == nil) {return "", false}
 audit := string(bytes)
 return audit, testing.expect(t, strings.contains(audit, expected))
}

@(private)
instagram_test_input :: proc(h: ^Instagram_Local, leaf: cstring, text: string) -> bool {
 return store.create_once(h.input, leaf, transmute([]u8)text) == .Durable
}

@(private)
Instagram_Test_Competing_Upload :: struct {
 env: ^host.Environment,
 command: spec.Command,
 allocator: mem.Allocator,
 entered: bool,
 result: host.Result,
}

@(private, thread_local)
instagram_competing_upload: ^Instagram_Test_Competing_Upload

@(private)
instagram_test_compete :: proc(_: rawptr, fault: soc.Fault, ordinal: u32) -> bool {
 race := instagram_competing_upload
 if race != nil && fault == .Before_Wire && ordinal == 1 && !race.entered {
  race.entered = true
  race.result = host.execute(race.env, race.command, {}, {}, nil, race.allocator)
 }
 return true
}

@(private)
instagram_test_damage :: proc(t: ^testing.T, h: ^Instagram_Local, env: ^host.Environment,
                               leaf: cstring, tail: spec.Command, a: mem.Allocator) -> bool {
 backup :: cstring("fixture-original")
 if !testing.expect(t, posix.renameat(h.dir, leaf, h.dir, backup) == .OK) {return false}
 denied_missing := host.execute(env, tail, {}, {}, nil, a).code != 0
 damaged := store.create_once(h.dir, leaf, transmute([]u8)string("damaged")) == .Durable
 denied_damaged := damaged && host.execute(env, tail, {}, {}, nil, a).code != 0
 removed := !damaged || posix.unlinkat(h.dir, leaf, {}) == .OK
 restored := posix.renameat(h.dir, backup, h.dir, leaf) == .OK
 return testing.expect(t, denied_missing && denied_damaged && removed && restored)
}

// Register live loopback cases only with the private TLS fixture.
when #config(NOKO_INSTAGRAM_TLS_TEST, false) {
	@(test)
	instagram_private_upload_continuation :: proc(t: ^testing.T) {
		exercise_instagram_private_upload_continuation(t)
	}
	@(test)
	instagram_private_upload_range_boundaries :: proc(t: ^testing.T) {
		exercise_instagram_private_upload_range_boundaries(t)
	}
}

@(private = "file")
exercise_instagram_private_upload_continuation :: proc(t: ^testing.T) {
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
 roots: cert_store.Store
 cert_store.init(&roots)
 defer cert_store.destroy(&roots)
 transport_setup: transport.Test_Setup
 grants: [3]transport.Test_Grant
 if !instagram_test_provider(t, h, &roots, &transport_setup, grants[:], a) {return}
 scopes :: "instagram_business_basic instagram_business_content_publish instagram_business_manage_messages"
 issuer :: "https://graph.instagram.com"
 rights := [?]sa.Right{instagram_test_right(.Create), instagram_test_right(.Publish),
  instagram_test_right(.Unsubscribe), instagram_test_right(.Subscribe), instagram_test_right(.Upload)}
 writer_policy := instagram_test_policy(h, .Instagram_Writer, .Instagram, .Bearer, "iw", issuer, scopes, rights[:],
  {"", h.root_name}, {"123"})
 upload_policy := instagram_test_policy(h, .Instagram_Writer, .Instagram_Upload, .Bearer, "up", issuer, scopes, rights[len(rights)-1:],
  {"", h.root_name}, {"123"})
 if !testing.expect(t, instagram_test_import(h, writer_policy, "fixture-writer", "fixture-writer", .Credential) &&
    instagram_test_import(h, upload_policy, "fixture-upload", "fixture-upload", .Credential)) {return}
 if !testing.expect(t, instagram_test_login(&env, "iw", "writer") == 0 &&
    instagram_test_login(&env, "up", "writer") == 0) {return}
 if !testing.expect(t, instagram_test_input(h, "create", `{"media_type":"REELS","upload_type":"resumable"}`) &&
    instagram_test_input(h, "video", "abcdefgh") &&
    instagram_test_input(h, "publish", `{"creation_id":"456"}`)) {return}
 create := [?]string{"--input", "create", "--read-grant", "create"}
 creation, created := instagram_test_preview(t, &env, "publish.create", "iw", create[:], {}, a)
 if !created {return}
 create_apply, parsed := instagram_test_apply("publish.create", "iw", create[:], creation)
 if !testing.expect(t, parsed) {return}
 out: [4096]u8
 result := host.execute(&env, create_apply, {}, {}, out[:], a)
 if !testing.expect_value(t, result.outcome.category, soc.Category.Complete) {return}
 session :: "https://rupload.facebook.com/ig-api-upload/v26.0/456"
 if !testing.expect(t, strings.contains(string(out[:result.written]), session)) {return}

 upload := [?]string{"--input", "video", "--read-grant", "video", "--creation-id", "456", "--uri", session,
  "--offset", "0", "--predecessor", creation.intent, "--upload-account", "up",
  "--reader-account", "iw", "--reader-grant", "publish.create"}
 first, planned := instagram_test_preview(t, &env, "upload", "iw", upload[:], {}, a)
 if !planned {return}
 start, valid := instagram_test_apply("upload", "iw", upload[:], first)
 if !testing.expect(t, valid) {return}
 result = host.execute(&env, start, {}, {}, out[:], a)
 if !testing.expect_value(t, result.outcome.category, soc.Category.Unknown) {return}
 first_audit, observed := instagram_test_audit(t, "0 8 8 abc settled", a)
 if !observed {return}
 // A newly opened local host must use durable claim and progress files.
 if !testing.expect(t, instagram_local_close(&env)) || !instagram_test_open(t, &fixture, &env, a, false) {return}
 h = (^Instagram_Local)(env.user)
 h.effects.test_transport = &transport_setup
 upload[9], upload[11], upload[17] = "3", first.intent, "upload"
 tail_args: [19]string
 copy(tail_args[:], upload[:])
 tail_args[18] = "--plan"
 missing, missing_parsed := instagram_test_command("upload", "iw", tail_args[:])
 if !testing.expect(t, missing_parsed) {return}
 testing.expect(t, host.execute(&env, missing, {}, {}, out[:], a).code != 0)
 publish := [?]string{"--input", "publish", "--read-grant", "publish", "--creation-id", "456",
  "--predecessor", first.intent, "--reader-account", "iw", "--reader-grant", "upload", "--plan"}
 unfinished, check := instagram_test_command("publish.publish", "iw", publish[:])
 if !testing.expect(t, check) {return}
 testing.expect(t, host.execute(&env, unfinished, {}, {}, out[:], a).code != 0)
 if !instagram_test_progress_record(t, h, first.intent, 3, first_audit, fixture.now+30) {return}
 prior_id: soc.Intent_ID
 if !testing.expect(t, writer.decode_hex(prior_id[:], first.intent)) {return}
 for prefix in ([2]string{"upload-v1-", "upload-claim-v1-"}) {
  name: [64]u8
  if !instagram_test_damage(t, h, &env, ig.record_leaf(name[:], prefix, prior_id[:]), missing, a) {return}
 }
 fixture.now += 30
 testing.expect(t, host.execute(&env, missing, {}, {}, out[:], a).code != 0)
 fixture.now -= 30

 wrong := tail_args
 wrong[9] = "8"
 eof, eof_ok := instagram_test_command("upload", "iw", wrong[:])
 if !testing.expect(t, eof_ok) {return}
 testing.expect(t, host.execute(&env, eof, {}, {}, out[:], a).code != 0)
 wrong[9], wrong[13] = "3", "iw"
 _, duplicate_alias := instagram_test_command("upload", "iw", wrong[:])
 testing.expect(t, !duplicate_alias)
 wrong = tail_args
 wrong[7] = "https://rupload.facebook.com/ig-api-upload/v26.0/457"
 swapped, good_swap := instagram_test_command("upload", "iw", wrong[:])
 if !testing.expect(t, good_swap) {return}
 testing.expect(t, host.execute(&env, swapped, {}, {}, out[:], a).code != 0)

 snapshot := ig.digest("fixture saved snapshot")
 tail, tail_ok := instagram_test_preview(t, &env, "upload", "iw", upload[:], snapshot, a)
 if !tail_ok {return}
 competing, competitor_ok := instagram_test_preview(t, &env, "upload", "iw", upload[:], {}, a)
 if !competitor_ok {return}
 tail_apply, tail_apply_parsed := instagram_test_apply("upload", "iw", upload[:], tail)
 if !testing.expect(t, tail_apply_parsed) {return}
 launch, bound := host.bind(&env, tail_apply, snapshot, true, a)
 if !testing.expect(t, bound && launch != {}) {return}
 competitor, competitor_parsed := instagram_test_apply("upload", "iw", upload[:], competing)
 if !testing.expect(t, competitor_parsed) {return}
 race := Instagram_Test_Competing_Upload{env = &env, command = competitor, allocator = a}
 {
  // lifetime: the fault hook synchronously interleaves the second apply
  // after the original tail has claimed the action and before its send.
  instagram_competing_upload = &race
  h.effects.fault = instagram_test_compete
  defer {
   h.effects.fault = nil
   instagram_competing_upload = nil
  }
  result = host.execute(&env, tail_apply, snapshot, launch, out[:], a)
 }
 if !testing.expect_value(t, result.outcome.category, soc.Category.Unknown) {return}
 testing.expect(t, race.entered && race.result.code != 0)
 next_audit, tail_observed := instagram_test_audit(t, "3 8 5 de settled", a)
 if !tail_observed {return}

 upload[9], upload[11] = "5", tail.intent
 copy(tail_args[:len(upload)], upload[:])
 missing_next, missing_next_parsed := instagram_test_command("upload", "iw", tail_args[:])
 if !testing.expect(t, missing_next_parsed) {return}
 testing.expect(t, host.execute(&env, missing_next, {}, {}, out[:], a).code != 0)
 if !instagram_test_progress_record(t, h, tail.intent, 5, next_audit, fixture.now+30) {return}
 last, last_ok := instagram_test_preview(t, &env, "upload", "iw", upload[:], {}, a)
 if !last_ok {return}
 finish, finish_parsed := instagram_test_apply("upload", "iw", upload[:], last)
 if !testing.expect(t, finish_parsed) {return}
 result = host.execute(&env, finish, {}, {}, out[:], a)
 if !testing.expect_value(t, result.outcome.category, soc.Category.Complete) {return}
 testing.expect_value(t, result.outcome.acknowledged, u64(8))
 _, _ = instagram_test_audit(t, "5 8 3 fgh complete", a)

 publish[7] = last.intent
 final_preview, final_ok := instagram_test_preview(t, &env, "publish.publish", "iw", publish[:len(publish)-1], {}, a)
 if !final_ok {return}
 final_apply, final_parsed := instagram_test_apply("publish.publish", "iw", publish[:len(publish)-1], final_preview)
 if !testing.expect(t, final_parsed) {return}
 result = host.execute(&env, final_apply, {}, {}, out[:], a)
 testing.expect_value(t, result.outcome.category, soc.Category.Complete)

 fields := [?]string{"--field", "comments", "--field", "story_insights"}
 subscription, subscription_ready := instagram_test_preview(t, &env, "subscriptions.subscribe", "iw", fields[:], {}, a)
 if !subscription_ready {return}
 subscribe, subscribe_ok := instagram_test_apply("subscriptions.subscribe", "iw", fields[:], subscription)
 if !testing.expect(t, subscribe_ok) {return}
 result = host.execute(&env, subscribe, {}, {}, out[:], a)
 testing.expect_value(t, result.outcome.category, soc.Category.Complete)
 deletion, deletion_ready := instagram_test_preview(t, &env, "subscriptions.delete", "iw", {}, {}, a)
 if !deletion_ready {return}
 remove, remove_ok := instagram_test_apply("subscriptions.delete", "iw", {}, deletion)
 if !testing.expect(t, remove_ok) {return}
 result = host.execute(&env, remove, {}, {}, out[:], a)
 testing.expect_value(t, result.outcome.category, soc.Category.Complete)

 fixture.now += 31
 recovered, exact := host.bind(&env, tail_apply, snapshot, false, a)
 testing.expect(t, exact && recovered == launch)
 _, still_fresh := host.bind(&env, tail_apply, snapshot, true, a)
 testing.expect(t, !still_fresh)
 status, status_parsed := instagram_test_command("upload", "iw", {"--status", first.intent})
 if !testing.expect(t, status_parsed) {return}
 result = host.execute(&env, status, {}, {}, out[:], a)
 testing.expect_value(t, result.outcome.category, soc.Category.Unknown)
}
@(private = "file")
exercise_instagram_private_upload_range_boundaries :: proc(t: ^testing.T) {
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
 roots: cert_store.Store
 cert_store.init(&roots)
 defer cert_store.destroy(&roots)
 setup: transport.Test_Setup
 grants: [3]transport.Test_Grant
 if !instagram_test_provider(t, h, &roots, &setup, grants[:], a) {return}
 if !testing.expect(t, instagram_test_input(h, "create", `{"media_type":"REELS","upload_type":"resumable"}`) &&
    instagram_test_input(h, "publish-457", `{"creation_id":"457"}`)) {return}
 scopes :: "instagram_business_basic instagram_business_content_publish"
 issuer :: "https://graph.instagram.com"
 rights := [?]sa.Right{instagram_test_right(.Create), instagram_test_right(.Publish), instagram_test_right(.Upload)}
 fixtures := [?]struct {length: int, account, upload, container: string, leaf: cstring}{
  {65536, "writer-457", "upload-457", "457", "video-457"},
  {65537, "writer-458", "upload-458", "458", "video-458"},
 }
 for case_data in fixtures {
  writer_policy := instagram_test_policy(h, .Instagram_Writer, .Instagram, .Bearer, case_data.account,
   issuer, scopes, rights[:], {"", h.root_name}, {"123"})
  upload_policy := instagram_test_policy(h, .Instagram_Writer, .Instagram_Upload, .Bearer, case_data.upload,
   issuer, scopes, rights[2:], {"", h.root_name}, {"123"})
  if !testing.expect(t, instagram_test_import(h, writer_policy, case_data.account, case_data.account, .Credential) &&
     instagram_test_import(h, upload_policy, case_data.upload, case_data.upload, .Credential) &&
     instagram_test_login(&env, case_data.account, "writer") == 0 &&
     instagram_test_login(&env, case_data.upload, "writer") == 0) {return}
  data, created := make([]u8, case_data.length, a)
  if !testing.expect(t, created == nil) {return}
  for &byte, i in data {byte = u8(i%251)}
  if !testing.expect_value(t, store.create_once(h.input, case_data.leaf, data), store.Publication.Durable) {return}
  create := [?]string{"--input", "create", "--read-grant", "create"}
  preview, planned := instagram_test_preview(t, &env, "publish.create", case_data.account, create[:], {}, a)
  if !planned {return}
  apply, apply_ok := instagram_test_apply("publish.create", case_data.account, create[:], preview)
  if !testing.expect(t, apply_ok) {return}
  out: [4096]u8
  result := host.execute(&env, apply, {}, {}, out[:], a)
  if !testing.expect_value(t, result.outcome.category, soc.Category.Complete) {return}
  uri_buffer: [128]u8
  uri := fmt.bprintf(uri_buffer[:], "https://rupload.facebook.com/ig-api-upload/v26.0/%s", case_data.container)
  args := [?]string{"--input", string(case_data.leaf), "--read-grant", string(case_data.leaf),
   "--creation-id", case_data.container, "--uri", uri, "--offset", "0", "--predecessor", preview.intent,
   "--upload-account", case_data.upload, "--reader-account", case_data.account, "--reader-grant", "publish.create"}
  approved, upload_planned := instagram_test_preview(t, &env, "upload", case_data.account, args[:], {}, a)
  if !upload_planned {return}
  send, send_ok := instagram_test_apply("upload", case_data.account, args[:], approved)
  if !testing.expect(t, send_ok) {return}
  result = host.execute(&env, send, {}, {}, out[:], a)
  if !testing.expect_value(t, result.outcome.category, soc.Category.Complete) {return}
  testing.expect_value(t, result.outcome.acknowledged, u64(case_data.length))
  if case_data.container == "457" {
   publish := [?]string{"--input", "publish-457", "--read-grant", "publish-457", "--creation-id", "457",
    "--predecessor", approved.intent, "--reader-account", case_data.account, "--reader-grant", "upload"}
   approval, publish_ok := instagram_test_preview(t, &env, "publish.publish", case_data.account, publish[:], {}, a)
   if !publish_ok {return}
   publish_apply, parsed := instagram_test_apply("publish.publish", case_data.account, publish[:], approval)
   if !testing.expect(t, parsed) {return}
   result = host.execute(&env, publish_apply, {}, {}, out[:], a)
   testing.expect_value(t, result.outcome.category, soc.Category.Unknown)
   status, status_ok := instagram_test_command("publish.publish", case_data.account, {"--status", approval.intent})
   if !testing.expect(t, status_ok) {return}
   result = host.execute(&env, status, {}, {}, out[:], a)
   testing.expect_value(t, result.outcome.category, soc.Category.Unknown)
   result = host.execute(&env, publish_apply, {}, {}, out[:], a)
   testing.expect_value(t, result.outcome.category, soc.Category.Unknown)
  }
 }
}
