package x

import "core:crypto/hash"
import "core:mem"
import "core:strconv"
import "core:strings"
import soc "../soceffects"
import "spec"

// Private output is a decision made by the host after binding and must be
// revalidated at publication. The host can pass leased credential spellings
// that must not appear in any selected provider response.
Write_Reply_Context :: struct {
	actor: string,
	private_output: bool,
	forbidden: []string,
}

@(private)
writer_evidence :: proc(body: []u8) -> soc.Digest {
	sum: soc.Digest
	hash.hash_bytes_to_buffer(.SHA256, body, sum[:])
	return sum
}

@(private)
echoed_text :: proc(object: soc.JSON_Node, key, expected: string, required := false) -> bool {
	value, exists := soc.json_member(object, key)
	if !exists {return !required}
	return value.kind == .String && value.text == expected
}

@(private)
echoed_flag :: proc(object: soc.JSON_Node, key: string, expected: bool) -> bool {
	value, exists := soc.json_member(object, key)
	return !exists || value.kind == .Bool && value.flag == expected
}

@(private)
protected_echo :: proc(node: soc.JSON_Node, forbidden: []string) -> bool {
	if node.kind == .String {
		for literal in forbidden {
			if literal != "" && strings.contains(node.text, literal) {return true}
		}
	}
	for key in node.keys {
		switch {
		case strings.equal_fold(key, "authorization"), strings.equal_fold(key, "access_token"),
		     strings.equal_fold(key, "refresh_token"), strings.equal_fold(key, "oauth_token"),
		     strings.equal_fold(key, "oauth_token_secret"), strings.equal_fold(key, "auth_token"),
		     strings.equal_fold(key, "conversation_token"), strings.equal_fold(key, "conversationToken"),
		     strings.equal_fold(key, "encoded_message_create_event"), strings.equal_fold(key, "encodedMessageCreateEvent"),
		     strings.equal_fold(key, "encoded_message_event_signature"), strings.equal_fold(key, "encodedMessageEventSignature"):
			return true
		}
		for literal in forbidden {
			if literal != "" && strings.contains(key, literal) {return true}
		}
	}
	for child in node.items {if protected_echo(child, forbidden) {return true}}
	return false
}

