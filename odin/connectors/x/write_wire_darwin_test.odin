#+test
package x

import "core:mem"
import "core:strings"
import "core:testing"
import soc "../soceffects"
import "spec"

@(private)
writer_test_input :: proc(id: spec.ID, args, selection: string, a: mem.Allocator,
                          input: Write_Input = {}) -> (spec.Operands, bool) {
	fields, ok := decode_selection(selection)
	if !ok {return {}, false}
	return decode_write_arguments({id = id, select_fields = fields, timeout_ms = 30_000}, args, input, a)
}

@(test)
x_writer_openapi_exact_requests :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	Vector :: struct {id: spec.ID, method: soc.Method, args, target, body: string}
	for v in ([?]Vector{
		{.hide_reply, .PUT, `{"postId":"42","hidden":false}`, "/2/tweets/42/hidden", `{"hidden":false}`},
		{.block_direct_messages, .POST, `{"userId":"42"}`, "/2/users/42/dm/block", ""},
		{.unblock_direct_messages, .POST, `{"userId":"42"}`, "/2/users/42/dm/unblock", ""},
		{.delete_community_note, .DELETE, `{"id":"a/b"}`, "/2/notes/a%2Fb", ""},
		{.delete_webhook, .DELETE, `{"webhookId":"w1"}`, "/2/webhooks/w1", ""},
		{.validate_webhook, .PUT, `{"webhookId":"w1"}`, "/2/webhooks/w1", ""},
		{.finalize_media_upload, .POST, `{"mediaId":"71"}`, "/2/media/upload/71/finalize", ""},
		{.initialize_chat_conversation_keys, .POST, `{"id":"c1"}`, "/2/chat/conversations/c1/keys", ""},
		{.mark_chat_conversation_read, .POST, `{"id":"c1"}`, "/2/chat/conversations/c1/read", ""},
		{.send_chat_typing_indicator, .POST, `{"id":"c1"}`, "/2/chat/conversations/c1/typing", ""},
		{.create_compliance_job, .POST, `{"type":"tweets","name":" job ","resumable":false}`,
			"/2/compliance/jobs", `{"type":"tweets","name":" job ","resumable":false}`},
		{.create_community_note, .POST,
			`{"postId":"42","classification":"MISINFORMED_OR_POTENTIALLY_MISLEADING","text":"Note"}`, "/2/notes",
			`{"post_id":"42","test_mode":true,"info":{"classification":"MISINFORMED_OR_POTENTIALLY_MISLEADING","text":"Note"}}`},
		{.evaluate_community_note, .POST, `{"postId":"42","noteText":"Note"}`,
			"/2/evaluate_note", `{"post_id":"42","note_text":"Note"}`},
		{.create_media_metadata, .POST, `{"mediaId":"71","altText":"Blue"}`, "/2/media/metadata",
			`{"id":"71","metadata":{"alt_text":"Blue"}}`},
		{.delete_media_subtitles, .DELETE, `{"mediaId":"71","languageCode":"en"}`, "/2/media/subtitles",
			`{"id":"71","language_code":"en"}`},
		{.create_webhook, .POST, `{"url":"https://fixture.invalid/events"}`, "/2/webhooks",
			`{"url":"https://fixture.invalid/events"}`},
		{.replay_webhook, .POST, `{"webhookId":"w1","fromDate":"2026-01-01","toDate":"2026-01-02"}`,
			"/2/webhooks/replay", `{"webhook_id":"w1","from_date":"2026-01-01","to_date":"2026-01-02"}`},
		{.create_account_activity_subscription, .POST, `{"webhookId":"w1"}`,
			"/2/account_activity/webhooks/w1/subscriptions/all", ""},
		{.delete_account_activity_subscription, .DELETE, `{"webhookId":"w1","userId":"42"}`,
			"/2/account_activity/webhooks/w1/subscriptions/42/all", ""},
		{.create_activity_subscription, .POST, `{"eventType":"post","filter":"sample","tag":" t ","webhookId":" w1 "}`,
			"/2/activity/subscriptions", `{"event_type":"post","filter":"sample","tag":"t","webhook_id":"w1"}`},
		{.update_activity_subscription, .PUT, `{"subscriptionId":"s1","filter":" updated ","tag":" "}`,
			"/2/activity/subscriptions/s1", `{"filter":"updated"}`},
		{.update_activity_subscription, .PUT, `{"subscriptionId":"s1","filter":null,"tag":" "}`,
			"/2/activity/subscriptions/s1", ""},
		{.delete_activity_subscription, .DELETE, `{"subscriptionId":"s1"}`, "/2/activity/subscriptions/s1", ""},
		{.send_encrypted_chat_message, .POST,
			`{"id":"c1","messageId":"m1","encodedMessageCreateEvent":"YQ==","conversationToken":" "}`,
			"/2/chat/conversations/c1/messages", `{"message_id":"m1","encoded_message_create_event":"YQ=="}`},
		{.initialize_chat_group, .POST, "{}", "/2/chat/conversations/group/initialize", ""},
	}) {
		o, admitted := writer_test_input(v.id, v.args, "ok,payload", a, {protected_document = true})
		if !testing.expect(t, admitted, spec.get(v.id).name) {continue}
		wire, built := build_wire(o, spec.ORIGIN, "", a)
		if v.id == .send_encrypted_chat_message {
			testing.expect(t, !built, "plain request builder refuses protected chat")
			wire, built = protected_chat_wire(o, spec.ORIGIN, a)
		}
		if !testing.expect(t, built, spec.get(v.id).name) {continue}
		testing.expect_value(t, wire.method, v.method)
		testing.expect_value(t, wire.target, v.target)
		testing.expect_value(t, string(wire.body), v.body)
		testing.expect_value(t, len(wire.headers), int(v.body != ""))
		testing.expect_value(t, wire.limits.body, WRITER_REPLY_BYTES)
		testing.expect(t, wire.credential == nil)
		_, sealed := soc.wire_digest(&wire)
		testing.expect(t, sealed)
		required, mode, resolved := write_right(o)
		testing.expect(t, resolved && required == spec.operation_right(v.id) && mode == .Write)
		testing.expect(t, write_output_admitted(o, true) && !write_output_admitted(o, false))
		for p, i in spec.get(v.id).parameters {
			if !p.required {continue}
			broken := o
			args := spec.values_of(o.args)
			args[i] = nil
			broken.args = spec.arguments(o.id, args)
			_, ok := normalize_write(broken)
			testing.expect(t, !ok, p.name)
		}
	}
}

