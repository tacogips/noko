package x

import "core:strings"
import "core:sys/posix"
import clock "../../taskreconcile"
import soc "../soceffects"

@(private)
Digest_Snapshot :: struct {
	parent: Digest_Identity,
	image: Digest_Image,
	bytes: []u8,
}

@(private)
digest_snapshot :: proc(call: ^Digest_Call, sync: bool = false) -> (Digest_Snapshot, bool) {
	parent, status := digest_parent(call.storage.root.root, call.storage.relative, false)
	if status != .Found {return {}, status == .Missing}
	_, kv := call.storage.target.(KV_State)
	id, bytes, read := digest_read_image(&parent, kv, call.backing_bytes, call.a, sync)
	// Check the path again after reading. A renamed directory descriptor
	// says nothing about the parent currently reached from the pinned root.
	stable := digest_parent_current(call, parent.id)
	synced := !sync || posix.fsync(parent.fd) == .OK
	closed := posix.close(parent.fd) == .OK
	if !stable || !synced || !closed || read == .Unsafe {return {}, false}
	return {parent.id, id, bytes}, true
}

@(private)
digest_parent_current :: proc(call: ^Digest_Call, expected: Digest_Identity) -> bool {
	check, status := digest_parent(call.storage.root.root, call.storage.relative, false)
	if status != .Found {return false}
	closed := posix.close(check.fd) == .OK
	return closed && check.id == expected
}

@(private)
digest_previous :: proc(call: ^Digest_Call, snapshot: Digest_Snapshot) -> (soc.JSON_Node, bool) {
	raw := "{}"
	if snapshot.image.id != {} {
		raw = string(snapshot.bytes)
		if kv, ok := call.storage.target.(KV_State); ok {
			state, read := digest_kv_read(snapshot.bytes, kv, call.a)
			if !read {return {}, false}
			raw = state
		}
	}
	if len(raw) > DIGEST_STATE_BYTES || preflight_input_json(raw, call.a, true) != .Valid {return {}, false}
	previous, valid := digest_tree(raw, call.a)
	if !valid || previous.kind != .Object {return {}, false}
	return previous, true
}

@(private)
digest_read_state :: proc(call: ^Digest_Call, now: clock.Instant, b: ^Buffer, out: []u8) -> (int, soc.Outcome) {
	account := digest_text(digest_field(call.input.config, "workflowInput"), "accountUsername")
	if strings.trim_space(account) == "" {account = call.ctx.settings.account_username}
	bare := strings.trim_prefix(account, "@")
	if len(bare) < 1 || len(bare) > 15 {return 0, {category = .Invalid}}
	for c in transmute([]u8)bare {
		if !digest_alnum(c) && c != '_' {return 0, {category = .Invalid}}
	}
	lookback := call.ctx.settings.lookback_minutes
	if lookback == 0 {lookback = 60}
	minimum := i64(-62167219200)
	if lookback > u64((now.seconds-minimum) / 60) {return 0, {category = .Invalid}}
	maximum := call.ctx.settings.max_posts
	if maximum == 0 {maximum = 50}
	if b.failed {return 0, {category = .Invalid}}
	if !digest_allow(call, .Read, call.storage.grant) {return 0, {category = .Denied}}
	snapshot, read := digest_snapshot(call)
	if !read {return 0, {category = .Unsent}}
	previous, valid := digest_previous(call, snapshot)
	if !valid {return 0, {category = .Unsent}}
	since := digest_text(previous, "lastPostId")
	if !digest_cursor_valid(since) {since = ""}
	stamp, start: [clock.TIMESTAMP_BYTES]u8
	digest_begin(b, call.input, "ok")
	digest_storage_fields(b, call.storage)
	put(b, ",")
	digest_string(b, "accountUsername", account)
	put(b, ",")
	digest_string(b, "accountUsernameBare", bare)
	put(b, ",")
	digest_int(b, "lookbackMinutes", i64(lookback))
	put(b, ",")
	digest_int(b, "maxPosts", i64(clamp(maximum, 5, 50)))
	put(b, ",")
	digest_string(b, "sinceId", since)
	put(b, ",")
	digest_string(b, "windowStartIso", clock.format_rfc3339({now.seconds - i64(lookback)*60, 0}, .Auto, &start))
	put(b, ",")
	digest_string(b, "requestedAt", clock.format_rfc3339({now.seconds, 0}, .Auto, &stamp))
	put(b, `,"previousState":`)
	write_node(b, previous)
	put(b, `,"when":{"always":true}}`)
	return digest_output(call, b, out, {category = .Complete})
}

@(private)
Digest_Update :: struct {
	cursor, reply: string,
	send: bool,
	retained: int,
}

@(private)
digest_update :: proc(config: soc.JSON_Node) -> (Digest_Update, bool) {
	payload := digest_last(config)
	cursor := digest_text(payload, "maxFetchedPostId")
	if value, present := soc.json_member(payload, "maxFetchedPostId"); present &&
	   (value.kind != .String || cursor != "" && !digest_cursor_valid(cursor)) {return {}, false}
	return {cursor, digest_text(payload, "replyText"), digest_flag(payload, "shouldSendTelegram"),
	        len(digest_array(payload, "topicDigests"))}, true
}

@(private)
digest_update_output :: proc(call: ^Digest_Call, b: ^Buffer, update: Digest_Update) {
	digest_begin(b, call.input, "ok")
	digest_storage_fields(b, call.storage)
	put(b, ",")
	digest_string(b, "maxFetchedPostId", update.cursor)
	put(b, ",")
	digest_string(b, "replyText", update.reply)
	put(b, ",")
	digest_bool(b, "shouldSendTelegram", update.send)
	put(b, ",")
	digest_bool(b, "persisted", update.cursor != "")
	put(b, `,"when":{`)
	digest_bool(b, "should_send_telegram", update.send && strings.trim_space(update.reply) != "")
	put(b, "}}")
}

@(private)
digest_next_bytes :: proc(call: ^Digest_Call, snapshot: Digest_Snapshot, update: Digest_Update,
                           now: i64) -> (string, bool) {
	stamp_buf: [clock.TIMESTAMP_BYTES]u8
	stamp := clock.format_rfc3339({now, 0}, .Auto, &stamp_buf)
	b := buffer_start(DIGEST_STATE_BYTES, call.a)
	put(&b, "{")
	digest_string(&b, "lastPostId", update.cursor)
	put(&b, ",")
	digest_string(&b, "updatedAt", stamp)
	put(&b, ",")
	digest_int(&b, "retainedTopicCount", i64(update.retained))
	put(&b, "}")
	if b.failed {return "", false}
	bytes := buffer_text(&b)
	if kv, ok := call.storage.target.(KV_State); ok {
		image, written := digest_kv_write(snapshot.bytes, kv, bytes, stamp, call.a)
		if !written {return "", false}
		bytes = image
	}
	return bytes, len(bytes) <= call.backing_bytes
}