// Checks provider coordinates only when they are relevant to this operation.
// Generated IDs are never treated as echoes of unrelated request coordinates.
@(private)
openapi_echo :: proc(o: ^spec.Operands, data: soc.JSON_Node) -> bool {
	#partial switch o.id {
	case .hide_reply:
		hidden, _ := spec.value(o, "hidden").(bool)
		id := param_text(o, "postId")
		return echoed_text(data, "id", id) && echoed_text(data, "post_id", id) &&
		       echoed_text(data, "tweet_id", id) && echoed_flag(data, "hidden", hidden)
	case .block_direct_messages, .unblock_direct_messages:
		id := param_text(o, "userId")
		return echoed_text(data, "id", id) && echoed_text(data, "user_id", id) &&
		       echoed_flag(data, "blocked", o.id == .block_direct_messages)
	case .delete_community_note:
		id := param_text(o, "id")
		return echoed_text(data, "id", id) && echoed_text(data, "note_id", id) && echoed_flag(data, "deleted", true)
	case .create_community_note, .evaluate_community_note:
		return echoed_text(data, "post_id", param_text(o, "postId"))
	case .delete_webhook, .validate_webhook:
		id := param_text(o, "webhookId")
		return echoed_text(data, "id", id) && echoed_text(data, "webhook_id", id) &&
		       echoed_flag(data, ("deleted" if o.id == .delete_webhook else "valid"), true)
	case .create_webhook:
		return echoed_text(data, "url", param_text(o, "url"))
	case .replay_webhook, .create_account_activity_subscription, .delete_account_activity_subscription:
		return echoed_text(data, "webhook_id", param_text(o, "webhookId")) &&
		       (o.id != .delete_account_activity_subscription ||
		        echoed_text(data, "user_id", param_text(o, "userId")))
	case .finalize_media_upload, .create_media_metadata, .delete_media_subtitles:
		id := param_text(o, "mediaId")
		return echoed_text(data, "id", id) && echoed_text(data, "media_id", id) &&
		       (o.id != .delete_media_subtitles || echoed_text(data, "language_code", param_text(o, "languageCode")))
	case .initialize_chat_conversation_keys, .mark_chat_conversation_read, .send_chat_typing_indicator:
		return echoed_text(data, "conversation_id", param_text(o, "id"))
	case .create_compliance_job:
		return echoed_text(data, "type", param_text(o, "type")) && echoed_text(data, "name", param_text(o, "name"))
	case .update_activity_subscription, .delete_activity_subscription:
		id := param_text(o, "subscriptionId")
		return echoed_text(data, "id", id) && echoed_text(data, "subscription_id", id) &&
		       (o.id != .delete_activity_subscription || echoed_flag(data, "deleted", true))
	case .send_encrypted_chat_message:
		id := param_text(o, "messageId")
		return echoed_text(data, "conversation_id", param_text(o, "id"), true) &&
		       echoed_text(data, "message_id", id, true) && echoed_text(data, "id", id)
	case .upload_media:
		id, has_id := soc.json_member(data, "id")
		key, has_key := soc.json_member(data, "media_key")
		return (!has_id || id.kind == .String && spec.digits(id.text, 19)) &&
		       (!has_key || key.kind == .String && spec.path_component(key.text))
	case .append_media_upload, .append_chat_media_upload:
		chat := o.id == .append_chat_media_upload
		id := param_text(o, "id" if chat else "mediaId")
		segment, has_segment := soc.json_member(data, "segment_index")
		n, valid := strconv.parse_u64(segment.text, 10)
		return echoed_text(data, "id", id) && echoed_text(data, "media_id", id) &&
		       (!chat || echoed_text(data, "conversation_id", param_text(o, "conversationId"))) &&
		       (!has_segment || segment.kind == .Number && valid && spec.digits(segment.text, 19) &&
		        n == param_number(o, "segmentIndex", 0))
	}
	return true
}

@(private)
finalize_result :: proc(o: ^spec.Operands, data: soc.JSON_Node) -> soc.Category {
	info, present := soc.json_member(data, "processing_info")
	if !present {return .Complete}
	state, valid := member_kind(info, "state", .String)
	id, has_id := member_kind(data, "id", .String)
	if !has_id {id, has_id = member_kind(data, "media_id", .String)}
	if !valid || !has_id || !spec.digits(id.text, 19) || id.text != param_text(o, "mediaId") {return .Invalid}
	switch state.text {
	case "pending", "in_progress": return .Pending
	case "succeeded": return .Complete
	case "failed": return .Rejected
	}
	return .Invalid
}