@(test)
x_writer_dm_and_final_media_requests :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	ref := spec.File_Ref{path = "/private/synthetic.png", length = 97, sha256 = {0 = 1}}
	for vector in ([?]struct {id: spec.ID, args, target, plain, attached: string}{
		{.create_post, `{"text":"Hi"}`, "/2/tweets", `{"text":"Hi"}`,
			`{"text":"Hi","media":{"media_ids":["71"]}}`},
		{.reply_to_post, `{"replyToPostId":"42","text":"Hi"}`, "/2/tweets",
			`{"text":"Hi","reply":{"in_reply_to_tweet_id":"42"}}`,
			`{"text":"Hi","reply":{"in_reply_to_tweet_id":"42"},"media":{"media_ids":["71"]}}`},
		{.quote_post, `{"quotedPostId":"42","text":"Hi"}`, "/2/tweets",
			`{"text":"Hi","quote_tweet_id":"42"}`, `{"text":"Hi","quote_tweet_id":"42","media":{"media_ids":["71"]}}`},
		{.create_direct_message, `{"participantId":"42","text":"Hi"}`, "/2/dm_conversations/with/42/messages",
			`{"text":"Hi"}`, `{"text":"Hi","attachments":[{"media_id":"71"}]}`},
		{.create_direct_message_in_conversation, `{"conversationId":"9-42","text":"Hi"}`,
			"/2/dm_conversations/9-42/messages", `{"text":"Hi"}`, `{"text":"Hi","attachments":[{"media_id":"71"}]}`},
		{.create_direct_message_conversation, `{"participantIds":["43","42"],"text":"Hi"}`, "/2/dm_conversations",
			`{"conversation_type":"Group","participant_ids":["43","42"],"message":{"text":"Hi"}}`,
			`{"conversation_type":"Group","participant_ids":["43","42"],"message":{"text":"Hi","attachments":[{"media_id":"71"}]}}`},
	}) {
		o, valid := writer_test_input(vector.id, vector.args, "id", a)
		if !testing.expect(t, valid) {continue}
		wire, built := build_wire(o, spec.ORIGIN, "", a)
		testing.expect(t, built)
		testing.expect_value(t, wire.target, vector.target)
		testing.expect_value(t, string(wire.body), vector.plain)
		o.attachments = spec.Attachments([]spec.Attachment{{kind = .Image, ref = ref}})
		_, missing := build_wire(o, spec.ORIGIN, "", a)
		_, bad_id := publish_wire(o, spec.ORIGIN, "", {"7/1"}, a)
		_, extra := publish_wire(o, spec.ORIGIN, "", {"71", "72"}, a)
		testing.expect(t, !missing && !bad_id && !extra)
		wire, built = publish_wire(o, spec.LEGACY_ORIGIN, "", {"71"}, a)
		testing.expect(t, built)
		testing.expect_value(t, wire.authority, spec.LEGACY_ORIGIN)
		testing.expect_value(t, wire.target, vector.target)
		testing.expect_value(t, string(wire.body), vector.attached)
	}
	deleted, valid := writer_test_input(.delete_direct_message, `{"eventId":"81"}`, "id,deleted", a)
	testing.expect(t, valid)
	wire, built := build_wire(deleted, spec.ORIGIN, "", a)
	testing.expect(t, built && wire.method == .DELETE && wire.target == "/2/dm_events/81" && len(wire.body) == 0)
	for candidate in ([?]string{
		`{"participantIds":["42","42"],"text":"Hi"}`, `{"participantIds":["42"],"text":"Hi"}`,
		`{"participantIds":["42","43"],"text":" "}`,
	}) {
		_, valid = writer_test_input(.create_direct_message_conversation, candidate, "id", a)
		testing.expect(t, !valid)
	}
}

