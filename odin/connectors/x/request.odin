package x

import "core:mem"
import "core:strconv"
import "core:strings"
import soc "../soceffects"
import transport "../transport"
import "spec"

JSON_HEADERS := [?]soc.Field{{"Content-Type", "application/json"}}

@(private)
param_text :: proc(o: ^spec.Operands, key: string) -> string {
	text, _ := spec.value(o, key).(string)
	return text
}

@(private)
param_number :: proc(o: ^spec.Operands, key: string, default_value: u64) -> u64 {
	number, ok := spec.value(o, key).(u64)
	return number if ok else default_value
}

@(private)
property :: proc(out: ^Buffer, name: string, argument: spec.Value) {
	if argument == nil {return}
	if strings.builder_len(out.builder) > 1 {put(out, ",")}
	quoted(out, name)
	put(out, ":")
	write_value(out, argument)
}

@(private)
write_value :: proc(out: ^Buffer, argument: spec.Value) {
	switch v in argument {
	case string: quoted(out, v)
	case bool: put(out, "true" if v else "false")
	case u64:
		buf: [24]u8
		text, ok := strconv.write_uint(buf[:], v, 10)
		if !ok {out.failed = true; return}
		put(out, text)
	case []string:
		put(out, "[")
		for item, i in v {
			if i != 0 {put(out, ",")}
			quoted(out, item)
		}
		put(out, "]")
	case spec.Raw_JSON: put(out, string(v))
	case nil, spec.File_Ref: out.failed = true
	}
}

@(private)
target_path :: proc(out: ^Buffer, row: spec.Row, o: ^spec.Operands, actor: string) {
	rest := row.path
	for {
		before, sep, after := strings.partition(rest, "{")
		put(out, before)
		if sep == "" {return}
		key, close, next := strings.partition(after, "}")
		if close == "" {out.failed = true; return}
		value := actor if key == "actor" else param_text(o, key)
		if !spec.path_component(value) {out.failed = true; return}
		escaped(out, value)
		rest = next
	}
}

@(private)
query_pair :: proc(out: ^Buffer, sep: ^string, key, value: string) {
	put(out, sep^)
	sep^ = "&"
	put(out, key)
	put(out, "=")
	escaped(out, value)
}

@(private)
query_int :: proc(out: ^Buffer, sep: ^string, key: string, value: u64) {
	buf: [24]u8
	text, ok := strconv.write_uint(buf[:], value, 10)
	if !ok {out.failed = true; return}
	query_pair(out, sep, key, text)
}

@(private)
POST_FIELDS :: "id,text,author_id,created_at,lang,public_metrics,entities,attachments,referenced_tweets"
@(private)
USER_FIELDS :: "id,name,username,created_at,description,location,url,verified,profile_image_url,public_metrics"

@(private)
read_query :: proc(out: ^Buffer, o: ^spec.Operands) {
	sep := "?"
	#partial switch o.id {
	case .account_me:
		query_pair(out, &sep, "user.fields", USER_FIELDS)
	case .posts:
		ids, _ := spec.value(o, "ids").([]string)
		put(out, "?ids=")
		sep = "&"
		for id, i in ids {
			if i != 0 {put(out, ",")}
			put(out, id)
		}
	case .search_posts:
		query_pair(out, &sep, "query", param_text(o, "query"))
		query_int(out, &sep, "max_results", param_number(o, "maxResults", 10))
		for field in ([?][2]string{{"sinceId", "since_id"}, {"nextToken", "next_token"}, {"startTime", "start_time"}, {"endTime", "end_time"}}) {
			if text := param_text(o, field[0]); text != "" {query_pair(out, &sep, field[1], text)}
		}
	}
	if o.id != .posts && o.id != .search_posts {return}
	query_pair(out, &sep, "tweet.fields", POST_FIELDS)
	query_pair(out, &sep, "expansions", "author_id,attachments.media_keys,referenced_tweets.id,referenced_tweets.id.author_id")
	query_pair(out, &sep, "user.fields", USER_FIELDS)
	query_pair(out, &sep, "media.fields", "media_key,type,url,preview_image_url,alt_text,width,height,duration_ms")
}

@(private)
body_fields :: proc(out: ^Buffer, o: ^spec.Operands, fields: [][2]string) {
	put(out, "{")
	for pair in fields {property(out, pair[1], spec.value(o, pair[0]))}
	put(out, "}")
}

