#+build darwin
package tui

// Painting of the topic and Needs You screens. Text from a store reaches the
// screen only through ui.line, which replaces control characters. Every write
// into a row buffer is bounded and ends on a whole character.

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:unicode/utf8"
import ui "../../vendor/neko"
import input "../terminalinput"
import tc "../tuicontrol"

// Characters of a turn ID in its prompt.
@(private)
SHORT_ID :: 13
@(private)
MESSAGE_PROMPT :: "Message> "
// One list row before it is clipped to the screen.
@(private)
DESK_ROW_BYTES :: 1024

@(private)
desk_notice_text :: proc(notice: tc.Desk_Notice) -> string {
	switch notice {
	case .None:         return ""
	case .Not_Done:     return "nothing was done"
	case .Changed:      return "it changed; nothing was done"
	case .Not_Eligible: return "not possible now"
	case .In_Progress:  return "this answer is already running"
	case .Full:         return "four are running; wait for one to end"
	case .Repeat_Key:   return "press the key again"
	case .No_Launch:    return "start with --authorize-launch to do this"
	case .Empty:        return "the message is empty"
	case .Not_Started:  return "could not start; nothing was sent"
	}
	return ""
}

// The text of an open confirmation, borrowed from buf.
@(private)
desk_prompt_text :: proc(buf: []u8, v: ^Desk_View) -> string {
	subject := v.core.subject
	id := string(subject.id[:subject.used])
	switch v.core.act {
	case .Cancel:     return fmt.bprintf(buf, "Cancel turn %s? y yes / n no", id[:min(len(id), SHORT_ID)])
	case .Approve:    return fmt.bprintf(buf, "Approve %s? y yes / n no", id)
	case .Reject:     return fmt.bprintf(buf, "Reject %s? y yes / n no", id)
	case .Answer_Yes: return fmt.bprintf(buf, "Answer yes to run %s? y yes / n no", id)
	case .Answer_No:  return fmt.bprintf(buf, "Answer no to run %s? y yes / n no", id)
	case .None, .Send:
	}
	return ""
}

@(private)
desk_hints :: proc(v: ^Desk_View) -> string {
	if v.open {
		#partial switch v.row.kind {
		case .Turn:     return "j/k scroll   m write   c cancel   b back   q quit"
		case .Approval: return "j/k scroll   a approve   x reject   b back   q quit"
		case .Question: return "j/k scroll   a yes   x no   b back   q quit"
		}
	}
	if v.screen == .Topic {return "j/k move   Enter open   m write   c cancel   b back   q quit"}
	return "j/k move   Enter open   r refresh   q quit"
}

// Appends what fits and keeps the text whole characters.
@(private)
desk_put :: proc(buf: []u8, used: ^int, parts: ..string) {
	for part in parts {used^ += copy(buf[used^:], part)}
	for used^ > 0 && !utf8.valid_string(string(buf[:used^])) {used^ -= 1}
}

@(private)
desk_left :: proc(v: ^Desk_View, row: Desk_Row) -> i64 {
	return tc.expiry_left(row.created, v.source.unix_now(), APPROVAL_SECONDS)
}

// The columns a cluster takes when ui.line draws it.
@(private)
desk_cells :: proc(cluster: string, width: int) -> int {
	for r in cluster {
		if r < 32 || (r >= 127 && r <= 159) {return 1}
	}
	if width < 1 || width > 2 || len(cluster) > input.MAX_CLUSTER {return 1}
	return width
}

