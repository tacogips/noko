// The events serve consumer uses the account-wide sync feed and grant filter.
// Specialist jobs keep their own room/message selection and send policy.
package connector_matrix

import "base:runtime"
import "core:mem"
import "core:slice"
import evs "../../eventsserve"
import chat "../eventchat"
import transport "../transport"

// Fits Ees_Remote_Driver.exchange. r.state is an open eventchat.Client for
// Matrix_Sync, joined and closed by the serve owner.
event_exchange :: proc(_: rawptr, r: evs.Remote_Request) -> evs.Remote_Observation {
	out := evs.Remote_Observation{ticket = r.ticket, result = .Invalid}
	c := (^chat.Client)(r.state)
	if !chat.request_valid(c, r, .Matrix_Sync) do return out
	req := r
	if chat.request_cancelled(&req) {
		out.result = .Unknown
		return out
	}
	response, failure := chat.matrix_get(c, &req)
	defer transport.response_destroy(&response)
	if chat.request_cancelled(&req) {
		out.result = .Unknown
		return out
	}
	out.result = chat.transport_result(response.status, failure)
	if out.result != .Page do return out
	out.result = .Invalid
	scratch: mem.Dynamic_Arena
	a := chat.scratch_open(c, &scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	d, parsed := evs.parse(response.body, a, evs.MAX_CONFIG_DEPTH)
	if !parsed do return out
	defer evs.destroy(&d)
	candidate := event_page(c, r, &d, a)
	if chat.request_cancelled(&req) do return {ticket = r.ticket, result = .Unknown}
	return candidate
}

@(private)
event_optional :: proc(d: ^evs.Doc, row: int, key: string, kind: evs.Kind) -> (int, bool) {
	n, found := evs.member(d, row, key)
	return n, !found || d.nodes[n].kind == kind
}

@(private)
event_room_consistent :: proc(d: ^evs.Doc, row: int, room: string) -> bool {
	node, found := evs.member(d, row, "room_id")
	return !found || (d.nodes[node].kind == .String && d.nodes[node].text == room)
}

@(private)
event_page :: proc(c: ^chat.Client, r: evs.Remote_Request, d: ^evs.Doc,
                   a: runtime.Allocator) -> evs.Remote_Observation {
	out := evs.Remote_Observation{ticket = r.ticket, result = .Invalid}
	next := evs.source_text(d, 0, "next_batch")
	if !chat.valid_token(next) do return out
	initial := r.ticket.predecessor.token == ""
	rooms, good := event_optional(d, 0, "rooms", .Object)
	if !good do return out
	if rooms == 0 do return chat.page(r, next, nil)
	joined, valid := event_optional(d, rooms, "join", .Object)
	if !valid do return out
	if joined == 0 do return chat.page(r, next, nil)
	ordered, err := make([dynamic]evs.Node, 0, d.nodes[joined].count, a)
	if err != nil do return out
	for room := d.nodes[joined].first; room != 0; room = d.nodes[room].sibling {
		if chat.channel_allowed(c, d.nodes[room].key) {
			if _, append_err := append(&ordered, d.nodes[room]); append_err != nil do return out
		}
	}
	slice.sort_by(ordered[:], proc(i, j: evs.Node) -> bool { return i.key < j.key })
	events := make([dynamic]evs.Remote_Event, a)
	for room in ordered {
		if room.kind != .Object do return out
		room_node, _ := evs.member(d, joined, room.key)
		timeline, timeline_ok := event_optional(d, room_node, "timeline", .Object)
		if !timeline_ok do return out
		if timeline == 0 do continue
		if limited, present := evs.member(d, timeline, "limited"); present {
			#partial switch d.nodes[limited].kind {
			case .True:
				// A baseline intentionally discards history. A later gap has
				// no live gap-filling authority and cannot advance this reader.
				if !initial do return out
			case .False:
			case:
				return out
			}
		}
		list, has_events := evs.member_of_kind(d, timeline, "events", .Array)
		if !has_events do return out
		index := 0
		for row := d.nodes[list].first; row != 0; row = d.nodes[row].sibling {
			if d.nodes[row].kind != .Object || !event_room_consistent(d, row, room.key) do return out
			if content, present := evs.member_of_kind(d, row, "content", .Object); present {
				if !event_room_consistent(d, content, room.key) do return out
				if relation, linked := evs.member_of_kind(d, content, "m.relates_to", .Object); linked {
					if !event_room_consistent(d, relation, room.key) do return out
				}
			}
			event_id, has_id := evs.member(d, row, "event_id")
			if has_id && (d.nodes[event_id].kind != .String || !chat.valid_token(d.nodes[event_id].text)) do return out
			if !initial {
				if len(events) == evs.MAX_SOURCE_MESSAGES * 10 do return out
				envelope, encoded := normalize_sync_event(r, d, row, event_id, room.key, next, index, a)
				if !encoded do return out
				if _, append_err := append(&events, evs.Remote_Event{envelope = envelope}); append_err != nil do return out
			}
			index += 1
		}
	}
	return chat.page(r, next, events[:])
}

@(private)
normalize_sync_event :: proc(r: evs.Remote_Request, d: ^evs.Doc, row, id: int, room, next: string,
                             index: int, a: runtime.Allocator) -> (string, bool) {
	value := evs.writer(a, evs.MAX_ENVELOPE_BYTES)
	evs.put(&value, `{"event":`)
	evs.render(d, row, &value)
	evs.put(&value, `,"room_id":`)
	evs.put_quoted(&value, room)
	evs.put(&value, `,"since":`)
	evs.put_quoted(&value, next)
	evs.put(&value, "}")
	key := evs.writer(a, evs.MAX_ENVELOPE_BYTES)
	evs.put(&key, r.descriptor.binding.id)
	evs.put(&key, ":")
	if id != 0 {
		evs.put(&key, d.nodes[id].text)
	} else {
		ordinal := evs.writer(a, 24)
		evs.put_integer(&ordinal, i64(index))
		if ordinal.failed do return "", false
		digest := evs.digest_text(evs.digest_fields({next, room, string(ordinal.bytes[:])}))
		evs.put(&key, "missing:")
		evs.put(&key, string(digest[:]))
	}
	if value.failed || key.failed do return "", false
	return evs.source_envelope(r.descriptor.binding.id, string(key.bytes[:]), r.now, string(value.bytes[:]), a)
}
