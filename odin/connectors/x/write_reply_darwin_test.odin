#+test
package x

import "core:mem"
import "core:testing"
import soc "../soceffects"
import "spec"

@(private)
writer_test_response :: proc(text: string, status := 200) -> soc.Response {
	return {status = status, body = transmute([]u8)text}
}

@(test)
x_writer_dm_response_checks_unselected_fields :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	reply := Write_Reply_Context{actor = "9"}
	o, valid := writer_test_input(.create_direct_message, `{"participantId":"42","text":"Hi"}`,
		"id,eventType,participantIds,createdAt,referencedPostIds,attachmentMediaKeys", a)
	if !testing.expect(t, valid) {return}
	response := writer_test_response(`{"data":{"dm_event_id":"81","dm_conversation_id":"9-42","sender_id":"9","recipient_id":"42","participant_ids":["9","42"],"created_at":null,"referenced_tweets":[{"id":"12"}],"attachments":{"media_keys":["abc"]},"text":"Hi"}}`)
	receipt, projection := match_write_reply(o, &response, reply, a)
	testing.expect_value(t, receipt.category, soc.Category.Complete)
	testing.expect_value(t, receipt.correlation, "81")
	testing.expect_value(t, projection,
		`{"id":"81","eventType":"MessageCreate","participantIds":["9","42"],"createdAt":null,"referencedPostIds":["12"],"attachmentMediaKeys":["abc"]}`)
	for malformed in ([?]string{
		`{"data":{"dm_event_id":"81","id":"82"}}`,
		`{"data":{"dm_event_id":"81","dm_conversation_id":"9-43"}}`,
		`{"data":{"dm_event_id":"81","recipient_id":"43"}}`,
		`{"data":{"dm_event_id":"81","recipient_id":42}}`,
		`{"data":{"dm_event_id":"81","sender_id":"43"}}`,
		`{"data":{"dm_event_id":"81","participant_ids":["9","43"]}}`,
		`{"data":{"dm_event_id":"81","attachments":{"card_ids":[42]}}}`,
		`{"data":{"dm_event_id":"81","referenced_tweets":[{"id":12}]}}`,
		`{"data":{"dm_event_id":"81","text":42}}`,
		`{"data":{"dm_event_id":"81"},"errors":[{}]}`,
	}) {
		response = writer_test_response(malformed)
		bad, output := match_write_reply(o, &response, reply, a)
		testing.expect(t, bad.category == .Invalid && output == "", malformed)
	}
	removed, remove_ok := writer_test_input(.delete_direct_message, `{"eventId":"81"}`, "id,deleted", a)
	if !testing.expect(t, remove_ok) {return}
	response = writer_test_response(`{"data":{}}`)
	receipt, projection = match_write_reply(removed, &response, reply, a)
	testing.expect(t, receipt.category == .Complete && projection == `{"id":"81","deleted":true}`)
	for malformed in ([?]string{`{}`, `{"data":[]}`, `{"data":{"id":"99"}}`, `{"data":{"deleted":false}}`}) {
		response = writer_test_response(malformed)
		bad, output := match_write_reply(removed, &response, reply, a)
		testing.expect(t, bad.category == .Invalid && output == "", malformed)
	}
}

