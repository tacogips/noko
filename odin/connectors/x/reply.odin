package x

import "core:strconv"
import "core:mem"
import soc "../soceffects"
import "spec"

@(private)
reply_object :: proc(response: ^soc.Response, allocator: mem.Allocator) -> (soc.JSON_Node, bool) {
	if response == nil || response.status < 200 || response.status >= 300 {return {}, false}
	root, status := soc.decode_json(string(response.body), soc.json_bounds(spec.MAX_JSON_BYTES), allocator)
	return root, status == .Valid && root.kind == .Object
}

@(private)
provider_errors :: proc(root: soc.JSON_Node) -> bool {
	problems, found := soc.json_member(root, "errors")
	return found && (problems.kind != .Array || len(problems.items) != 0)
}

@(private)
relationship :: proc(id: spec.ID) -> (output, provider, argument: string, desired, ok: bool) {
	#partial switch id {
	case .delete_post: return "deleted", "deleted", "postId", true, true
	case .repost_post, .unrepost_post: return "reposted", "retweeted", "postId", id == .repost_post, true
	case .bookmark_post, .remove_bookmark: return "bookmarked", "bookmarked", "postId", id == .bookmark_post, true
	case .like_post, .unlike_post: return "liked", "liked", "postId", id == .like_post, true
	case .follow_user, .unfollow_user: return "following", "following", "targetUserId", id == .follow_user, true
	case .mute_user, .unmute_user: return "muting", "muting", "targetUserId", id == .mute_user, true
	case .update_list: return "updated", "updated", "listId", true, true
	case .delete_list: return "deleted", "deleted", "listId", true, true
	case .add_list_member, .remove_list_member: return "isMember", "is_member", "userId", id == .add_list_member, true
	case .follow_list, .unfollow_list: return "following", "following", "listId", id == .follow_list, true
	case .pin_list, .unpin_list: return "pinned", "pinned", "listId", id == .pin_list, true
	}
	return "", "", "", false, false
}

@(private)
dm_result :: proc(id: spec.ID) -> bool {
	return id >= .create_direct_message && id <= .create_direct_message_conversation
}

@(private)
dm_field :: proc(input: soc.JSON_Node, field, id: string, out: ^Buffer) -> bool {
	data := input
	source := field
	expected := type_of(data.kind).String
	switch field {
	case "id": quoted(out, id); return true
	case "eventType":
		event, found := soc.json_member(data, "event_type")
		if !found {quoted(out, "MessageCreate"); return true}
		source = "event_type"
		if event.kind != .String {return false}
	case "createdAt": source = "created_at"
	case "conversationId": source = "dm_conversation_id"
	case "senderId": source = "sender_id"
	case "participantIds": source, expected = "participant_ids", .Array
	case "referencedPostIds": source, expected = "referenced_tweets", .Array
	case "attachmentMediaKeys", "attachmentCardIds":
		data, _ = soc.json_member(data, "attachments")
		source, expected = ("media_keys" if field == "attachmentMediaKeys" else "card_ids"), .Array
	}
	value, _ := soc.json_member(data, source)
	if value.kind != .Null && value.kind != expected {return false}
	if value.kind != .Array {write_node(out, value); return true}
	put(out, "[")
	for item, i in value.items {
		projected := item
		if field == "referencedPostIds" {projected, _ = soc.json_member(item, "id")}
		if projected.kind != .String {return false}
		if i != 0 {put(out, ",")}
		quoted(out, projected.text)
	}
	put(out, "]")
	return !out.failed
}

@(private)
rule_projection :: proc(out: ^Buffer, root: soc.JSON_Node, field: string) -> bool {
	meta, _ := soc.json_member(root, "meta")
	rules, _ := soc.json_member(root, "data")
	switch field {
	case "rules":
		if rules.kind != .Array && rules.kind != .Null {return false}
		put(out, "[")
		for rule, i in rules.items {
			if rule.kind != .Object {return false}
			id, valid_id := member_kind(rule, "id", .String)
			value, valid_value := member_kind(rule, "value", .String)
			if !valid_id || !valid_value {return false}
			if i != 0 {put(out, ",")}
			put(out, "{\"id\":")
			quoted(out, id.text)
			property(out, "value", value.text)
			tag, _ := soc.json_member(rule, "tag")
			if tag.kind == .String {property(out, "tag", tag.text)}
			put(out, "}")
		}
		put(out, "]")
	case "summary":
		summary, has := member_kind(meta, "summary", .Object)
		if !has {put(out, "null"); return true}
		put(out, "{")
		for key in ([?][2]string{{"created","created"},{"deleted","deleted"},{"invalid","invalid"},
		                         {"not_created","notCreated"},{"not_deleted","notDeleted"},{"valid","valid"}}) {
			value, exists := soc.json_member(summary, key[0])
			if !exists {continue}
			if value.kind != .Number {return false}
			if buffer_text(out) == "" {return false}
			text := buffer_text(out)
			if text[len(text)-1] != '{' {put(out, ",")}
			quoted(out, key[1])
			put(out, ":")
			write_node(out, value)
		}
		put(out, "}")
	case "sent":
		sent, _ := member_kind(meta, "sent", .String)
		if sent.kind != .String {sent = {}}
		write_node(out, sent)
	case "pageInfo":
		page_info(out, meta, len(rules.items))
	case "errors":
		// Provider diagnostics may repeat rule bodies. Only report the count.
		problems, _ := soc.json_member(root, "errors")
		if problems.kind == .Null || len(problems.items) == 0 {put(out, "null"); return true}
		if problems.kind != .Array {return false}
		put(out, "{\"count\":")
		write_value(out, u64(len(problems.items)))
		put(out, "}")
	case: return false
	}
	return !out.failed
}