// Lines of at most width columns, cut between grapheme clusters. They borrow
// text or a, which is an arena. False when memory ran out.
@(private)
desk_wrap :: proc(text: string, width: int, a: mem.Allocator) -> (lines: []string, ok: bool) {
	if width <= 0 {return nil, true}
	out, err := make([dynamic]string, a)
	if err != nil {return}
	rest := text
	for {
		line, more := rest, false
		if at := strings.index_byte(rest, '\n'); at >= 0 {
			line, rest, more = rest[:at], rest[at + 1:], true
		}
		if len(line) > 0 && line[len(line) - 1] == '\r' {line = line[:len(line) - 1]}
		// An invalid byte would hide the whole line.
		if !utf8.valid_string(line) {
			valid, verr := strings.to_valid_utf8(line, "?", a)
			if verr != nil {return}
			line = valid
		}
		if strings.index_byte(line, '\t') >= 0 {
			spaced, serr := make([]u8, len(line), a)
			if serr != nil {return}
			for i in 0 ..< len(line) {spaced[i] = ' ' if line[i] == '\t' else line[i]}
			line = string(spaced)
		}
		start, offset, used := 0, 0, 0
		it := utf8.decode_grapheme_iterator_make(line)
		for cluster, g in utf8.decode_grapheme_iterate(&it) {
			cells := desk_cells(cluster, g.width)
			if used + cells > width && offset > start {
				if _, e := append(&out, line[start:offset]); e != nil {return}
				start, used = offset, 0
			}
			used += cells
			offset += len(cluster)
		}
		if _, e := append(&out, line[start:]); e != nil {return}
		if !more {break}
	}
	return out[:], true // safety: the entries live in the caller's arena, which is released whole; the slice is never deleted.
}

@(private)
paint_desk_list :: proc(s: ^ui.Screen, v: ^Desk_View, area: ui.Rect) {
	if len(v.rows) == 0 {
		// Without a list it is unknown whether there is something.
		if v.unread {return}
		switch v.screen {
		case .Topic:
			ui.line(s, area, "No turns yet. Press m to write." if v.source.permitted else
			        "No turns yet. Start with --authorize-launch to write.", .Muted)
		case .Needs_You:
			ui.line(s, area, "Nothing needs you.", .Muted)
		case .Topics:
			ui.line(s, area, "No topics", .Muted)
		}
		return
	}
	first, end := ui.visible(&v.list, len(v.rows), area.h)
	buf: [DESK_ROW_BYTES]u8
	for i in first ..< end {
		row := v.rows[i]
		used := 0
		switch row.kind {
		case .Topic:    desk_put(buf[:], &used, row.text)
		case .Turn:     desk_put(buf[:], &used, row.state, "  ", row.text)
		case .Approval: desk_put(buf[:], &used, "approval  ", row.id, "  ", row.text)
		case .Question: desk_put(buf[:], &used, "question  ", row.id, "  ", row.text)
		}
		place := area
		if row.kind == .Approval {
			// The countdown keeps its columns however long the summary is.
			left: [48]u8
			remaining := fmt.bprintf(left[:], "%ds remaining", desk_left(v, row))
			head, tail := ui.split(area, .Horizontal, max(0, area.w - len(remaining) - 2))
			place = head
			ui.line(s, {tail.x + 2, area.y + (i - first), max(0, tail.w - 2), 1}, remaining, .Muted)
		}
		ui.list_row(s, place, v.list, i, string(buf[:used]))
	}
}

@(private)
paint_desk_detail :: proc(s: ^ui.Screen, v: ^Desk_View, area: ui.Rect) {
	if v.wrapped_width != area.w {
		virtual.arena_destroy(&v.wrap_arena)
		v.lines, v.wrapped_width = nil, 0
		ok := virtual.arena_init_growing(&v.wrap_arena) == nil
		if ok {v.lines, ok = desk_wrap(v.detail, area.w, virtual.arena_allocator(&v.wrap_arena))}
		if !ok {
			// What cannot be shown whole cannot be decided.
			v.whole = false
			ui.line(s, area, "not enough memory to show it", .Warning)
			return
		}
		v.wrapped_width = area.w
	}
	v.page = area.h
	v.scroll = clamp(v.scroll, 0, max(0, len(v.lines) - area.h))
	for y in 0 ..< min(area.h, len(v.lines) - v.scroll) {
		ui.line(s, {area.x, area.y + y, area.w, 1}, v.lines[v.scroll + y])
	}
}