@(test)
x_writer_openapi_reply_privacy_and_pending :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	o, valid := writer_test_input(.hide_reply, `{"postId":"42","hidden":false}`, "ok,payload", a)
	if !testing.expect(t, valid) {return}
	o.correlation = "fixture hide"
	wire, built := build_wire(o, spec.ORIGIN, "", a)
	seal, sealed := soc.wire_digest(&wire)
	if !testing.expect(t, built && sealed && wire.correlation != o.correlation) {return}
	r := writer_test_response("", 204)
	reply := Write_Reply_Context{private_output = true, forbidden = {"fixture-secret"}}
	receipt, projected := match_bound_write(o, seal, &wire, &r, reply, a)
	testing.expect(t, receipt.category == .Complete && receipt.correlation == wire.correlation && receipt.evidence != {})
	testing.expect_value(t, projected, `{"ok":true,"payload":{}}`)
	r = writer_test_response(`{"data":{"hidden":false},"meta":[1,"x"]}`)
	receipt, projected = match_bound_write(o, seal, &wire, &r, reply, a)
	testing.expect(t, receipt.category == .Complete)
	testing.expect_value(t, projected, `{"ok":true,"payload":{"data":{"hidden":false},"meta":[1,"x"]}}`)
	denied, output := match_bound_write(o, seal, &wire, &r, {}, a)
	testing.expect(t, denied.category == .Invalid && output == "")
	changed := wire
	changed.target = "/2/tweets/43/hidden"
	denied, output = match_bound_write(o, seal, &changed, &r, reply, a)
	testing.expect(t, denied.category == .Invalid && output == "")
	for malformed in ([?]string{
		`{"data":{"hidden":true}}`, `{"data":{"hidden":"false"}}`, `{"data":{"tweet_id":"43"}}`,
		`{"data":{"note":"\u0066ixture-secret"}}`, `{"unselected":{"Authorization":"synthetic"}}`, `{"data":`,
	}) {
		r = writer_test_response(malformed)
		receipt, projected = match_bound_write(o, seal, &wire, &r, reply, a)
		testing.expect(t, receipt.category == .Invalid && projected == "", malformed)
	}
	r = writer_test_response(`{"data":{"hidden":false},"errors":[{"status":400}]}`)
	receipt, projected = match_bound_write(o, seal, &wire, &r, reply, a)
	testing.expect(t, receipt.category == .Partial && projected == `{"ok":false,"payload":{"data":{"hidden":false},"errors":[{"status":400}]}}`)
	r = writer_test_response(`{"errors":[{"status":400}]}`)
	receipt, projected = match_bound_write(o, seal, &wire, &r, reply, a)
	testing.expect(t, receipt.category == .Rejected && projected == "")
	r = writer_test_response(`{}`, 429)
	receipt, _ = match_bound_write(o, seal, &wire, &r, reply, a)
	testing.expect(t, receipt.category == .Invalid && write_http_status(r.status) == .Rate_Limited)

	final, admitted := writer_test_input(.finalize_media_upload, `{"mediaId":"71"}`, "ok", a)
	testing.expect(t, admitted)
	final_wire, ready := build_wire(final, spec.ORIGIN, "", a)
	testing.expect(t, ready && final_wire.correlation == "71")
	final_seal, final_sealed := soc.wire_digest(&final_wire)
	testing.expect(t, final_sealed)
	r = writer_test_response(`{"data":{"id":"71","processing_info":{"state":"pending","check_after_secs":1}}}`)
	receipt, projected = match_bound_write(final, final_seal, &final_wire, &r, {}, a)
	testing.expect(t, receipt.category == .Pending && receipt.correlation == "71" && projected == "")
	r = writer_test_response(`{"data":{"id":"72","processing_info":{"state":"pending"}}}`)
	receipt, _ = match_bound_write(final, final_seal, &final_wire, &r, {}, a)
	testing.expect(t, receipt.category == .Invalid)
	r = writer_test_response(`{"data":{"processing_info":{"state":"unexpected"}}}`)
	receipt, _ = match_bound_write(final, final_seal, &final_wire, &r, {}, a)
	testing.expect(t, receipt.category == .Invalid)

	chat, chat_ok := writer_test_input(.send_encrypted_chat_message,
		`{"id":"c1","messageId":"m1","encodedMessageCreateEvent":"YQ==","conversationToken":"private-ref-value"}`,
		"ok", a, {protected_document = true})
	testing.expect(t, chat_ok)
	for malformed in ([?]string{
		`{}`, `{"data":{"conversation_id":"c2","message_id":"m1"}}`,
		`{"data":{"conversation_id":"c1","message_id":"m2"}}`,
		`{"data":{"conversation_id":"c1","message_id":"m1","private":"private-ref-value"}}`,
	}) {
		r = writer_test_response(malformed)
		receipt, projected = match_write_reply(chat, &r, {}, a)
		testing.expect(t, receipt.category == .Invalid && projected == "", malformed)
	}
	r = writer_test_response(`{"data":{"conversation_id":"c1","message_id":"m1"}}`)
	receipt, projected = match_write_reply(chat, &r, {}, a)
	testing.expect(t, receipt.category == .Complete && projected == `{"ok":true}`)
}

