package x

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import soc "../soceffects"
import "spec"

// Writer policy extension for rows 44–74. For legacy rows, handled is false
// so Integration keeps the existing target selectors and v1 commitments.
// Coordinates are ordered, framed and hashed; content and private fields
// are excluded from this stable resource identity.
write_target :: proc(input: spec.Operands, a: mem.Allocator) -> (target: string, handled, valid: bool) {
	if input.id < .create_direct_message || input.id > .append_chat_media_upload {return "", false, true}
	o, ok := normalize_write(input)
	if !ok {return "", true, false}
	h: hash.Context
	digest_init(&h, "noko.x.writer-target.v1")
	frame_number(&h, u64(o.id))
	keys: []string
	#partial switch o.id {
	case .create_direct_message: keys = {"participantId"}
	case .create_direct_message_in_conversation: keys = {"conversationId"}
	case .create_direct_message_conversation:
		ids, _ := spec.value(&o, "participantIds").([]string)
		frame_number(&h, u64(len(ids)))
		for id in ids {frame(&h, id)}
	case .delete_direct_message: keys = {"eventId"}
	case .hide_reply, .create_community_note, .evaluate_community_note: keys = {"postId"}
	case .block_direct_messages, .unblock_direct_messages: keys = {"userId"}
	case .delete_community_note, .initialize_chat_conversation_keys, .mark_chat_conversation_read,
	     .send_chat_typing_indicator: keys = {"id"}
	case .delete_webhook, .validate_webhook, .create_account_activity_subscription: keys = {"webhookId"}
	case .finalize_media_upload, .create_media_metadata: keys = {"mediaId"}
	case .delete_media_subtitles: keys = {"mediaId", "languageCode"}
	case .create_compliance_job: keys = {"type", "name"}
	case .create_webhook: keys = {"url"}
	case .replay_webhook: keys = {"webhookId", "fromDate", "toDate"}
	case .delete_account_activity_subscription: keys = {"webhookId", "userId"}
	case .create_activity_subscription: keys = {"eventType", "filter", "webhookId"}
	case .update_activity_subscription, .delete_activity_subscription: keys = {"subscriptionId"}
	case .send_encrypted_chat_message: keys = {"id", "messageId"}
	case .initialize_chat_group: return "", true, true
	case .upload_media:
		ref, _ := spec.value(&o, "filePath").(spec.File_Ref)
		frame(&h, ref.path)
	case .append_media_upload, .append_chat_media_upload:
		keys = {"mediaId"} if o.id == .append_media_upload else {"id", "conversationId"}
		frame_number(&h, param_number(&o, "segmentIndex", 0))
	case: return "", true, false
	}
	for key in keys {
		value, present := spec.value(&o, key).(string)
		frame_number(&h, u64(present))
		if present {frame(&h, value)}
	}
	hex: [64]u8
	digest_hex(finish(&h), &hex)
	formatted, err := strings.concatenate({"sha256:", string(hex[:])}, a)
	return formatted, true, err == nil
}

// Includes the exact reply shape, including alias and field order, in the
// extended plan. Legacy callers keep their original commitment format.
write_projection_digest :: proc(input: spec.Operands) -> (soc.Digest, bool) {
	o, ok := normalize_write(input)
	if !ok {return {}, false}
	h: hash.Context
	digest_init(&h, "noko.x.writer-projection.v1")
	frame_number(&h, u64(o.id))
	frame(&h, o.projection.root_alias)
	picks, count := write_picks(&o)
	if o.projection.fields == nil {
		frame_number(&h, u64(count))
		for field in picks[:count] {frame(&h, field.field)}
	} else {
		frame_number(&h, u64(len(o.projection.fields)))
		for field in o.projection.fields {
			frame(&h, field.field)
			frame(&h, field.alias)
			frame_number(&h, u64(field.parent))
		}
	}
	return finish(&h), true
}

// Checks the wire in the phase callback against the exact prepared seal.
// A new wire or malformed observation never produces a durable match.
match_bound_write :: proc(input: spec.Operands, expected: soc.Digest, sent: ^soc.Wire,
                          response: ^soc.Response, reply: Write_Reply_Context,
                          a: mem.Allocator) -> (soc.Receipt, string) {
	if sent == nil || expected == {} || response == nil ||
	   (write_http_status(response.status) == .Success && u64(len(response.body)) > sent.limits.body) {return {}, ""}
	actual, valid := soc.wire_digest(sent)
	if !valid || actual != expected {return {}, ""}
	receipt, output := match_write_reply(input, response, reply, a)
	if sent.correlation != "" && receipt.correlation != sent.correlation {return {}, ""}
	return receipt, output
}

@(private)
write_wire_correlation :: proc(o: ^spec.Operands, a: mem.Allocator) -> (string, bool) {
	if o.id == .finalize_media_upload {
		id := param_text(o, "mediaId")
		// When processing is pending this ID must be a valid read-only
		// status coordinate and journal correlation.
		if spec.digits(id, 19) {return id, true}
		return "", true
	}
	if o.correlation == "" {return "", true}
	h: hash.Context
	digest_init(&h, "noko.x.writer-correlation.v1")
	frame_number(&h, u64(o.id))
	frame(&h, o.correlation)
	hex: [64]u8
	digest_hex(finish(&h), &hex)
	text, err := strings.clone(string(hex[:]), a)
	return text, err == nil
}