@(private)
encode_body :: proc(out, target: ^Buffer, o: ^spec.Operands, media_ids: []string, allocator: mem.Allocator) -> bool {
	#partial switch o.id {
	case .create_post, .reply_to_post, .quote_post:
		put(out, "{")
		property(out, "text", spec.value(o, "text"))
		if o.id == .reply_to_post {
			put(out, ",\"reply\":{\"in_reply_to_tweet_id\":")
			quoted(out, param_text(o, "replyToPostId"))
			put(out, "}")
		}
		if o.id == .quote_post {property(out, "quote_tweet_id", spec.value(o, "quotedPostId"))}
		if len(media_ids) != 0 {
			put(out, ",\"media\":{\"media_ids\":")
			write_value(out, media_ids)
			put(out, "}")
		}
		put(out, "}")
	case .create_direct_message, .create_direct_message_in_conversation:
		dm_body(out, o, media_ids)
	case .repost_post, .bookmark_post, .like_post:
		body_fields(out, o, {{"postId", "tweet_id"}})
	case .follow_user, .mute_user:
		body_fields(out, o, {{"targetUserId", "target_user_id"}})
	case .follow_list, .pin_list:
		body_fields(out, o, {{"listId", "list_id"}})
	case .add_list_member:
		body_fields(out, o, {{"userId", "user_id"}})
	case .create_list, .update_list:
		put(out, "{")
		for name in ([?]string{"name", "description", "private"}) {
			v := spec.value(o, name)
			if name == "private" && o.id == .create_list && v == nil {v = false}
			property(out, name, v)
		}
		put(out, "}")
	case .create_direct_message_conversation:
		put(out, "{\"conversation_type\":\"Group\",\"participant_ids\":")
		write_value(out, spec.value(o, "participantIds"))
		put(out, ",\"message\":")
		dm_body(out, o, media_ids)
		put(out, "}")
	case .publish_article:
		put(out, "{}")
	case .create_article_draft:
		if !article_body(out, o, allocator) {return false}
	case .update_stream_rules:
		if !rules_body(out, target, o, allocator) {return false}
	case .hide_reply:
		body_fields(out, o, {{"hidden", "hidden"}})
	case .create_compliance_job:
		body_fields(out, o, {{"type", "type"}, {"name", "name"}, {"resumable", "resumable"}})
	case .create_community_note:
		put(out, "{\"post_id\":")
		quoted(out, param_text(o, "postId"))
		test_mode := spec.value(o, "testMode")
		if test_mode == nil {test_mode = true}
		property(out, "test_mode", test_mode)
		put(out, ",\"info\":{\"classification\":")
		quoted(out, param_text(o, "classification"))
		property(out, "text", spec.value(o, "text"))
		put(out, "}}")
	case .evaluate_community_note:
		body_fields(out, o, {{"postId", "post_id"}, {"noteText", "note_text"}})
	case .create_media_metadata:
		put(out, "{\"id\":")
		quoted(out, param_text(o, "mediaId"))
		put(out, ",\"metadata\":{\"alt_text\":")
		quoted(out, param_text(o, "altText"))
		put(out, "}}")
	case .delete_media_subtitles:
		body_fields(out, o, {{"mediaId", "id"}, {"languageCode", "language_code"}})
	case .create_webhook:
		body_fields(out, o, {{"url", "url"}})
	case .replay_webhook:
		body_fields(out, o, {{"webhookId", "webhook_id"}, {"fromDate", "from_date"}, {"toDate", "to_date"}})
	case .create_activity_subscription, .update_activity_subscription:
		keys := [][2]string{{"eventType", "event_type"}, {"filter", "filter"}, {"tag", "tag"}, {"webhookId", "webhook_id"}}
		for key in keys {
			if spec.value(o, key[0]) != nil {body_fields(out, o, keys); break}
		}
	case .send_encrypted_chat_message:
		body_fields(out, o, {{"messageId", "message_id"}, {"encodedMessageCreateEvent", "encoded_message_create_event"},
			{"encodedMessageEventSignature", "encoded_message_event_signature"}, {"conversationToken", "conversation_token"}})
	}
	return !out.failed && !target.failed
}

// Build one concrete request in a caller-owned arena. Protected inputs
// and the final phase of an attachment plan have dedicated preparers.
build_wire :: proc(input: spec.Operands, authority, actor: string, allocator: mem.Allocator) -> (soc.Wire, bool) {
	if spec.get(input.id).effect == .Write {
		return publish_wire(input, authority, actor, nil, allocator)
	}
	if !spec.single_request(input.id) || spec.validate(input.id, input) != .Valid {return {}, false}
	return build_exact_wire(input, authority, actor, nil, allocator)
}

@(private)
build_exact_wire :: proc(input: spec.Operands, authority, actor: string, media_ids: []string,
                         allocator: mem.Allocator) -> (soc.Wire, bool) {
	row := spec.get(input.id)
	if (authority != spec.ORIGIN && authority != spec.LEGACY_ORIGIN) ||
	   (spec.actor_required(row.id) && !spec.digits(actor, 19)) {return {}, false}
	o := input
	target := buffer_start(soc.MAX_TARGET, allocator)
	target_path(&target, row, &o, actor)
	body := buffer_start(spec.MAX_DOCUMENT, allocator)
	method: soc.Method
	switch row.method {
	case .GET: method = .GET; read_query(&target, &o)
	case .POST: method = .POST
	case .PUT: method = .PUT
	case .DELETE: method = .DELETE
	case .None: return {}, false
	}
	if row.effect == .Write && !encode_body(&body, &target, &o, media_ids, allocator) {return {}, false}
	if body.failed || target.failed {return {}, false}
	wire := soc.Wire{method = method, authority = authority, target = buffer_text(&target),
		body = transmute([]u8)buffer_text(&body), limits = transport.default_limits()}
	if len(wire.body) != 0 {wire.headers = JSON_HEADERS[:]}
	if o.id == .search_posts {wire.limits.body = 8 * 1024 * 1024; wire.limits.error_body = 16 * 1024}
	if writer_openapi(o.id) {
		bound: bool
		wire.correlation, bound = write_wire_correlation(&o, allocator)
		if !bound {return {}, false}
	}
	if writer_openapi(o.id) || writer_dm(o.id) ||
	   row.effect == .Write && (o.projection.fields != nil || o.attachments != nil) {
		wire.limits.body = WRITER_REPLY_BYTES
		wire.limits.error_body = 16 * 1024
	}
	return wire, true
}