@(test)
x_writer_multipart_responses_require_observed_coordinates :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	ref := spec.File_Ref{path = "/private/synthetic.png", length = 97, sha256 = {0 = 1}}
	upload, valid := writer_test_input(.upload_media,
		`{"filePath":"/private/synthetic.png","mediaCategory":"tweet_image"}`, "id,mediaKey", a, {files = {ref}})
	if !testing.expect(t, valid) {return}
	response := writer_test_response(`{"data":{"id":"71","media_key":"3_71"}}`)
	receipt, output := match_write_reply(upload, &response, {}, a)
	testing.expect(t, receipt.category == .Complete && output == `{"id":"71","mediaKey":"3_71"}`)
	response = writer_test_response("", 204)
	receipt, output = match_write_reply(upload, &response, {}, a)
	testing.expect(t, receipt.category == .Invalid && output == "")

	append, available := writer_test_input(.append_chat_media_upload,
		`{"filePath":"/private/synthetic.png","id":"71","conversationId":"9-42","mediaHashKey":"synthetic","segmentIndex":0}`,
		"ok", a, {files = {ref}})
	if !testing.expect(t, available) {return}
	for wrong in ([?]string{
		`{"data":{"id":"72"}}`, `{"data":{"conversation_id":"9-43"}}`, `{"data":{"segment_index":1}}`,
	}) {
		response = writer_test_response(wrong)
		receipt, output = match_write_reply(append, &response, {}, a)
		testing.expect(t, receipt.category == .Invalid && output == "", wrong)
	}
	response = writer_test_response("", 204)
	receipt, output = match_write_reply(append, &response, {}, a)
	testing.expect(t, receipt.category == .Complete && output == `{"ok":true}`)
}

@(test)
x_writer_rules_flat_sent_is_nullable_provider_text :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	for args in ([?]string{`{"addJSON":"[]"}`, `{"addJSON":"[]","dryRun":true}`}) {
		o, valid := writer_test_input(.update_stream_rules, args, "sent", a)
		if !testing.expect(t, valid) {continue}
		for v in ([?]struct {body, expected: string}{
			{`{"meta":{"summary":{"created":1,"not_created":0,"deleted":0,"not_deleted":0}}}`, `{"sent":null}`},
			{`{"meta":{"summary":{"created":1,"not_created":0,"deleted":0,"not_deleted":0},"sent":"now"}}`, `{"sent":"now"}`},
			{`{"meta":{"summary":{},"sent":"later"}}`, `{"sent":"later"}`},
			{`{"meta":{"summary":{},"sent":""}}`, `{"sent":""}`},
			{`{"meta":{"summary":{},"sent":null}}`, `{"sent":null}`},
			{`{"meta":{"summary":{},"sent":true}}`, `{"sent":null}`},
			{`{"meta":{"summary":{},"sent":1}}`, `{"sent":null}`},
			{`{"sent":"decoy","meta":{"summary":{}}}`, `{"sent":null}`},
		}) {
			response := writer_test_response(v.body)
			receipt, projection := match_write_reply(o, &response, {}, a)
			testing.expect_value(t, receipt.category, soc.Category.Complete)
			// Exact equality kills the historical {"sent":true} fixture mutation.
			testing.expect_value(t, projection, v.expected)
			if args == `{"addJSON":"[]","dryRun":true}` {
				page, validated, accepted := rule_validation_reply(o, {76, "rules.validate"}, &response, {}, a)
				testing.expect(t, accepted && page.items == 1 && !page.partial)
				testing.expect_value(t, validated, v.expected)
			}
		}
	}
}

@(test)
x_writer_rules_flat_partial_and_strict_summary :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	for selection in ([?]struct {fields, expected: string}{
		{"rules,sent,pageInfo,summary,errors", `{"rules":[{"id":"2","value":"cats","tag":"t"}],"sent":"now","pageInfo":{"resultCount":1,"nextToken":null,"previousToken":"p","newestId":"2","oldestId":"1"},"summary":{"created":1,"deleted":3,"notCreated":2,"notDeleted":4},"errors":{"count":1}}`},
		{"summary", `{"summary":{"created":1,"deleted":3,"notCreated":2,"notDeleted":4}}`},
	}) {
		o, valid := writer_test_input(.update_stream_rules, `{"addJSON":"[]"}`, selection.fields, a)
		if !testing.expect(t, valid) {continue}
		response := writer_test_response(`{"data":[{"id":"2","value":"cats","tag":"t","hidden":true}],"meta":{"summary":{"created":1,"not_created":2,"deleted":3,"not_deleted":4},"sent":"now","result_count":1,"previous_token":"p","newest_id":"2","oldest_id":"1"},"errors":[{"status":400,"detail":"private rule text"}]}`)
		receipt, projection := match_write_reply(o, &response, {}, a)
		testing.expect_value(t, receipt.category, soc.Category.Partial)
		testing.expect_value(t, projection, selection.expected)
	}

	o, valid := writer_test_input(.update_stream_rules, `{"deleteJSON":"{\"ids\":[\"1\"]}"}`, "rules,summary,errors", a)
	if !testing.expect(t, valid) {return}
	for v in ([?]struct {body, expected: string}{
		{`{"meta":{"summary":{"deleted":1}}}`, `{"rules":[],"summary":{"deleted":1},"errors":null}`},
		{`{"meta":{"summary":{"created":18446744073709551615,"deleted":0,"invalid":0,"valid":2}},"errors":[]}`,
		 `{"rules":[],"summary":{"created":18446744073709551615,"deleted":0,"invalid":0,"valid":2},"errors":null}`},
		// Native leaves an unrelated-only summary empty. Historical Rust returned null.
		{`{"meta":{"summary":{"unrelated":7}}}`, `{"rules":[],"summary":{},"errors":null}`},
	}) {
		response := writer_test_response(v.body)
		receipt, projection := match_write_reply(o, &response, {}, a)
		testing.expect_value(t, receipt.category, soc.Category.Complete)
		testing.expect_value(t, projection, v.expected)
	}
}