@(test)
x_writer_rules_authority_and_article_requests :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)

	dry, valid := writer_test_input(.update_stream_rules,
		`{"addJSON":"[{\"value\":\"synthetic\"}]","deleteJSON":"{\"ids\":[\"1\"]}","dryRun":true,"deleteAll":true}`,
		"summary", a)
	if !testing.expect(t, valid) {return}
	right, mode, dry_admitted := write_right(dry)
	testing.expect(t, dry_admitted && mode == .Read && right == (spec.Right{76, "rules.validate"}))
	_, mutation := build_wire(dry, spec.ORIGIN, "", a)
	_, wrong := rule_validation_wire(dry, spec.Right{41, "update_stream_rules"}, spec.ORIGIN, a)
	_, wrong_name := rule_validation_wire(dry, spec.Right{76, "update_stream_rules"}, spec.ORIGIN, a)
	testing.expect(t, !mutation && !wrong && !wrong_name)
	wire, built := rule_validation_wire(dry, right, spec.ORIGIN, a)
	testing.expect(t, built && wire.method == .POST)
	testing.expect_value(t, wire.target, "/2/tweets/search/stream/rules?dry_run=true&delete_all=true")
	testing.expect_value(t, string(wire.body), `{"add":[{"value":"synthetic"}],"delete":{"ids":["1"]}}`)
	for raw in ([?]string{`{"addJSON":"[]"}`, `{"addJSON":"[]","dryRun":false,"deleteAll":false}`}) {
		o, ok := writer_test_input(.update_stream_rules, raw, "summary", a)
		if !testing.expect(t, ok) {continue}
		_, validation := rule_validation_wire(o, right, spec.ORIGIN, a)
		_, live := build_wire(o, spec.ORIGIN, "", a)
		needed, effect, admitted := write_right(o)
		testing.expect(t, !validation && live && admitted && effect == .Write && needed.id == 41)
	}
	for raw in ([?]string{`{"dryRun":true}`, `{"addJSON":"null"}`, `{"addJSON":"{\"a\":1,\"\\u0061\":2}"}`}) {
		_, ok := writer_test_input(.update_stream_rules, raw, "summary", a)
		testing.expect(t, !ok)
	}
	plain, plain_ok := writer_test_input(.create_article_draft, `{"title":"T","text":"Body"}`, "title", a)
	rich, rich_ok := writer_test_input(.create_article_draft,
		`{"title":"T","contentStateJSON":"{\"blocks\":[{\"key\":\"k\",\"text\":\"😀\",\"type\":\"unstyled\",\"data\":{},\"inline_style_ranges\":[{\"offset\":0,\"length\":2,\"style\":\"BOLD\"}],\"entity_ranges\":[]}]}" }`,
		"id", a)
	testing.expect(t, plain_ok && rich_ok)
	plain_wire, plain_built := build_wire(plain, spec.ORIGIN, "", a)
	rich_wire, rich_built := build_wire(rich, spec.ORIGIN, "", a)
	testing.expect(t, plain_built && rich_built)
	testing.expect_value(t, string(plain_wire.body),
		`{"title":"T","content_state":{"blocks":[{"key":"xgw0","text":"Body","type":"unstyled","inline_style_ranges":[],"entity_ranges":[],"data":{}}],"entities":[]}}`)
	testing.expect_value(t, string(rich_wire.body),
		`{"title":"T","content_state":{"blocks":[{"key":"k","text":"😀","type":"unstyled","data":{},"inline_style_ranges":[{"offset":0,"length":2,"style":"BOLD"}],"entity_ranges":[]}],"entities":[]}}`)
	_, bad_range := writer_test_input(.create_article_draft,
		`{"title":"T","contentStateJSON":"{\"blocks\":[{\"key\":\"k\",\"text\":\"😀\",\"type\":\"unstyled\",\"data\":{},\"inline_style_ranges\":[{\"offset\":0,\"length\":3,\"style\":\"BOLD\"}],\"entity_ranges\":[]}]}" }`,
		"id", a)
	testing.expect(t, !bad_range)
	pub, pub_ok := writer_test_input(.publish_article, `{"articleId":"a/b"}`, "postId", a)
	pub_wire, pub_built := build_wire(pub, spec.ORIGIN, "", a)
	testing.expect(t, pub_ok && pub_built && pub_wire.target == "/2/articles/a%2Fb/publish" && string(pub_wire.body) == "{}")
}

