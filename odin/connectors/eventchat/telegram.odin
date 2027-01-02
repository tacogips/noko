package connector_eventchat

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import evs "../../eventsserve"

@(private)
telegram_id :: proc(s: string) -> bool {
	v, ok := evs.parse_integer(s)
	return ok && v != 0 && (len(s) == 1 || s[0] != '0') &&
		(!strings.has_prefix(s, "-") || (len(s) > 1 && s[1] != '0'))
}

@(private)
telegram_request :: proc(prior: string) -> (string, Param, Param, Param, int) {
	if prior == "" do return "getUpdates", {"offset", "-1"}, {"limit", "1"}, {"timeout", "0"}, 3
	return "getUpdates", {"offset", prior}, {"limit", "100"}, {"timeout", "25"}, 3
}

@(private)
Mention_Bounds :: struct {
	start, stop: int, // UTF-8 byte boundaries, -1 until mapped
	id: string,
}

@(private)
Mention_Point :: struct {
	units: u64,
	bound: ^int, // points into stable per-message scratch
}

// Resolve all mention offsets in one pass over the UTF-8 text. Supplementary
// runes occupy two UTF-16 units; a point inside one has no byte boundary.
@(private)
telegram_mentions :: proc(d: ^evs.Doc, entities: int, text: string, a: runtime.Allocator) -> ([]string, bool) {
	count := d.nodes[entities].count
	bounds, bounds_err := make([]Mention_Bounds, count, a)
	if bounds_err != nil do return nil, false
	defer delete(bounds, a)
	points, points_err := make([dynamic]Mention_Point, 0, 2 * count, a)
	if points_err != nil do return nil, false
	defer delete(points)
	i := 0
	for node := d.nodes[entities].first; node != 0; node = d.nodes[node].sibling {
		bound := &bounds[i]
		i += 1
		bound.start, bound.stop = -1, -1
		if d.nodes[node].kind != .Object do return nil, false
		switch evs.source_text(d, node, "type") {
		case "text_mention":
			user, present := evs.member_of_kind(d, node, "user", .Object)
			if !present do continue
			id := number(d, user, "id")
			if telegram_id(id) do bound.id = id
		case "mention":
			start, start_ok := u64_value(number(d, node, "offset"))
			length, length_ok := u64_value(number(d, node, "length"))
			if !start_ok || !length_ok || length == 0 ||
			   start > u64(len(text)) || length > u64(len(text)) - start {
				continue
			}
			if _, err := append(&points, Mention_Point{start, &bound.start},
			                   Mention_Point{start + length, &bound.stop}); err != nil {
				return nil, false
			}
		}
	}
	slice.sort_by(points[:], proc(i, j: Mention_Point) -> bool { return i.units < j.units })
	at: int
	units: u64
	for point in points {
		for units < point.units && at < len(text) {
			value, width := utf8.decode_rune_in_string(text[at:])
			at += width
			units += 2 if value > 0xffff else 1
		}
		if units == point.units do point.bound^ = at
	}
	// Only a subset of entities become mentions. Size the result exactly.
	valid := 0
	for &bound in bounds {
		if bound.start >= 0 && bound.stop > bound.start do bound.id = text[bound.start:bound.stop]
		if bound.id != "" do valid += 1
	}
	mentions, err := make([]string, valid, a)
	if err != nil || len(mentions) != valid do return nil, false
	next := 0
	for bound in bounds {
		if bound.id != "" {
			mentions[next] = bound.id
			next += 1
		}
	}
	return mentions, true
}

@(private)
telegram_message :: proc(c: ^Client, d: ^evs.Doc, update: int, a: runtime.Allocator) -> (Chat_Message, bool, bool) {
	node, valid := optional_kind(d, update, "message", .Object)
	if !valid || node == 0 do return {}, false, valid
	text, text_ok := optional_kind(d, node, "text", .String)
	if !text_ok || text == 0 do return {}, false, text_ok
	chat, has_chat := evs.member_of_kind(d, node, "chat", .Object)
	if !has_chat do return {}, false, false
	channel := number(d, chat, "id")
	if !telegram_id(channel) do return {}, false, false
	if !channel_allowed(c, channel) do return {}, false, true
	author, author_ok := optional_kind(d, node, "from", .Object)
	if !author_ok || author == 0 do return {}, false, author_ok
	m := Chat_Message{
		channel = channel, id = number(d, node, "message_id"), author = number(d, author, "id"),
		text = d.nodes[text].text,
	}
	if !telegram_id(m.id) || !telegram_id(m.author) do return {}, false, false
	bot, bot_ok := optional_bool(d, author, "is_bot")
	entities, entities_ok := optional_kind(d, node, "entities", .Array)
	if !bot_ok || !entities_ok do return {}, false, false
	m.bot = bot
	if entities != 0 {
		list, valid_mentions := telegram_mentions(d, entities, m.text, a)
		if !valid_mentions do return {}, false, false
		m.mentions = list
	}
	return m, true, true
}

@(private)
Telegram_Row :: struct { node: int, id: u64 }

@(private)
telegram_page :: proc(c: ^Client, r: evs.Remote_Request, d: ^evs.Doc, initial: bool,
                      a: runtime.Allocator) -> evs.Remote_Observation {
	bad := evs.Remote_Observation{ticket = r.ticket, result = .Invalid}
	list, found := evs.member_of_kind(d, 0, "result", .Array)
	limit := 1 if initial else evs.MAX_SOURCE_MESSAGES
	if !found || d.nodes[list].count > limit do return bad
	rows: [evs.MAX_SOURCE_MESSAGES]Telegram_Row
	count := 0
	for row := d.nodes[list].first; row != 0; row = d.nodes[row].sibling {
		id, ok := u64_value(number(d, row, "update_id"))
		if !ok || id == max(u64) do return bad
		rows[count] = {row, id}
		count += 1
	}
	slice.sort_by(rows[:count], proc(i, j: Telegram_Row) -> bool { return i.id < j.id })
	offset, _ := u64_value(r.ticket.predecessor.token)
	next := offset
	events: [evs.MAX_SOURCE_MESSAGES]evs.Remote_Event
	n := 0
	for row, i in rows[:count] {
		if i != 0 && row.id == rows[i-1].id do return bad
		if row.id < offset do continue
		next = row.id + 1
		if initial do continue
		msg, use, good := telegram_message(c, d, row.node, a)
		if !good do return bad
		if !use do continue
		event, encoded := normalize_chat(c.descriptor.binding, msg, len(c.descriptor.channels) > 1, r.now, a)
		if !encoded do return bad
		events[n] = event
		n += 1
	}
	digits: [20]u8
	next_text := r.ticket.predecessor.token if !initial && next == offset else fmt.bprintf(digits[:], "%d", next)
	return page(r, next_text, events[:n])
}
