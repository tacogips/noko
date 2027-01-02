package eventsserve

import "base:runtime"
import "core:slice"
import "core:strings"

MAX_SOURCE_RECORD :: 9 * 1024 * 1024
MAX_SOURCE_MESSAGES :: 100
MAX_SOURCE_TOKEN :: 4096

Source_Frame :: enum { Partial, Complete, Oversize }

// Returns bytes through the first line feed. Later lines remain unread.
source_frame :: proc(chunk: []u8, accumulated: int) -> (int, Source_Frame) {
	last := strings.index_byte(string(chunk), '\n')
	count := len(chunk) if last < 0 else last
	if accumulated < 0 || count > MAX_SOURCE_RECORD - accumulated do return 0, .Oversize
	if last < 0 do return count, .Partial
	return count + 1, .Complete
}

// A page and all its envelopes borrow the caller's arena.
Source_Page :: struct {
	next: string,
	events: [dynamic]string,
}

@(private)
source_token :: proc(s: string) -> bool {
	return s != "" && len(s) <= MAX_SOURCE_TOKEN && strings.index_byte(s, 0) < 0
}

// Normalizes one checked chat message object. A valid filtered message returns
// an empty event. The record lane uses a nil descriptor and keeps its wire IDs.
normalize_chat :: proc(d: ^Doc, node: int, binding: Source_Binding, now: i64, a: runtime.Allocator,
	remote: ^Remote_Descriptor = nil) -> (out: Remote_Event, ok: bool) {
	if d.nodes[node].kind != .Object || d.nodes[node].count != 7 ||
	   source_text(d, node, "platform") != SOURCE_NAMES[binding.adapter] {
		return {}, false
	}
	channel := source_text(d, node, "channel")
	id := source_text(d, node, "message_id")
	author := source_text(d, node, "author_id")
	if !source_token(channel) || !source_token(id) || !source_token(author) ||
	   (binding.channel != "" && binding.channel != channel) {
		return {}, false
	}
	_ = member_of_kind(d, node, "text", .String) or_return
	bot := member(d, node, "author_is_bot") or_return
	if d.nodes[bot].kind != .True && d.nodes[bot].kind != .False do return {}, false
	mentions := member_of_kind(d, node, "mentions", .Array) or_return
	mentioned := false
	for item := d.nodes[mentions].first; item != 0; item = d.nodes[item].sibling {
		if d.nodes[item].kind != .String do return {}, false
		mentioned |= d.nodes[item].text == binding.bot
	}
	if remote != nil && !remote_has_channel(remote^, channel) do return {}, true
	if (binding.ignore_bots && d.nodes[bot].kind == .True) || (binding.ignore_self && author == binding.bot) ||
	   (binding.require_mention && !mentioned) {
		return {}, true
	}
	payload := writer(a, MAX_ENVELOPE_BYTES)
	render(d, node, &payload)
	if payload.failed do return {}, false
	route := Remote_Route{channel, id}
	qualified := remote != nil && binding.adapter == .Telegram && len(remote.channels) > 1
	event_id := chat_event_id(binding.id, route, qualified, a) or_return
	envelope := source_envelope(binding.id, event_id, now, string(payload.bytes[:]), a) or_return
	return {envelope, route}, true
}

chat_event_id :: proc(source: string, route: Remote_Route, qualified: bool, a: runtime.Allocator) -> (string, bool) {
	suffix := route.message_id
	hash: [64]u8
	if qualified {
		hash = digest_text(digest_fields({"noko.events.chat-route.v1", route.channel, route.message_id}))
		suffix = string(hash[:])
	}
	value, err := strings.concatenate({source, ":", suffix}, a)
	return value, err == nil
}

@(private)
record_chat :: proc(d: ^Doc, binding: Source_Binding, page: ^Source_Page, now: i64, a: runtime.Allocator) -> bool {
	messages := member_of_kind(d, 0, "messages", .Array) or_return
	if d.nodes[messages].count > MAX_SOURCE_MESSAGES do return false
	for node := d.nodes[messages].first; node != 0; node = d.nodes[node].sibling {
		event := normalize_chat(d, node, binding, now, a) or_return
		if event.envelope != "" {
			if _, err := append(&page.events, event.envelope); err != nil do return false
		}
	}
	return true
}

