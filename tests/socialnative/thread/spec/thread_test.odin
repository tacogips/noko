// External consumers use the same grammar and builders as the production CLI.
package thread_spec_test

import "core:mem"
import "core:strings"
import "core:testing"
import secret "../../../../odin/connectors/secret"
import threads "../../../../odin/connectors/thread"
import spec "../../../../odin/connectors/thread/spec"

@(test)
intents_keep_parameter_order_and_escape_plus :: proc(t: ^testing.T) {
	call, ok := spec.parse({"intent-post", "--account", "tr", "--grant", "intent-post",
		"--text", "a + b", "--tag=bird", "--reply-post-shortcode", "abc"})
	testing.expect(t, ok)
	out: [512]u8
	n, rendered := threads.intent_link(call.id, call.operands, out[:])
	testing.expect(t, rendered)
	testing.expect_value(t, string(out[:n]), "https://www.threads.com/intent/post?text=a+%2B+b&tag=bird&reply_post_shortcode=abc\n")
}

@(test)
reader_paths_and_bounds :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	call, ok := spec.parse({"keyword-search", "--account=tr", "--grant=keyword-search", "--query", "a + b",
		"--after=next", "--fields=id,text", "--limit=100"})
	testing.expect(t, ok)
	wire, built := threads.build_wire(call.id, call.operands, nil, a)
	testing.expect(t, built)
	testing.expect_value(t, wire.target, "/v1.0/keyword_search?fields=id%2Ctext&q=a+%2B+b&after=next&limit=100")
	for invalid in ([][]string{
		{"posts", "--account", "tr", "--grant", "posts", "--user-id", "100", "--before", "a", "--after", "b"},
		{"posts", "--account", "tr", "--grant", "posts", "--user-id", "100", "--limit", "101"},
		{"me", "--account", "tr", "--grant", "posts"},
		{"me", "--account", "tr", "--grant", "me", "--fields", "id", "--fields", "username"},
		{"post", "--account", "tr", "--grant", "post", "--media-id", "../me"},
		{"location-search", "--account", "tr", "--grant", "location-search", "--latitude", "31"},
		{"oembed", "--account", "tr", "--grant", "oembed", "--url", "https://www.threads.com/@fixture/post/a", "--max-width", "659"},
	}) {
		_, parsed := spec.parse(invalid)
		testing.expect(t, !parsed)
	}
}

@(test)
creation_form_checks_ranges_and_secondary_rights :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	call, valid := spec.parse({"create", "--account", "tr", "--grant", "create", "--user-id", "100",
		"--reader-account", "reader", "--reader-grant", "me", "--media-type", "text", "--text", "é plus +",
		"--text-attachment-text", "ab", "--text-attachment-styles", "0:2:bold+italic",
		"--spoiler-ranges", "0:1", "--poll-options", "a,b", "--plan"})
	testing.expect(t, valid)
	wire, built := threads.build_wire(call.id, call.operands, nil, a)
	testing.expect(t, built)
	testing.expect_value(t, wire.target, "/v1.0/100/threads")
	body := string(wire.body)
	testing.expect(t, strings.has_prefix(body, "media_type=TEXT&poll_attachment=%7B%22option_a%22"))
	testing.expect(t, strings.contains(body, "&text=%C3%A9+plus+%2B&"))
	operands := call.operands
	operands.values[.Spoiler_Ranges] = "8:1"
	testing.expect(t, !spec.valid(call.id, operands))
	_, unauthorized := spec.parse({"create", "--account", "tr", "--grant", "create", "--user-id", "100",
		"--reader-account", "reader", "--reader-grant", "me", "--media-type", "TEXT",
		"--auto-publish-text", "true", "--plan"})
	testing.expect(t, !unauthorized)
}

@(test)
protected_pkce_and_raw_webhook_verification :: proc(t: ^testing.T) {
	call, valid := spec.parse({"auth-url", "--account", "tr", "--grant", "auth-url",
		"--client-id", "app", "--redirect-uri", "https://example.test/cb", "--state", "example"})
	testing.expect(t, valid)
	verifier, copied := secret.make_secret("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
	testing.expect(t, copied)
	defer secret.destroy(&verifier)
	out: [1024]u8
	n, ok := threads.authorization_url(call.operands,
		{redirect = "https://example.test/cb", role = "reader", verifier = verifier}, out[:])
	testing.expect(t, ok)
	testing.expect(t, strings.contains(string(out[:n]),
		"code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&code_challenge_method=S256"))
	_, hostile := threads.authorization_url(call.operands,
		{redirect = "https://hostile.test/cb", role = "reader", verifier = verifier}, out[:])
	testing.expect(t, !hostile)

	key, made := secret.make_secret("thread-fixture-signing")
	testing.expect(t, made)
	defer secret.destroy(&key)
	hook, parsed := spec.parse({"webhook-parse", "--account", "tr", "--grant", "webhook-parse",
		"--input", "event.json", "--read-grant", "event.json", "--signature",
		"sha256=16f44e168844cddca3ad45e06c6dc90fc99bc0e6292afd28d23b3bfd21eeefcb"})
	testing.expect(t, parsed)
	body :: `{"entry":[]}`
	n, ok = threads.webhook(hook, transmute([]u8)string(body), key, nil, false, out[:], context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, string(out[:n]), body+"\n")
	changed := `{ "entry":[]}`
	_, ok = threads.webhook(hook, transmute([]u8)changed, key, nil, false, out[:], context.allocator)
	testing.expect(t, !ok)
	dup := `{"entry":[],"entry":[]}`
	_, ok = threads.webhook(hook, transmute([]u8)dup, nil, nil, true, out[:], context.allocator)
	testing.expect(t, !ok)
}