@(test)
x_writer_rules_wire_crosses_flag_presence_and_body_operands :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)

	flags := [?]struct {args, suffix: string, validation: bool}{
		{"", "", false},
		{`,"deleteAll":false`, "?delete_all=false", false},
		{`,"deleteAll":true`, "?delete_all=true", false},
		{`,"dryRun":false`, "?dry_run=false", false},
		{`,"dryRun":false,"deleteAll":false`, "?dry_run=false&delete_all=false", false},
		{`,"dryRun":false,"deleteAll":true`, "?dry_run=false&delete_all=true", false},
		{`,"dryRun":true`, "?dry_run=true", true},
		{`,"dryRun":true,"deleteAll":false`, "?dry_run=true&delete_all=false", true},
		{`,"dryRun":true,"deleteAll":true`, "?dry_run=true&delete_all=true", true},
	}
	bodies := [?]struct {args, body: string}{
		{`"addJSON":"[]"`, `{"add":[]}`},
		{`"deleteJSON":"{}"`, `{"delete":{}}`},
		{`"deleteJSON":"{\"ids\":[\"2\",\"1\"]}","addJSON":"[{\"value\":\"cats\",\"tag\":\"t\",\"extra\":[false,null,2,{}]}]"`,
		 `{"add":[{"value":"cats","tag":"t","extra":[false,null,2,{}]}],"delete":{"ids":["2","1"]}}`},
	}
	for flag in flags {
		for body in bodies {
			raw, err := strings.concatenate({"{", body.args, flag.args, "}"}, a)
			if !testing.expect_value(t, err, mem.Allocator_Error.None) {continue}
			target, target_err := strings.concatenate({"/2/tweets/search/stream/rules", flag.suffix}, a)
			if !testing.expect_value(t, target_err, mem.Allocator_Error.None) {continue}
			live := spec.Right{41, "update_stream_rules"}
			read := spec.Right{76, "rules.validate"}
			right := read if flag.validation else live
			argv := [?]string{"update_stream_rules", "--account", "writer", "--grant", right.name,
			                  "--arguments", raw, "--select", "sent", "--plan"}
			count := len(argv)-1 if flag.validation else len(argv)
			cmd, parsed := parse_input(argv[:count], nil, a)
			if !testing.expectf(t, parsed, "CLI rejected grant %s with arguments %s", right.name, raw) {continue}
			testing.expect_value(t, cmd.verb, .Read if flag.validation else .Plan)
			testing.expect_value(t, cmd.primary, right)
			wire, built := operation_wire(&cmd, spec.ORIGIN, "", a)
			if !testing.expectf(t, built, "Could not build wire for grant %s with arguments %s", right.name, raw) {continue}
			testing.expect_value(t, wire.method, soc.Method.POST)
			testing.expect_value(t, wire.target, target)
			testing.expect_value(t, string(wire.body), body.body)
			if testing.expect_value(t, len(wire.headers), 1) {
				testing.expect_value(t, wire.headers[0], soc.Field{"Content-Type", "application/json"})
			}
			_, sealed := soc.wire_digest(&wire)
			testing.expect(t, sealed)
			argv[4] = live.name if flag.validation else read.name
			_, swapped := parse_input(argv[:count], nil, a)
			testing.expectf(t, !swapped, "CLI accepted swapped grant %s with arguments %s", argv[4], raw)
			if flag.validation {
				_, can_write := build_wire(cmd.operands, spec.ORIGIN, "", a)
				testing.expectf(t, !can_write, "Write builder accepted validation arguments %s", raw)
				testing.expect_value(t, wire.limits.body, u64(1_048_576))
				testing.expect_value(t, wire.limits.error_body, u64(16_384))
			} else {
				_, can_validate := rule_validation_wire(cmd.operands, read, spec.ORIGIN, a)
				testing.expectf(t, !can_validate, "Validation builder accepted live arguments %s", raw)
			}
		}
	}
}

