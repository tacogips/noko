package x

import "core:strings"
import soc "../soceffects"
import "spec"

@(private)
dm_body :: proc(out: ^Buffer, o: ^spec.Operands, media_ids: []string) {
	put(out, "{\"text\":")
	quoted(out, param_text(o, "text"))
	if len(media_ids) != 0 {
		put(out, ",\"attachments\":[")
		for id, i in media_ids {
			if i != 0 {put(out, ",")}
			put(out, "{\"media_id\":")
			quoted(out, id)
			put(out, "}")
		}
		put(out, "]")
	}
	put(out, "}")
}

@(private)
dm_conversation :: proc(value: string) -> bool {
	if !spec.arg_valid(.Conversation, value) {return false}
	for c in transmute([]u8)value {if c != '-' {return true}}
	return false
}

@(private)
dm_delete :: proc(o: ^spec.Operands, data: soc.JSON_Node) -> (string, bool) {
	target := param_text(o, "eventId")
	id, present := soc.json_member(data, "id")
	event, has_event := soc.json_member(data, "dm_event_id")
	flag, has_flag := soc.json_member(data, "deleted")
	return target, (!present || id.kind == .String && id.text == target) &&
	               (!has_event || event.kind == .String && event.text == target) &&
	               (!has_flag || flag.kind == .Bool && flag.flag)
}

@(private)
dm_create :: proc(o: ^spec.Operands, data: soc.JSON_Node, actor: string) -> (string, bool) {
	id, present := soc.json_member(data, "id")
	event, has_event := soc.json_member(data, "dm_event_id")
	if !present && !has_event {return "", false}
	if present && (id.kind != .String || !spec.digits(id.text, 19)) {return "", false}
	if has_event && (event.kind != .String || !spec.digits(event.text, 19) ||
	   present && id.text != event.text) {return "", false}
	conversation, _ := soc.json_member(data, "dm_conversation_id")
	if conversation.kind != .Null && (conversation.kind != .String || !dm_conversation(conversation.text) ||
	   o.id == .create_direct_message_in_conversation && conversation.text != param_text(o, "conversationId")) {
		return "", false
	}
	if o.id == .create_direct_message && conversation.kind == .String {
		first, sep, second := strings.partition(conversation.text, "-")
		if sep != "" && !strings.contains(second, "-") {
			requested := param_text(o, "participantId")
			if first != requested && second != requested ||
			   actor != "" && first != actor && second != actor {return "", false}
		}
	}
	event_type, has_type := soc.json_member(data, "event_type")
	if has_type && event_type.kind != .String {return "", false}
	for key in ([?]string{"text", "created_at", "sender_id", "participant_id", "recipient_id"}) {
		field, _ := soc.json_member(data, key)
		if field.kind == .Null {continue}
		if field.kind != .String {return "", false}
		switch key {
		case "sender_id":
			if !spec.digits(field.text, 19) || actor != "" && field.text != actor {return "", false}
		case "participant_id", "recipient_id":
			if !spec.digits(field.text, 19) || o.id == .create_direct_message &&
			   field.text != param_text(o, "participantId") {return "", false}
		}
	}
	participants, _ := soc.json_member(data, "participant_ids")
	if participants.kind != .Null {
		if participants.kind != .Array || len(participants.items) > 51 {return "", false}
		requested, _ := spec.value(o, "participantIds").([]string)
		matched := 0
		for item, i in participants.items {
			if item.kind != .String || !spec.digits(item.text, 19) {return "", false}
			for prior in participants.items[:i] {if prior.text == item.text {return "", false}}
			#partial switch o.id {
			case .create_direct_message:
				if item.text == param_text(o, "participantId") {
					matched += 1
				} else if actor == "" || item.text != actor {return "", false}
			case .create_direct_message_conversation:
				found := false
				for requested_id in requested {if item.text == requested_id {found = true; break}}
				if !found && (actor == "" || item.text != actor) {return "", false}
				if found {matched += 1}
			case:
			}
		}
		if o.id == .create_direct_message && matched != 1 ||
		   o.id == .create_direct_message_conversation && matched != len(requested) {return "", false}
	}
	attachments, _ := soc.json_member(data, "attachments")
	if attachments.kind != .Object && attachments.kind != .Null {return "", false}
	for key in ([?]string{"media_keys", "card_ids"}) {
		values, _ := soc.json_member(attachments, key)
		if values.kind != .Array && values.kind != .Null {return "", false}
		for value in values.items {if value.kind != .String {return "", false}}
	}
	references, _ := soc.json_member(data, "referenced_tweets")
	if references.kind != .Array && references.kind != .Null {return "", false}
	for ref in references.items {
		value, ok := member_kind(ref, "id", .String)
		if !ok || !spec.digits(value.text, 19) {return "", false}
	}
	return (id.text if present else event.text), true
}