// Normalizes joined rooms from one sync object into the caller's page.
normalize_matrix :: proc(d: ^Doc, payload: int, binding: Source_Binding, page: ^Source_Page, initial: bool,
	now: i64, a: runtime.Allocator, remote: ^Remote_Descriptor = nil) -> bool {
	if d.nodes[payload].kind != .Object do return false
	rooms, present := member(d, payload, "rooms")
	if !present do return true
	if d.nodes[rooms].kind != .Object do return false
	join, joined := member(d, rooms, "join")
	if !joined do return true
	if d.nodes[join].kind != .Object do return false
	ordered, err := make([]Node, d.nodes[join].count, a)
	if err != nil do return false
	n := 0
	for node := d.nodes[join].first; node != 0; node = d.nodes[node].sibling {
		ordered[n] = d.nodes[node]
		n += 1
	}
	slice.sort_by(ordered, proc(i, j: Node) -> bool { return i.key < j.key })
	for room in ordered {
		if !source_token(room.key) || room.kind != .Object do return false
		if remote != nil && !remote_has_channel(remote^, room.key) do continue
		room_node := member(d, join, room.key) or_return
		timeline, exists := member(d, room_node, "timeline")
		if !exists do continue
		if d.nodes[timeline].kind != .Object do return false
		if remote != nil && !initial && source_bool(d, timeline, "limited") do return false
		events := member_of_kind(d, timeline, "events", .Array) or_return
		index := 0
		for event := d.nodes[events].first; event != 0; event = d.nodes[event].sibling {
			if d.nodes[event].kind != .Object do return false
			id, has_id := member(d, event, "event_id")
			if has_id && (d.nodes[id].kind != .String || !source_token(d.nodes[id].text)) do return false
			if !initial {
				value := writer(a, MAX_ENVELOPE_BYTES)
				put(&value, `{"event":`)
				render(d, event, &value)
				put(&value, `,"room_id":`)
				put_quoted(&value, room.key)
				put(&value, `,"since":`)
				put_quoted(&value, page.next)
				put(&value, "}")
				key := writer(a, MAX_ENVELOPE_BYTES)
				put(&key, binding.id)
				put(&key, ":")
				if has_id {
					put(&key, d.nodes[id].text)
				} else {
					ordinal := writer(a, 24)
					put_integer(&ordinal, i64(index))
					hash := digest_text(digest_fields({page.next, room.key, string(ordinal.bytes[:])}))
					if ordinal.failed do return false
					put(&key, "missing:")
					put(&key, string(hash[:]))
				}
				if key.failed || value.failed do return false
				envelope := source_envelope(binding.id, string(key.bytes[:]), now, string(value.bytes[:]), a) or_return
				if _, append_err := append(&page.events, envelope); append_err != nil do return false
				if len(page.events) > MAX_SOURCE_MESSAGES * 10 do return false
			}
			index += 1
		}
	}
	return true
}

recording_page :: proc(line: []u8, binding: Source_Binding, since: string, now: i64, a: runtime.Allocator) -> (out: Source_Page, ok: bool) {
	if len(line) > MAX_SOURCE_RECORD do return {}, false
	d := parse(line, a, MAX_CONFIG_DEPTH) or_return
	if d.nodes[0].kind != .Object do return {}, false
	page: Source_Page
	page.events = make([dynamic]string, a)
	if binding.adapter == .Webhooky {
		t := member_of_kind(&d, 0, "t", .Number) or_return
		seconds := parse_integer(d.nodes[t].text) or_return
		payload := member(&d, 0, "payload") or_return
		if fetched, found := member(&d, 0, "fetched"); found {
			if d.nodes[fetched].kind != .True && d.nodes[fetched].kind != .False do return {}, false
			if d.nodes[fetched].kind == .True && !binding.include_fetched do return page, true
		}
		value := writer(a, MAX_ENVELOPE_BYTES)
		render(&d, payload, &value)
		if value.failed do return {}, false
		payload_text := string(value.bytes[:])
		put(&value, ".")
		put_integer(&value, seconds)
		if value.failed do return {}, false
		hash := digest_text(digest_bytes(value.bytes[:]))
		event_id, err := strings.concatenate({binding.id, ":", string(hash[:])}, a)
		if err != nil do return {}, false
		// The writer may have grown while computing the hash.
		payload_text = string(value.bytes[:len(payload_text)])
		envelope := source_envelope(binding.id, event_id, seconds, payload_text, a) or_return
		if _, append_err := append(&page.events, envelope); append_err != nil do return {}, false
		return page, true
	}
	if source_text(&d, 0, "source_id") != binding.id || source_text(&d, 0, "adapter") != SOURCE_NAMES[binding.adapter] ||
	   source_text(&d, 0, "account") != binding.account {
			return {}, false
		}
	if _, found := member(&d, 0, "channel"); found || binding.channel != "" {
		channel := member_of_kind(&d, 0, "channel", .String) or_return
		if d.nodes[channel].text != binding.channel do return {}, false
	}
	prior := member(&d, 0, "since") or_return
	if since == "" {
		if d.nodes[prior].kind != .Null do return {}, false
	} else if d.nodes[prior].kind != .String || d.nodes[prior].text != since {
		return {}, false
	}
	page.next = source_text(&d, 0, "next")
	if !source_token(page.next) || page.next == since do return {}, false
	valid: bool
	if binding.adapter == .Matrix {
		payload := member_of_kind(&d, 0, "payload", .Object) or_return
		valid = normalize_matrix(&d, payload, binding, &page, since == "", now, a)
	} else {
		valid = record_chat(&d, binding, &page, now, a)
	}
	return page, valid
}
