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
