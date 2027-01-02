#+test
package main

import "core:crypto/cert_store"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import auth "../../connectors/auth"
import ig "../../connectors/instagram"
import host "../../connectors/instagram/host"
import spec "../../connectors/instagram/spec"
import store "../../connectors/intentstore"
import sa "../../connectors/socialauth"
import soc "../../connectors/soceffects"
import transport "../../connectors/transport"

@(private)
instagram_test_feature :: proc(h: ^Instagram_Local, account: string, profile: sa.Profile,
                               oembed, human: u64, until: i64, replace := false) -> bool {
 summary, st := sa.observe(&h.auth_env, profile, account)
 defer auth.summary_destroy(&summary)
 if st != .Ok {return false}
 binding: [17*1024]u8
 n := 0
 instagram_test_text(binding[:], &n, "noko.instagram.binding.v1")
 instagram_test_frame(binding[:], &n, summary.login[:])
 instagram_test_number(binding[:], &n, summary.generation)
 instagram_test_text(binding[:], &n, summary.subject)
 instagram_test_text(binding[:], &n, summary.policy)
 digest := ig.sha256(binding[:n])
 record: [512]u8
 n = 0
 instagram_test_text(record[:], &n, "noko.instagram.features.v1")
 instagram_test_frame(record[:], &n, digest[:])
 instagram_test_number(record[:], &n, oembed)
 instagram_test_number(record[:], &n, human)
 instagram_test_number(record[:], &n, 0)
 instagram_test_number(record[:], &n, u64(h.auth_env.now(h.auth_env.clock_ctx)-1))
 instagram_test_number(record[:], &n, u64(until))
 signed, valid := instagram_test_sign(.Features, record[:], n)
 if !valid {return false}
 dir := ig.private_dir(h.dir, "features", true)
 if dir < 0 {return false}
 leaf: [65]u8
 name := ig.record_leaf(leaf[:], "", digest[:])
 ok := (!replace || posix.unlinkat(dir, name, {}) == .OK) &&
       store.create_once(dir, name, signed) == .Durable
 return (posix.close(dir) == .OK) && ok
}

// Register live loopback cases only with the private TLS fixture.
when #config(NOKO_INSTAGRAM_TLS_TEST, false) {
	@(test)
	instagram_private_feature_binding :: proc(t: ^testing.T) {
		exercise_instagram_private_feature_binding(t)
	}
}

