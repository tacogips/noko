package connector_eventchat

import "base:runtime"
import "core:fmt"
import "core:strings"
import evs "../../eventsserve"

@(private)
SLACK_PAGES :: 10
@(private)
SLACK_PROBES :: 128
@(private)
SLACK_SCALE :: 1_000_000

@(private)
Slack_Time :: struct { seconds: u64, fraction: string }

@(private)
slack_timestamp :: proc(text: string) -> (Slack_Time, bool) {
	if !valid_token(text) do return {}, false
	seconds, fraction, dot := cut_on(text, ".")
	n, good := u64_value(seconds)
	if !dot || !good || fraction == "" do return {}, false
	for i in 0 ..< len(fraction) {
		if fraction[i] < '0' || fraction[i] > '9' do return {}, false
	}
	return {n, strings.trim_right(fraction, "0")}, true
}

@(private)
slack_cmp :: proc(left, right: Slack_Time) -> int {
	if left.seconds != right.seconds do return -1 if left.seconds < right.seconds else 1
	// Treat missing trailing digits as zero. After trailing zero removal,
	// lexicographic comparison is the exact fractional comparison.
	if left.fraction == right.fraction do return 0
	return -1 if left.fraction < right.fraction else 1
}

@(private)
slack_ticks :: proc(value: Slack_Time) -> u128 {
	fraction: u64
	for i in 0 ..< 6 {
		fraction *= 10
		if i < len(value.fraction) do fraction += u64(value.fraction[i] - '0')
	}
	// A u64 second count times one million plus six digits fits in u128.
	return u128(value.seconds) * SLACK_SCALE + u128(fraction)
}

@(private)
slack_tick_text :: proc(ticks: u128, a: runtime.Allocator) -> string {
	if ticks / SLACK_SCALE > u128(max(u64)) do return ""
	digits: [27]u8
	text := fmt.bprintf(digits[:], "%d.%06d", u64(ticks / SLACK_SCALE), u64(ticks % SLACK_SCALE))
	owned, err := strings.clone(text, a)
	return owned if err == nil else ""
}

@(private)
Slack_State :: struct {
	at: int,
	cursors: [SLACK_PAGES]string,
	probing: bool,
	probes: int,
	low, high, middle, oldest: u128,
	has_oldest: bool,
	high_water: string,
	now: i64,
	count: int,
	rows: [evs.MAX_SOURCE_MESSAGES]Slack_Retained,
}

@(private)
Slack_Retained :: struct {
	event: evs.Remote_Event,
	time: Slack_Time, // fraction borrows event.route.message_id
}

@(private)
slack_rows_clear :: proc(c: ^Client) {
	s := c.slack
	for row in s.rows[:s.count] {
		delete(row.event.envelope, c.allocator)
		delete(row.event.route.message_id, c.allocator)
	}
	delete(s.high_water, c.allocator)
	s.count, s.high_water = 0, ""
}

@(private)
slack_clear :: proc(c: ^Client) {
	s := c.slack
	slack_rows_clear(c)
	for cursor in s.cursors[:s.at] do delete(cursor, c.allocator)
	s^ = {}
}

@(private)
slack_request :: proc(c: ^Client, prior: string, params: ^[5]Param, a: runtime.Allocator) -> int {
	s := c.slack
	params[0], params[1], params[2] = {"channel", c.descriptor.binding.channel}, {"inclusive", "false"}, {"limit", "1"}
	if prior == "" do return 3
	params[2], params[3] = {"limit", "200"}, {"oldest", prior}
	if s.probing {
		if s.probes >= SLACK_PROBES || s.low > s.high do return 0
		s.middle = s.low + (s.high - s.low) / 2
		latest := slack_tick_text(s.middle + 1, a)
		if latest == "" do return 0
		params[4] = {"latest", latest}
		return 5
	}
	if s.at > 0 {
		params[4] = {"cursor", s.cursors[s.at-1]}
		return 5
	}
	return 4
}

@(private)
slack_message :: proc(d: ^evs.Doc, row: int, channel, stamp: string, a: runtime.Allocator) -> (Chat_Message, bool, bool) {
	user, user_ok := optional_kind(d, row, "user", .String)
	bot, bot_ok := optional_kind(d, row, "bot_id", .String)
	subtype, subtype_ok := optional_kind(d, row, "subtype", .String)
	text, text_ok := optional_kind(d, row, "text", .String)
	if !user_ok || !bot_ok || !subtype_ok || !text_ok do return {}, false, false
	if user == 0 do return {}, false, true
	author := d.nodes[user].text
	if !valid_token(author) || (bot != 0 && !valid_token(d.nodes[bot].text)) do return {}, false, false
	m := Chat_Message{channel = channel, id = stamp, author = author, bot = bot != 0}
	if subtype != 0 && d.nodes[subtype].text == "bot_message" do m.bot = true
	if text != 0 do m.text = d.nodes[text].text
	mentions := make([dynamic]string, a)
	start := -1
	for i in 0 ..< len(m.text) {
		switch m.text[i] {
		case '<':
			if i + 1 < len(m.text) && m.text[i+1] == '@' do start = i + 2
		case '>':
			if start < 0 do continue
			id, _, _ := cut_on(m.text[start:i], "|")
			start = -1
			if identifier(id) {
				if _, err := append(&mentions, id); err != nil do return {}, false, false
			}
		}
	}
	m.mentions = mentions[:]
	return m, true, true
}