@(private)
match_write :: proc(input: spec.Operands, response: ^soc.Response, allocator: mem.Allocator) -> (soc.Receipt, string) {
	return match_write_reply(input, response, {}, allocator)
}

@(private)
match_classic_write :: proc(input: spec.Operands, response: ^soc.Response, reply: Write_Reply_Context,
                            allocator: mem.Allocator) -> (soc.Receipt, string) {
	o := input
	root, ok := reply_object(response, allocator)
	if !ok || len(reply.forbidden) != 0 && protected_echo(root, reply.forbidden) {return {}, ""}
	data, _ := soc.json_member(root, "data")
	rules := o.id == .update_stream_rules
	if !rules && (provider_errors(root) || data.kind != .Object) {return {}, ""}
	category: soc.Category = .Complete
	correlation: string
	operation_flag, provider_flag, arg, desired, expects_flag := relationship(o.id)
	if o.id == .delete_direct_message {
		valid: bool
		correlation, valid = dm_delete(&o, data)
		if !valid {return {}, ""}
		operation_flag, desired = "deleted", true
	} else if dm_result(o.id) {
		valid: bool
		correlation, valid = dm_create(&o, data, reply.actor)
		if !valid {return {}, ""}
	} else if expects_flag {
		flag, exists := soc.json_member(data, provider_flag)
		if provider_flag != operation_flag {
			alias, has_alias := soc.json_member(data, operation_flag)
			if has_alias && (alias.kind != .Bool || alias.flag != desired) {return {}, ""}
			if !exists {flag, exists = alias, has_alias}
		}
		if !exists || flag.kind != .Bool || flag.flag != desired {return {}, ""}
		correlation = param_text(&o, arg)
		id, has_id := soc.json_member(data, "id")
		if has_id && (id.kind != .String || id.text != correlation) {return {}, ""}
	} else if !rules {
		source := "id"
		if o.id == .publish_article {source = "post_id"}
		id, valid := member_kind(data, source, .String)
		if !valid || !spec.path_component(id.text) {return {}, ""}
		correlation = id.text
		#partial switch o.id {
		case .create_post, .quote_post, .reply_to_post, .create_article_draft, .create_list:
			key := "text"
			if o.id == .create_article_draft {key = "title"}
			if o.id == .create_list {key = "name"}
			echo, has_echo := member_kind(data, key, .String)
			if !has_echo || (key != "text" && echo.text != param_text(&o, key)) {return {}, ""}
		}
	} else {
		meta, valid := member_kind(root, "meta", .Object)
		_, has_summary := member_kind(meta, "summary", .Object)
		if !valid || !has_summary || !rule_result_valid(root, meta) {return {}, ""}
		if provider_errors(root) {category = .Partial}
	}
	out := buffer_start(spec.MAX_JSON_BYTES, allocator)
	write_graph_reply_start(&out, &o)
	picks, count := write_picks(&o)
	for pick, i in picks[:count] {
		if i != 0 {put(&out, ",")}
		field := pick.field
		quoted(&out, pick.key)
		put(&out, ":")
		switch {
		case rules:
			if pick.index != 0 {
				if !write_rule_selected(&out, root, field, o.projection, pick.index) {return {}, ""}
			} else if !rule_projection(&out, root, field) {return {}, ""}
		case dm_result(o.id):
			if !dm_field(data, field, correlation, &out) {return {}, ""}
		case field == operation_flag: write_value(&out, desired)
		case field == "id" || field == "postId": quoted(&out, correlation)
		case:
			value, _ := soc.json_member(data, field)
			if value.kind != .Null && value.kind != .String && !(field == "private" && value.kind == .Bool) {return {}, ""}
			write_node(&out, value)
		}
	}
	write_graph_reply_end(&out, &o)
	if out.failed {return {}, ""}
	evidence := writer_evidence(response.body)
	return {category = category, correlation = correlation, evidence = evidence}, buffer_text(&out)
}

@(private)
rule_result_valid :: proc(root, meta: soc.JSON_Node) -> bool {
	rules, _ := soc.json_member(root, "data")
	if rules.kind != .Null && rules.kind != .Array {return false}
	for rule in rules.items {
		id, has_id := member_kind(rule, "id", .String)
		value, has_value := member_kind(rule, "value", .String)
		tag, _ := soc.json_member(rule, "tag")
		if !has_id || !spec.path_component(id.text) || !has_value || value.text == "" ||
		   (tag.kind != .Null && tag.kind != .String) {return false}
	}
	summary, _ := soc.json_member(meta, "summary")
	for key in ([?]string{"created", "deleted", "invalid", "not_created", "not_deleted", "valid"}) {
		n, present := soc.json_member(summary, key)
		if !present {continue}
		read: int
		_, ok := strconv.parse_u64(n.text, 10, &read)
		if n.kind != .Number || !ok || read != len(n.text) {return false}
	}
	errors, present := soc.json_member(root, "errors")
	return !present || errors.kind == .Array
}