@(test)
x_writer_rules_malformed_results_cannot_confirm_or_validate :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	live, live_ok := lower_write(`mutation {updateStreamRules(addJSON:"[]",dryRun:false){sent}}`, a)
	read, read_ok := lower_write(`mutation {updateStreamRules(addJSON:"[]",dryRun:true){sent}}`, a)
	if !testing.expect(t, live_ok && read_ok) {return}
	wire, built := build_wire(live, spec.ORIGIN, "", a)
	if !testing.expect(t, built) {return}
	seal, sealed := soc.wire_digest(&wire)
	if !testing.expect(t, sealed) {return}
	reply := Write_Reply_Context{forbidden = {"fixture-protected"}}

	// All invalid fields are unselected. A historical count coercion cannot confirm delivery.
	for body in ([?]string{
		`{}`, `{"meta":{"sent":"now"}}`, `{"meta":{"summary":[]}}`, `{"meta":{"summary":{}}`,
		`{"meta":{"summary":{"created":"2"}}}`, `{"meta":{"summary":{"created":"bad"}}}`,
		`{"meta":{"summary":{"created":null}}}`, `{"meta":{"summary":{"created":2.9}}}`,
		`{"meta":{"summary":{"created":-1}}}`, `{"meta":{"summary":{"created":18446744073709551616}}}`,
		`{"meta":{"summary":{"not_created":1,"not_created":0}}}`,
		`{"meta":{"summary":{"created":1,"creat\u0065d":0}}}`,
		`{"meta":{"summary":{}},"data":{}}`, `{"meta":{"summary":{}},"data":[null]}`,
		`{"meta":{"summary":{}},"data":[{"id":2,"value":"cats"}]}`,
		`{"meta":{"summary":{}},"data":[{"id":"..","value":"cats"}]}`,
		`{"meta":{"summary":{}},"data":[{"id":"2","value":""}]}`,
		`{"meta":{"summary":{}},"data":[{"id":"2","value":"cats","tag":false}]}`,
		`{"meta":{"summary":{}},"errors":null}`, `{"meta":{"summary":{}},"errors":{"status":400}}`,
		`{"meta":{"summary":{},"sent":"\u0066ixture-protected"}}`,
		`{"meta":{"summary":{}},"errors":[{"detail":"fixture-protected"}]}`,
	}) {
		response := writer_test_response(body)
		receipt, selected := match_bound_write(live, seal, &wire, &response, reply, a)
		testing.expect(t, receipt == (soc.Receipt{}) && selected == "", body)
		page, output, accepted := rule_validation_reply(read, {76, "rules.validate"}, &response, reply, a)
		testing.expect(t, !accepted && page.items == 0 && output == "", body)
	}

	padded, err := make([]u8, 1_048_577, a)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) {return}
	for &byte in padded {byte = ' '}
	copy(padded, `{"meta":{"summary":{}}}`)
	exact := soc.Response{status = 200, body = padded[:1_048_576]}
	receipt, selected := match_bound_write(live, seal, &wire, &exact, reply, a)
	testing.expect(t, receipt.category == .Complete && selected == `{"updateStreamRules":{"sent":null}}`)
	page, _, accepted := rule_validation_reply(read, {76, "rules.validate"}, &exact, reply, a)
	testing.expect(t, accepted && page.items == 1)
	over := soc.Response{status = 200, body = padded}
	receipt, selected = match_bound_write(live, seal, &wire, &over, reply, a)
	testing.expect(t, receipt == (soc.Receipt{}) && selected == "")
	page, selected, accepted = rule_validation_reply(read, {76, "rules.validate"}, &over, reply, a)
	testing.expect(t, !accepted && page.items == 0 && selected == "")
}