@(test)
x_writer_rules_json_ingress_rejects_bad_operands_before_preview :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	argv := [?]string{"update_stream_rules", "--account", "writer", "--grant", "update_stream_rules",
	                  "--arguments", "", "--select", "sent", "--plan"}

	for raw in ([?]string{
		`{"deleteAll":true}`, `{"addJSON":"["}`, `{"addJSON":"1"}`, `{"deleteJSON":"null"}`,
		`{"addJSON":[]}`, `{"addJSON":"[]","deleteJSON":"false"}`,
		`{"addJSON":"[]","dryRun":"false"}`, `{"addJSON":"[]","deleteAll":0}`,
		`{"addJSON":"[]","unknown":false}`, `{"addJSON":"[]","addJSON":"{}"}`,
		`{"addJSON":"[{\"value\":\"cats\",\"extra\":{\"a\":1,\"\\u0061\":2}}]"}`,
		`{"deleteJSON":"{\"nested\":[{\"é\":1,\"e\\u0301\":2}]}"}`,
	}) {
		argv[6] = raw
		_, admitted := parse_input(argv[:], nil, a)
		testing.expect(t, !admitted, raw)
	}
	argv[6] = `{"addJSON":"[]"}`
	argv[8] = "unknown"
	_, bad_selection := parse_input(argv[:], nil, a)
	testing.expect(t, !bad_selection)

	// Native JSON intentionally retains its own optional-null ingress contract.
	argv[8] = "sent"
	argv[6] = `{"addJSON":null,"deleteJSON":"{\"ids\":[\"1\"]}","dryRun":null,"deleteAll":null}`
	cmd, parsed := parse_input(argv[:], nil, a)
	if !testing.expect(t, parsed) {return}
	wire, built := operation_wire(&cmd, spec.ORIGIN, "", a)
	testing.expect(t, built)
	testing.expect_value(t, wire.target, "/2/tweets/search/stream/rules")
	testing.expect_value(t, string(wire.body), `{"delete":{"ids":["1"]}}`)
}

@(test)
x_writer_rules_embedded_operand_byte_bound :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	raw, err := make([]u8, 262_145, a)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) {return}
	for &byte in raw {byte = ' '}
	copy(raw, "[]")
	o, valid := writer_test_input(.update_stream_rules, `{"addJSON":"[]"}`, "sent", a)
	if !testing.expect(t, valid) {return}
	args := spec.values_of(o.args)
	index := spec.parameter_index(o.id, "addJSON")
	args[index] = spec.Raw_JSON(string(raw[:262_144]))
	o.args = spec.arguments(o.id, args)
	wire, built := build_wire(o, spec.ORIGIN, "", a)
	testing.expect(t, built)
	testing.expect_value(t, string(wire.body), `{"add":[]}`)
	args[index] = spec.Raw_JSON(string(raw))
	o.args = spec.arguments(o.id, args)
	_, over := build_wire(o, spec.ORIGIN, "", a)
	testing.expect(t, !over)
}