@(private)
slack_retain :: proc(c: ^Client, b: evs.Source_Binding, msg: Chat_Message, at: Slack_Time,
                      a: runtime.Allocator) -> bool {
	s := c.slack
	slot := s.count
	for row, i in s.rows[:s.count] {
		order := slack_cmp(at, row.time)
		if order == 0 {
			// Different content or spelling at an equal instant is ambiguous.
			event, ok := normalize_chat(b, msg, false, s.now, a)
			return ok && event.envelope == row.event.envelope
		}
		if order < 0 {
			slot = i
			break
		}
	}
	if slot == len(s.rows) do return true
	event := normalize_chat(b, msg, false, s.now, a) or_return
	envelope, err := strings.clone(event.envelope, c.allocator)
	if err != nil do return false
	stamp, stamp_err := strings.clone(msg.id, c.allocator)
	if stamp_err != nil {
		delete(envelope, c.allocator)
		return false
	}
	if s.count == len(s.rows) {
		last := s.rows[s.count-1]
		delete(last.event.envelope, c.allocator)
		delete(last.event.route.message_id, c.allocator)
	} else {
		s.count += 1
	}
	copy(s.rows[slot+1:s.count], s.rows[slot:s.count-1])
	stored, _ := slack_timestamp(stamp)
	s.rows[slot] = {{envelope, {b.channel, stamp}}, stored}
	return true
}

@(private)
slack_candidate :: proc(c: ^Client, r: evs.Remote_Request) -> evs.Remote_Observation {
	s := c.slack
	next := s.high_water
	if s.count == len(s.rows) do next = s.rows[s.count-1].event.route.message_id
	if next == "" do next = r.ticket.predecessor.token
	events: [evs.MAX_SOURCE_MESSAGES]evs.Remote_Event
	for row, i in s.rows[:s.count] do events[i] = row.event
	return page(r, next, events[:s.count])
}

@(private)
slack_page :: proc(c: ^Client, r: evs.Remote_Request, d: ^evs.Doc, initial: bool,
                   a: runtime.Allocator) -> evs.Remote_Observation {
	bad := evs.Remote_Observation{ticket = r.ticket, result = .Invalid}
	again := evs.Remote_Observation{ticket = r.ticket, result = .Continue}
	s := c.slack
	if s.at == 0 && !s.probing do s.now = r.now
	b := c.descriptor.binding
	prior, _ := slack_timestamp(r.ticket.predecessor.token)
	list, found := evs.member_of_kind(d, 0, "messages", .Array)
	limit := 1 if initial else 200
	if !found || d.nodes[list].count > limit || !channel_consistent(d, 0, "channel", b.channel) do return bad
	for row := d.nodes[list].first; row != 0; row = d.nodes[row].sibling {
		stamp := evs.source_text(d, row, "ts")
		value, good := slack_timestamp(stamp)
		if !good || !channel_consistent(d, row, "channel", b.channel) ||
		   !channel_consistent(d, row, "channel_id", b.channel) {
		return bad
	}
		if initial do return page(r, stamp, nil)
		if slack_cmp(value, prior) <= 0 do continue
		ticks := slack_ticks(value)
		if s.probing && ticks > s.middle do return bad
		if !s.has_oldest || ticks < s.oldest {
			s.oldest, s.has_oldest = ticks, true
		}
		high, _ := slack_timestamp(s.high_water)
		if s.high_water == "" || slack_cmp(value, high) > 0 {
			owned, err := strings.clone(stamp, c.allocator)
			if err != nil do return bad
			delete(s.high_water, c.allocator)
			s.high_water = owned
		}
		msg, use, valid := slack_message(d, row, b.channel, stamp, a)
		if !valid || (use && !slack_retain(c, b, msg, value, a)) do return bad
	}
	if initial {
		if r.now < 0 do return bad
		return page(r, slack_tick_text(u128(r.now) * SLACK_SCALE, a), nil)
	}
	more, more_valid := optional_bool(d, 0, "has_more")
	meta, meta_valid := optional_kind(d, 0, "response_metadata", .Object)
	if !more_valid || !meta_valid do return bad
	cursor: string
	if meta != 0 {
		n, valid := optional_kind(d, meta, "next_cursor", .String)
		if !valid do return bad
		if n != 0 do cursor = d.nodes[n].text
	}
	if (more && cursor == "") || (cursor != "" && !valid_token(cursor)) do return bad
	for observed in s.cursors[:s.at] {
		if cursor == observed do return bad
	}

	if s.probing {
		s.probes += 1
		if cursor == "" && s.high_water != "" do return slack_candidate(c, r)
		if cursor != "" {
			if s.middle == 0 do return bad
			s.high = s.middle - 1
		} else {
			s.low = s.middle + 1
		}
		if s.low > s.high || s.probes >= SLACK_PROBES do return bad
		slack_rows_clear(c)
		return again
	}
	if cursor == "" do return slack_candidate(c, r)
	saved, err := strings.clone(cursor, c.allocator)
	if err != nil do return bad
	s.cursors[s.at] = saved
	s.at += 1
	if s.at < SLACK_PAGES do return again
	s.low, s.high = slack_ticks(prior) + 1, s.oldest
	if !s.has_oldest || s.low > s.high do return bad
	s.probing = true
	slack_rows_clear(c)
	return again
}
