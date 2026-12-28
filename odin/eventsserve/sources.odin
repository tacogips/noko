package eventsserve

import "base:runtime"
import "core:strings"

Source_Adapter :: enum { Unknown, File_Change, Telegram, Discord, Slack, Matrix, Webhooky }

SOURCE_NAMES := #partial [Source_Adapter]string{
	.File_Change = "file-change", .Telegram = "telegram", .Discord = "discord",
	.Slack = "slack", .Matrix = "matrix", .Webhooky = "webhooky",
}

source_adapter :: proc(name: string) -> Source_Adapter {
	for text, adapter in SOURCE_NAMES {
		if text != "" && text == name do return adapter
	}
	return .Unknown
}

source_relative :: proc(path: string) -> bool {
	if path == "" || len(path) > 1024 || strings.index_byte(path, 0) >= 0 do return false
	rest := path
	for {
		end := strings.index_byte(rest, '/')
		component := rest if end < 0 else rest[:end]
		if component == "" || component == "." || component == ".." || len(component) > 255 do return false
		if end < 0 do return true
		rest = rest[end+1:]
	}
}

source_text :: proc(d: ^Doc, at: int, name: string) -> string {
	node, found := member_of_kind(d, at, name, .String)
	return d.nodes[node].text if found else ""
}

source_bool :: proc(d: ^Doc, at: int, name: string) -> bool {
	node := member_of_kind(d, at, name, .True) or_return
	return node != 0
}

Source_Binding :: struct {
	id, account, channel, endpoint, cursor, bot: string,
	adapter: Source_Adapter,
	ignore_bots, ignore_self, require_mention, include_fetched: bool,
}

SOURCE_MUTANT :: #config(EVENTSSERVE_SOURCE_MUTANT, "")

source_allowed :: proc(granted, stopped: bool) -> bool {
	when SOURCE_MUTANT == "skip_grant" { return !stopped }
	when SOURCE_MUTANT == "after_stop" { return granted }
	return granted && !stopped
}

source_commit_allowed :: proc(remaining: int, marked: bool) -> bool {
	when SOURCE_MUTANT == "early_commit" { return !marked }
	return remaining == 0 && !marked
}

source_checkpoint_slot :: proc(source: int) -> int {
	when SOURCE_MUTANT == "shared_cursor" { return 0 }
	return source
}

// Encode one complete admitted envelope in the caller's allocator.
source_envelope :: proc(source, id: string, seconds: i64, payload: string, a: runtime.Allocator) -> (string, bool) {
	out := writer(a, MAX_ENVELOPE_BYTES)
	put(&out, `{"event_id":`)
	put_quoted(&out, id)
	put(&out, `,"occurred_at":`)
	put_integer(&out, seconds)
	put(&out, `,"payload":`)
	put(&out, payload)
	put(&out, `,"source_id":`)
	put_quoted(&out, source)
	put(&out, "}")
	if out.failed || id == "" do return "", false
	return string(out.bytes[:]), true
}

// Source receipt equality excludes observation time and the Matrix sync token.
source_same_content :: proc(a: ^Doc, b: ^Doc, ea, eb: Envelope, matrix_event: bool, alloc: runtime.Allocator) -> bool {
	if ea.source_id != eb.source_id || ea.event_id != eb.event_id do return false
	left, right := writer(alloc, MAX_ENVELOPE_BYTES), writer(alloc, MAX_ENVELOPE_BYTES)
	if matrix_event {
		if source_text(a, ea.payload, "room_id") != source_text(b, eb.payload, "room_id") ||
		   a.nodes[ea.payload].count != 3 || b.nodes[eb.payload].count != 3 ||
		   !source_has_since(a, ea.payload) || !source_has_since(b, eb.payload) {
			return false
		}
		x := member(a, ea.payload, "event") or_return
		y := member(b, eb.payload, "event") or_return
		render(a, x, &left)
		render(b, y, &right)
	} else {
		render(a, ea.payload, &left)
		render(b, eb.payload, &right)
	}
	return !left.failed && !right.failed && string(left.bytes[:]) == string(right.bytes[:])
}

@(private)
source_has_since :: proc(d: ^Doc, at: int) -> bool {
	_, found := member_of_kind(d, at, "since", .String)
	return found
}

// Computes duplicate identity for an already admitted envelope. Matrix carries
// the delivery token alongside the semantic event.
source_content :: proc(d: ^Doc, e: Envelope, matrix_event: bool, a: runtime.Allocator) -> (out: Digest, ok: bool) {
	w := writer(a, MAX_ENVELOPE_BYTES)
	room := ""
	if matrix_event {
		event := member(d, e.payload, "event") or_return
		room = source_text(d, e.payload, "room_id")
		render(d, event, &w)
	} else {
		render(d, e.payload, &w)
	}
	if w.failed do return
	return digest_fields({e.source_id, e.event_id, room, string(w.bytes[:])}), true
}
