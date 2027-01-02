package connector_eventchat

import "base:runtime"
import "core:slice"
import "core:strings"
import evs "../../eventsserve"

@(private)
discord_id :: proc(id: string) -> bool {
	n, ok := u64_value(id)
	return ok && n != 0 && id[0] != '0'
}

@(private)
discord_request :: proc(channel, prior: string, a: runtime.Allocator) -> (string, Param, Param, int) {
	path, err := strings.concatenate({"channels/", channel, "/messages"}, a)
	if err != nil do return "", {}, {}, 0
	if prior == "" do return path, {"limit", "1"}, {}, 1
	return path, {"after", prior}, {"limit", "100"}, 2
}

@(private)
Discord_Row :: struct { node: int, id: u64, text: string }

@(private)
discord_message :: proc(d: ^evs.Doc, row: int, channel, id: string, a: runtime.Allocator) -> (Chat_Message, bool, bool) {
	author, has_author := optional_kind(d, row, "author", .Object)
	if !has_author || author == 0 do return {}, false, has_author
	author_id := evs.source_text(d, author, "id")
	if !discord_id(author_id) do return {}, false, false
	bot, bot_ok := optional_bool(d, author, "bot")
	mentions, mentions_ok := optional_kind(d, row, "mentions", .Array)
	text, text_ok := optional_kind(d, row, "content", .String)
	if !bot_ok || !mentions_ok || !text_ok do return {}, false, false
	m := Chat_Message{channel = channel, id = id, author = author_id, bot = bot}
	if text != 0 do m.text = d.nodes[text].text
	if mentions != 0 {
		list, err := make([dynamic]string, 0, d.nodes[mentions].count, a)
		if err != nil do return {}, false, false
		for n := d.nodes[mentions].first; n != 0; n = d.nodes[n].sibling {
			user := evs.source_text(d, n, "id")
			if !discord_id(user) do return {}, false, false
			if _, append_err := append(&list, user); append_err != nil do return {}, false, false
		}
		m.mentions = list[:]
	}
	return m, true, true
}

@(private)
discord_allowed :: proc(b: evs.Source_Binding, m: Chat_Message) -> bool {
	if (b.ignore_bots && m.bot) || (b.ignore_self && b.bot == m.author) do return false
	if !b.require_mention do return true
	for mention in m.mentions {
		if mention == b.bot do return true
	}
	return false
}

@(private)
discord_page :: proc(c: ^Client, r: evs.Remote_Request, d: ^evs.Doc, initial: bool,
                     a: runtime.Allocator) -> evs.Remote_Observation {
	bad := evs.Remote_Observation{ticket = r.ticket, result = .Invalid}
	limit := 1 if initial else evs.MAX_SOURCE_MESSAGES
	if d.nodes[0].kind != .Array || d.nodes[0].count > limit do return bad
	channel := c.descriptor.binding.channel
	rows: [evs.MAX_SOURCE_MESSAGES]Discord_Row
	count := 0
	for row := d.nodes[0].first; row != 0; row = d.nodes[row].sibling {
		text := evs.source_text(d, row, "id")
		if !discord_id(text) || !channel_consistent(d, row, "channel_id", channel) ||
		   !channel_consistent(d, row, "channel", channel) {
		return bad
	}
		id, _ := u64_value(text)
		rows[count] = {row, id, text}
		count += 1
	}
	slice.sort_by(rows[:count], proc(i, j: Discord_Row) -> bool { return i.id < j.id })
	prior, _ := u64_value(r.ticket.predecessor.token)
	next := "0" if initial else r.ticket.predecessor.token
	events: [evs.MAX_SOURCE_MESSAGES]evs.Remote_Event
	n := 0
	for row, i in rows[:count] {
		if i != 0 && row.id == rows[i-1].id do return bad
		if row.id <= prior do continue
		next = row.text
		if initial do continue
		msg, use, good := discord_message(d, row.node, channel, row.text, a)
		if !good do return bad
		if !use || !discord_allowed(c.descriptor.binding, msg) do continue
		event, encoded := normalize_chat(c.descriptor.binding, msg, false, r.now, a)
		if !encoded do return bad
		events[n] = event
		n += 1
	}
	return page(r, next, events[:n])
}
