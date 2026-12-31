package instagram_test

import "core:crypto/hmac"
import "core:mem"
import "core:strings"
import "core:testing"
import ig "../../../odin/connectors/instagram"
import spec "../../../odin/connectors/instagram/spec"
import reader "../../../odin/connectors/instagram/reader"
import verifier "../../../odin/connectors/instagram/verifier"
import writer "../../../odin/connectors/instagram/writer"
import registry "../../../odin/connectors/registry"
import secret "../../../odin/connectors/secret"
import sa "../../../odin/connectors/socialauth"

@(test)
instagram_specs_examples_and_grants :: proc(t: ^testing.T) {
 family, registered := registry.find("instagram")
 if !testing.expect(t, registered && family != nil && family.social != nil) {return}
 if !testing.expect_value(t, len(family.operations), 54) {return}
 for row, i in spec.ROWS {
  testing.expect_value(t, spec.resolve(row.name), row.id)
  testing.expect_value(t, spec.get(row.id).qualified, row.qualified)
  testing.expect_value(t, family.operations[i].id, row.name)
  testing.expect_value(t, family.social.operations[i].id, row.qualified)
  args, err := strings.split(row.example, " ", context.allocator)
  if !testing.expect_value(t, err, nil) {return}
  defer delete(args)
  parsed, ok := spec.parse(args[3:])
  testing.expectf(t, ok && parsed.operation == row.id, "example for %s", row.name)
 }
 testing.expect_value(t, spec.resolve("messaging.get"), spec.ID.Invalid)
 _, invalid := spec.parse({"messaging", "get", "--account", "ir", "--grant", "messaging.get",
  "--login", "facebook", "--account-id", "123", "--message-id", "5"})
 testing.expect(t, !invalid)
}

@(test)
instagram_nested_graph_queries :: proc(t: ^testing.T) {
 storage: [16*1024]u8
 command, ok := spec.parse({"messaging.messages.list", "--account", "ir", "--grant", "messaging.messages.list",
  "--login", "facebook", "--target-account", "123", "--conversation-id", "456", "--limit", "5", "--cursor", "abc="})
 if !testing.expect(t, ok) {return}
 view, typed := command.operands.(spec.Read)
 if !testing.expect(t, typed) {return}
 target, built := reader.target(view, storage[:])
 testing.expect(t, built)
 testing.expect_value(t, target, "/v26.0/456?fields=messages.limit%285%29.after%28abc%3D%29%7Bid%2Ccreated_time%2Cis_unsupported%2Cfrom%7Bid%2Cusername%7D%2Cto%7Bid%2Cusername%7D%2Cmessage%2Cattachments%7Btype%2Curl%7D%7D")
 command, ok = spec.parse({"mentions.media", "--account", "ir", "--grant", "mentions.media",
  "--login", "instagram", "--target-account", "123", "--media-id", "456", "--comments-after", "abc_="})
 if !testing.expect(t, ok) {return}
 view, typed = command.operands.(spec.Read)
 if !testing.expect(t, typed) {return}
 target, built = reader.target(view, storage[:])
 testing.expect(t, built && strings.contains(target, "comments.limit%2825%29.after%28abc_%3D%29"))
 _, duplicate := spec.parse({"media.list", "--account", "ir", "--grant", "media.list", "--login", "facebook",
  "--target-account", "123", "--after", "A", "--cursor", "A"})
 testing.expect(t, !duplicate)
 testing.expect(t, !spec.https_url("https://www.instagram.com/p/one?Access_Token=private", true))
 testing.expect(t, !spec.https_url("https://www.instagram.com/p/one?%74oken=private", true))
 testing.expect(t, !spec.https_url("https://user@www.instagram.com/p/one", true))
}