@(private = "file")
exercise_instagram_private_feature_binding :: proc(t: ^testing.T) {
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
 issuer :: "https://graph.instagram.com"
 read_rights := [?]sa.Right{instagram_test_right(.Media_List), instagram_test_right(.OEmbed)}
 reader := instagram_test_policy(h, .Instagram_Reader, .Instagram, .Bearer, "ir", issuer,
  "instagram_business_basic", read_rights[:], {""}, {"123"})
 app := instagram_test_policy(h, .Instagram_OEmbed, .Facebook, .Application, "app", issuer,
  "", read_rights[1:], {""}, {"123"})
 same := app
 same.account = "same"
 if !testing.expect(t, instagram_test_import(h, reader, "fixture-reader", "fixture-reader", .Credential) &&
    instagram_test_import(h, app, "fixture-app", "fixture-app", .Credential) &&
    instagram_test_import(h, same, "fixture-reader", "fixture-reader", .Credential)) {return}
 if !testing.expect(t, instagram_test_login(&env, "ir", "reader") == 0 &&
    instagram_test_login(&env, "app", "oembed") == 0 &&
    instagram_test_login(&env, "same", "oembed") == 0) {return}
 output: [4096]u8
 media, parsed := instagram_test_command("media.list", "ir", {"--limit", "2", "--api-version", "v26.0"})
 if !testing.expect(t, parsed) {return}
 result := host.execute(&env, media, {}, {}, output[:], a)
 if !testing.expect_value(t, result.code, 0) {return}
 testing.expect(t, strings.contains(string(output[:result.written]), `"id":"7"`))
 fb_rights := [?]sa.Right{instagram_test_right(.Account), instagram_test_right(.Media_List), instagram_test_right(.Messages_List)}
 fb := instagram_test_policy(h, .Instagram_Facebook_Reader, .Facebook, .Bearer, "fb", "https://graph.facebook.com",
  "instagram_basic instagram_manage_messages pages_manage_metadata", fb_rights[:], {""}, {"123", "15"})
 if !testing.expect(t, instagram_test_import(h, fb, "fixture-facebook", "fixture-facebook", .Credential) &&
    instagram_test_login(&env, "fb", "facebook:reader") == 0) {return}
 for operation in ([2]string{"account.get", "media.list"}) {
  command, valid := spec.parse({operation, "--account", "fb", "--grant", operation,
                               "--login", "facebook", "--target-account", "123"})
  if !testing.expect(t, valid) {return}
  testing.expect_value(t, host.execute(&env, command, {}, {}, output[:], a).code, 0)
 }
 messages, msg_ok := spec.parse({"messaging.messages.list", "--account", "fb", "--grant", "messaging.messages.list",
  "--login", "facebook", "--target-account", "123", "--conversation-id", "15", "--limit", "2", "--cursor", "cursor_="})
 if !testing.expect(t, msg_ok) {return}
 result = host.execute(&env, messages, {}, {}, output[:], a)
 testing.expect_value(t, result.code, 0)
 testing.expect(t, strings.contains(string(output[:result.written]), `"data":[{"id":"message"}],"paging":{"cursors":{"after":"later"}}`))
 oembed, oembed_ok := instagram_test_command("oembed.get", "ir", {"--url", "https://www.instagram.com/p/fixture",
  "--related-grant", "oembed.get@app", "--max-width", "640"})
 if !testing.expect(t, oembed_ok) {return}
 testing.expect(t, host.execute(&env, oembed, {}, {}, output[:], a).code != 0)
 if !testing.expect(t, instagram_test_feature(h, "ir", .Instagram_Reader, 1, 0, fixture.now+90)) {return}
 same_token, same_ok := instagram_test_command("oembed.get", "ir", {"--url", "https://www.instagram.com/p/fixture",
  "--related-grant", "oembed.get@same"})
 if !testing.expect(t, same_ok) {return}
 testing.expect(t, host.execute(&env, same_token, {}, {}, output[:], a).code != 0)
 result = host.execute(&env, oembed, {}, {}, output[:], a)
 testing.expect_value(t, result.code, 0)

 write_rights := [?]sa.Right{instagram_test_right(.Send)}
 messaging := instagram_test_policy(h, .Instagram_Writer, .Instagram, .Bearer, "mw", issuer,
  "instagram_business_basic instagram_business_manage_messages", write_rights[:], {h.root_name}, {"123", "456"})
 if !testing.expect(t, instagram_test_import(h, messaging, "fixture-messaging", "fixture-messaging", .Credential) &&
    instagram_test_login(&env, "mw", "writer") == 0 &&
    instagram_test_input(h, "message", `{"recipient":{"id":"456"},"message":{"text":"hello"},"tag":"HUMAN_AGENT"}`)) {return}
 args := [?]string{"--input", "message", "--read-grant", "message", "--recipient-igsid", "456", "--plan"}
 before, before_ok := instagram_test_command("send.message", "mw", args[:])
 if !testing.expect(t, before_ok) {return}
 testing.expect(t, host.execute(&env, before, {}, {}, output[:], a).code != 0)
 if !testing.expect(t, instagram_test_feature(h, "mw", .Instagram_Writer, 0, 1, fixture.now+90)) {return}
 approval, planned := instagram_test_preview(t, &env, "send.message", "mw", args[:len(args)-1], {}, a)
 if !planned {return}
 apply, apply_ok := instagram_test_apply("send.message", "mw", args[:len(args)-1], approval)
 if !testing.expect(t, apply_ok) {return}
 if !testing.expect(t, instagram_test_feature(h, "mw", .Instagram_Writer, 0, 1, fixture.now+91, true)) {return}
 testing.expect(t, host.execute(&env, apply, {}, {}, output[:], a).code != 0)
 replacement, replanned := instagram_test_preview(t, &env, "send.message", "mw", args[:len(args)-1], {}, a)
 if !replanned {return}
 updated, updated_ok := instagram_test_apply("send.message", "mw", args[:len(args)-1], replacement)
 if !testing.expect(t, updated_ok) {return}
 result = host.execute(&env, updated, {}, {}, output[:], a)
 testing.expect_value(t, result.outcome.category, soc.Category.Complete)
}