// The finished lines of a draft, the newest at the bottom.
@(private)
paint_desk_message :: proc(s: ^ui.Screen, v: ^Desk_View, area: ui.Rect) {
	if v.message_n == 0 || area.h <= 0 {return}
	text := string(v.message[:v.message_n - 1])
	for y := area.h - 1; y >= 0; y -= 1 {
		at := strings.last_index_byte(text, '\n')
		ui.line(s, {area.x, area.y + y, area.w, 1}, text[at + 1:], .Accent)
		if at < 0 {break}
		text = text[:at]
	}
}

// Line 2 of the screen: what matters more than the order of the list.
@(private)
paint_desk_second :: proc(s: ^ui.Screen, v: ^Desk_View, area: ui.Rect) {
	drafting := v.keys.focus == .Edit
	// The footer is taken by the prompt or the draft.
	if drafting || v.core.phase != .Idle {
		note := desk_notice_text(v.core.notice)
		if note == "" && drafting {note = desk_note(v)}
		if note == "" && drafting {note = notice_text(v.keys.notice)}
		if note != "" {
			ui.line(s, area, note, .Warning)
			return
		}
	}
	switch {
	case v.unread:
		ui.line(s, area, "cannot be read; showing the last list", .Warning)
	case v.warning != "":
		ui.line(s, area, v.warning, .Warning)
	case drafting:
		ui.line(s, area, "Enter send   Tab next line   Esc drop", .Muted)
	case v.open:
		buf: [DESK_ROW_BYTES]u8
		used := 0
		switch v.row.kind {
		case .Turn:     desk_put(buf[:], &used, "turn ", v.row.id, "   ", v.row.state)
		case .Question: desk_put(buf[:], &used, "question of run ", v.row.id)
		case .Approval:
			left: [48]u8
			desk_put(buf[:], &used, "approval ", v.row.id, "   ", fmt.bprintf(left[:], "%ds remaining", desk_left(v, v.row)))
		case .Topic:
		}
		ui.line(s, area, string(buf[:used]), .Accent)
	case v.screen == .Topic:
		ui.line(s, area, "newest last", .Muted)
	case v.screen == .Needs_You:
		ui.line(s, area, "oldest approval first", .Muted)
	}
}

// Paint the whole screen. True when an open prompt is completely on it.
@(private)
paint_desk :: proc(s: ^ui.Screen, v: ^Desk_View) -> (prompt_whole: bool) {
	title, rest := ui.split(ui.begin(s), .Vertical, 1)
	name := "Topics"
	switch v.screen {
	case .Topic:     name = desk_topic(v)
	case .Needs_You: name = "Needs You"
	case .Topics:
	}
	head: [tc.SUBJECT_BYTES + 64]u8
	ui.line(s, title, fmt.bprintf(head[:], "Noko   %s   %d", name, len(v.rows)), .Title)
	second, below := ui.split(rest, .Vertical, 1)
	area, footer := ui.split(below, .Vertical, max(0, below.h - 1))
	if v.open {
		paint_desk_detail(s, v, area)
	} else {
		paint_desk_list(s, v, area)
	}
	if v.keys.focus == .Edit {paint_desk_message(s, v, area)}
	// After the detail, which may find that it cannot be shown.
	paint_desk_second(s, v, second)

	switch {
	case v.core.phase != .Idle:
		buf: [tc.SUBJECT_BYTES + 64]u8
		text := desk_prompt_text(buf[:], v)
		ui.line(s, footer, text, .Warning)
		// IDs are ASCII, so the length is the width.
		return footer.h > 0 && len(text) <= footer.w
	case v.keys.focus == .Edit:
		prompt, field := ui.split(footer, .Horizontal, len(MESSAGE_PROMPT))
		ui.line(s, prompt, MESSAGE_PROMPT, .Accent)
		ui.line(s, field, input.suffix(input.draft(&v.keys), field.w))
	case v.core.notice != .None:
		ui.line(s, footer, desk_notice_text(v.core.notice), .Warning)
	case desk_status(v) != "":
		ui.line(s, footer, desk_status(v), .Warning)
	case v.keys.notice != .None:
		ui.line(s, footer, notice_text(v.keys.notice), .Muted)
	case:
		ui.line(s, footer, desk_hints(v), .Muted)
	}
	return false
}