@(test)
instagram_writer_schema_and_scope :: proc(t: ^testing.T) {
 command, ok := spec.parse({"template.button", "--account", "iw", "--grant", "template.button",
  "--target-account", "123", "--login", "instagram", "--recipient-igsid", "456",
  "--input", "body.json", "--read-grant", "body.json", "--plan"})
 if !testing.expect(t, ok) {return}
 view, typed := command.operands.(spec.Write)
 if !testing.expect(t, typed) {return}
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 allocator := mem.dynamic_arena_allocator(&arena)
 scopes :: "instagram_business_basic instagram_business_manage_messages"
 input := `{"kind":"button","text":"Hi","buttons":[{"type":"postback","title":"Open","payload":"open"}]}`
 encoded, kind, valid := writer.body(view, transmute([]u8)input, scopes, {}, allocator)
 testing.expect(t, valid)
 testing.expect_value(t, kind, "application/json")
 testing.expect_value(t, string(encoded), `{"message":{"attachment":{"payload":{"buttons":[{"payload":"open","title":"Open","type":"postback"}],"template_type":"button","text":"Hi"},"type":"template"}},"recipient":{"id":"456"}}`)
 _, _, wrong_tier := writer.body(view, transmute([]u8)input, "instagram_business_basic instagram_business_manage_comments", {}, allocator)
 testing.expect(t, !wrong_tier)
 duplicate := `{"kind":"button","text":"Hi","text":"Other","buttons":[]}`
 _, _, duplicates_ok := writer.body(view, transmute([]u8)duplicate, scopes, {}, allocator)
 testing.expect(t, !duplicates_ok)
 testing.expect(t, !ig.catalog(.Instagram_Reader, .Instagram, {sa.Operation(spec.ID.Subscribe), "subscriptions.subscribe"}))
 _, no_yes := spec.parse({"subscriptions.delete", "--account", "iw", "--grant", "subscriptions.delete",
  "--login", "facebook", "--target-account", "123", "--apply", "12345678901234567890123456789012",
  "--confirm", "1234567890123456789012345678901212345678901234567890123456789012"})
 testing.expect(t, !no_yes)
}

@(test)
instagram_webhook_raw_body_and_unknown_fields :: proc(t: ^testing.T) {
 source: string = `{"changes":[{"field":"story_insights","value":{"reach":7},"extra":true},{"field":"new_type","value":[1,2],"retry":3}]}`
 body := transmute([]u8)source
 key, made := secret.make_secret("fixture-signing-key")
 if !testing.expect(t, made) {return}
 defer secret.destroy(&key)
 mac: hmac.Context
 hmac.init(&mac, .SHA256, transmute([]u8)secret.expose(key))
 hmac.update(&mac, body)
 seal: [32]u8
 hmac.final(&mac, seal[:])
 signature_buffer: [71]u8
 copy(signature_buffer[:], "sha256=")
 digits := "0123456789abcdef"
 for b, i in seal {
  signature_buffer[7+2*i] = digits[b>>4]
  signature_buffer[8+2*i] = digits[b&15]
 }
 signature := string(signature_buffer[:])
 out: [1024]u8
 n, accepted := verifier.decode(body, signature, key, out[:], context.allocator)
 testing.expect(t, accepted)
 testing.expect_value(t, string(out[:n]), "[{\"field\":\"story_insights\",\"value\":{\"reach\":7},\"additional_fields\":{\"extra\":true}},{\"field\":\"new_type\",\"value\":[1,2],\"additional_fields\":{\"retry\":3}}]\n")
 changed: [256]u8
 count := copy(changed[:], body)
 changed[count-1] = ' '
 _, accepted = verifier.decode(changed[:count], signature, key, out[:], context.allocator)
 testing.expect(t, !accepted)
 supplied, supplied_ok := secret.make_secret("fixture-signing-key")
 if !testing.expect(t, supplied_ok) {return}
 defer secret.destroy(&supplied)
 _, rejected := verifier.challenge("unsubscribe", "opaque", key, supplied)
 testing.expect(t, !rejected)
 answer, verified := verifier.challenge("subscribe", "opaque", key, supplied)
 testing.expect(t, verified && answer == "opaque")
}