@(private)
write_payload_reply :: proc(o: ^spec.Operands, response: ^soc.Response, reply: Write_Reply_Context,
                             a: mem.Allocator) -> (soc.Receipt, string) {
	if response == nil || write_http_status(response.status) != .Success ||
	   len(response.body) > WRITER_REPLY_BYTES {return {}, ""}
	root := soc.JSON_Node{kind = .Object}
	if len(response.body) != 0 {
		decoded, status := soc.decode_json(string(response.body), soc.json_bounds(WRITER_REPLY_BYTES), a)
		if status != .Valid || decoded.kind != .Object {return {}, ""}
		root = decoded
	}
	secrets: [3]string
	if o.id == .send_encrypted_chat_message {
		secrets = {param_text(o, "conversationToken"), param_text(o, "encodedMessageCreateEvent"),
		           param_text(o, "encodedMessageEventSignature")}
	}
	if protected_echo(root, reply.forbidden) ||
	   (o.id == .send_encrypted_chat_message && protected_echo(root, secrets[:])) {return {}, ""}
	data, has_data := soc.json_member(root, "data")
	if has_data && data.kind != .Object && data.kind != .Array && data.kind != .Null {return {}, ""}
	// Some endpoints return an unwrapped result. Check both representations
	// if supplied, and require a concrete object for identity-bearing chat.
	actual := root
	if has_data {actual = data}
	if o.id != .send_encrypted_chat_message && !openapi_echo(o, root) {return {}, ""}
	problems, has_problems := soc.json_member(root, "errors")
	if has_problems && problems.kind != .Array {return {}, ""}
	has_errors := len(problems.items) != 0
	category: soc.Category = .Complete
	if has_errors {
		for problem in problems.items {if problem.kind != .Object {return {}, ""}}
		if has_data && len(actual.items) > 0 {
			category = .Partial
		} else {
			category = .Rejected
		}
	}
	if (category != .Rejected || o.id == .send_encrypted_chat_message) &&
	   ((actual.kind == .Object && !openapi_echo(o, actual)) ||
	    (o.id == .send_encrypted_chat_message && actual.kind != .Object)) {return {}, ""}
	if actual.kind == .Array {
		for item in actual.items {
			if item.kind != .Object || !openapi_echo(o, item) {return {}, ""}
		}
	}
	if category == .Complete && (!echoed_flag(root, "ok", true) || !echoed_flag(root, "success", true) ||
	   !echoed_flag(actual, "ok", true) || !echoed_flag(actual, "success", true)) {return {}, ""}
	if o.id == .finalize_media_upload && category == .Complete {category = finalize_result(o, actual)}
	if category == .Invalid {return {}, ""}
	correlation, bound := write_wire_correlation(o, a)
	if !bound {return {}, ""}
	receipt := soc.Receipt{category = category, correlation = correlation, evidence = writer_evidence(response.body)}
	if category != .Complete && category != .Partial {return receipt, ""}

	upload := spec.get(o.id).effect == .Upload
	out := buffer_start(spec.MAX_JSON_BYTES, a)
	write_graph_reply_start(&out, o)
	picks, count := write_picks(o)
	for pick, i in picks[:count] {
		if i != 0 {put(&out, ",")}
		field := pick.field
		quoted(&out, pick.key)
		put(&out, ":")
		switch field {
		case "ok": write_value(&out, category == .Complete)
		case "payload":
			if !reply.private_output {return {}, ""}
			write_node(&out, root)
		case "id", "mediaKey":
			if !upload {return {}, ""}
			key := "id" if field == "id" else "media_key"
			value, valid := member_kind(actual, key, .String)
			if !valid || !spec.path_component(value.text) {return {}, ""}
			if field == "id" {
				if o.id == .upload_media && !spec.digits(value.text, 19) {return {}, ""}
				if o.id == .append_media_upload && value.text != param_text(o, "mediaId") ||
				   o.id == .append_chat_media_upload && value.text != param_text(o, "id") {return {}, ""}
				if receipt.correlation == "" {receipt.correlation = value.text}
			}
			quoted(&out, value.text)
		case: return {}, ""
		}
	}
	write_graph_reply_end(&out, o)
	if out.failed {return {}, ""}
	return receipt, buffer_text(&out)
}

// Same matcher used by the standard write phase, extended by a host-supplied
// private-output binding. Returned projection borrows a; receipt evidence is
// a digest of the original response bytes.
match_write_reply :: proc(input: spec.Operands, response: ^soc.Response, reply: Write_Reply_Context,
                          a: mem.Allocator) -> (soc.Receipt, string) {
	o, valid := normalize_write(input)
	if !valid || response == nil {return {}, ""}
	if writer_openapi(o.id) || spec.get(o.id).effect == .Upload {return write_payload_reply(&o, response, reply, a)}
	if writer_dm(o.id) && len(response.body) > WRITER_REPLY_BYTES {return {}, ""}
	return match_classic_write(o, response, reply, a)
}

Write_HTTP_Status :: enum u8 {Upstream_Failure, Success, Auth_Invalid, Denied, Missing, Conflict, Rate_Limited}

// Diagnostics are independent from the journal's delivery verdict. A
// status alone never establishes that the request is safe to resubmit.
write_http_status :: proc(status: int) -> Write_HTTP_Status {
	if status >= 200 && status < 300 {return .Success}
	switch status {
	case 401: return .Auth_Invalid
	case 403: return .Denied
	case 404: return .Missing
	case 409: return .Conflict
	case 429: return .Rate_Limited
	}
	return .Upstream_Failure
}
