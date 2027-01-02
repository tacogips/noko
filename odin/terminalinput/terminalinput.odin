// Package terminalinput decodes terminal bytes for the local status view.
// It owns no handles and performs no effects. The caller owns State, feeds one
// byte at a time with a monotonic millisecond clock and acts on the Effect.
// Read boundaries have no meaning here.
//
// Contract: docs/migration/noko-terminal-input.md
package terminalinput

import "core:unicode"
import "core:unicode/utf8"

MAX_TEXT :: 256 // draft and staged paste bytes, each
MAX_BODY :: 4096 // paste body bytes between the markers
MAX_CLUSTER :: 32 // one Neko cell
DEADLINE_MS :: i64(5000)
ROW_BYTES :: 160 // one formatted status row

Focus :: enum u8 {Browse, Edit}

// What the host must do after one byte. Redraw means only visible state moved.
Effect :: enum u8 {None, Redraw, Quit, Down, Up, Refresh, Find, Fail}

Notice :: enum u8 {
	None,
	Rejected_Text,
	Text_Full,
	Paste_Ignored,
	Paste_Rejected,
	Empty_Find,
	No_Receipts,
	No_Match,
	Eof_Refused,
}

// A fault is final. Every later step and tick returns Fail.
Fault :: enum u8 {None, Protocol, Timeout, Overflow}

State :: struct {
	focus:                     Focus,
	notice:                    Notice,
	fault:                     Fault,
	text:                      [MAX_TEXT]u8,
	used:                      int,
	scalar:                    [4]u8,
	scalar_used, scalar_need:  int, // need is zero when no scalar is pending
	marker_used:               int, // opening marker bytes seen outside a paste
	pasting, poisoned:         bool,
	stage:                     [MAX_TEXT]u8,
	staged:                    int,
	end_used:                  int, // matched prefix of the end marker
	consumed:                  int, // bytes since the opening marker
	since_ms:                  i64, // first byte of the unfinished frame or scalar
	skip:                      Skip, // only nav_step and nav_tick use it
}

// Rows lends one formatted row at a time. The result is read before the next
// call and never retained.
Rows :: struct {
	user: rawptr,
	row:  proc(user: rawptr, index: int, buf: []u8) -> string,
}

@(private)
START := "\x1b[200~"
@(private)
END := "\x1b[201~"

// An append of add bytes to used bytes fits. Callers keep used <= MAX_TEXT.
fits :: proc(used, add: int) -> bool {
	room: int = MAX_TEXT - used
	return add <= room
}

// A whole cluster of the given width fits the remaining columns.
fits_columns :: proc(width, columns: int) -> bool {
	return width <= columns
}

// A borrowed view of the draft. It expires on the next mutation.
draft :: proc(s: ^State) -> string {
	return string(s.text[:s.used])
}

// The longest suffix of whole clusters that fits in columns.
suffix :: proc(text: string, columns: int) -> string {
	total := 0
	count := utf8.decode_grapheme_iterator_make(text)
	for _, g in utf8.decode_grapheme_iterate(&count) {
		total += g.width
	}
	offset := 0
	it := utf8.decode_grapheme_iterator_make(text)
	for cluster, g in utf8.decode_grapheme_iterate(&it) {
		if fits_columns(total, columns) {break}
		total -= g.width
		offset += len(cluster)
	}
	return text[offset:]
}

// Case sensitive substring match. Fullwidth ASCII compares as ASCII.
row_matches :: proc(query, row: string) -> bool {
	if len(query) == 0 {return false}
	for i := 0; i < len(row); {
		if prefix_matches(query, row[i:]) {return true}
		_, n := utf8.decode_rune_in_string(row[i:])
		i += n
	}
	return false
}

// Call synchronously after a Find effect and before the next byte. The first
// match closes the draft. A refusal keeps the draft and records a notice.
resolve :: proc(s: ^State, count: int, rows: Rows) -> (index: int, found: bool) {
	if s.focus != .Edit {return}
	if s.used == 0 {
		s.notice = .Empty_Find
		return
	}
	if count <= 0 {
		s.notice = .No_Receipts
		return
	}
	buf: [ROW_BYTES]u8
	for i in 0 ..< count {
		if row_matches(draft(s), rows.row(rows.user, i, buf[:])) {
			s.focus, s.used, s.notice = .Browse, 0, .None
			return i, true
		}
	}
	s.notice = .No_Match
	return
}

// Call on every read and idle poll.
tick :: proc(s: ^State, now_ms: i64) -> Effect {
	if s.fault != .None {return .Fail}
	pending := s.pasting || s.marker_used > 0 || s.scalar_need > 0
	if pending && now_ms - s.since_ms >= DEADLINE_MS {return fail(s, .Timeout)}
	return .None
}

step :: proc(s: ^State, b: u8, now_ms: i64) -> Effect {
	if tick(s, now_ms) == .Fail {return .Fail}
	if s.pasting {return paste_byte(s, b)}
	if s.marker_used > 0 || b == 0x1b {return marker_byte(s, b, now_ms)}
	if s.scalar_need > 0 {return scalar_byte(s, b)}
	if b >= 0x80 {return lead_byte(s, b, now_ms)}
	if s.focus == .Browse {return browse_byte(s, b)}
	return edit_byte(s, b)
}

// A key of the explicit control mode. Other covers every byte that is not one of
// the three, including paste, escape and Unicode bytes.
Control_Key :: enum u8 {Other, Arm, Confirm, Back}

// step, plus the control key this byte dispatched. A key counts only as an ASCII
// byte read in browse focus outside any paste, marker or scalar.
control_step :: proc(s: ^State, b: u8, now_ms: i64) -> (effect: Effect, key: Control_Key) {
	browse := s.focus == .Browse && !s.pasting && s.marker_used == 0 && s.scalar_need == 0
	effect = step(s, b, now_ms)
	if !browse || effect == .Fail {return}
	switch b {
	case 'c':
		key = .Arm
	case 'y':
		key = .Confirm
	case 'n':
		key = .Back
	}
	return
}

// Keys of the run list. Open is Enter. Back is b or a lone escape.
Nav_Key :: enum u8 {Other, Open, Back}

// A lone escape byte is a key after this time.
ESCAPE_MS :: i64(500)

// An escape sequence whose rest is consumed without effect.
Skip :: enum u8 {None, Csi, Ss3}

// tick for nav_step. Call it on every read and idle poll, with the clock of the
// nav_step calls that follow. After ESCAPE_MS a lone escape is a key, and any other
// unfinished sequence or character is dropped. Only a paste can time out.
nav_tick :: proc(s: ^State, now_ms: i64) -> (effect: Effect, key: Nav_Key) {
	if s.fault == .None && !s.pasting && now_ms - s.since_ms >= ESCAPE_MS {
		used := s.marker_used
		s.skip, s.marker_used = .None, 0
		if used == 1 {
			if s.focus == .Browse {return .None, .Back}
			s.focus, s.used, s.notice = .Browse, 0, .None
			return .Redraw, .Other
		}
		if s.scalar_need > 0 {
			s.scalar_need = 0
			return refuse(s), .Other
		}
	}
	return tick(s, now_ms), .Other
}

// step for a screen without dangerous keys. Arrows move, other escape sequences
// are consumed whole. Paste framing is that of step.
nav_step :: proc(s: ^State, b: u8, now_ms: i64) -> (effect: Effect, key: Nav_Key) {
	if s.fault != .None || s.pasting {return step(s, b, now_ms), .Other}
	if s.skip != .None || s.marker_used > 0 {return sequence_byte(s, b, now_ms), .Other}
	browse := s.focus == .Browse && s.scalar_need == 0
	effect = step(s, b, now_ms)
	if browse && effect == .None {
		switch b {
		case '\r', '\n':
			key = .Open
		case 'b':
			key = .Back
		}
	}
	return
}

@(private)
sequence_byte :: proc(s: ^State, b: u8, now_ms: i64) -> Effect {
	if b == 0x1b {
		s.skip, s.marker_used, s.since_ms = .None, 1, now_ms
		return .None
	}
	switch s.skip {
	case .Ss3:
		s.skip = .None
		return arrow(s, b)
	case .Csi:
		if b < 0x20 || b >= 0x40 {s.skip = .None}
		return .None
	case .None:
	}
	if b == START[s.marker_used] {return step(s, b, now_ms)}
	used := s.marker_used
	s.marker_used = 0
	switch {
	case used == 1:
		if b == 'O' {s.skip, s.since_ms = .Ss3, now_ms}
	case b >= 0x20 && b < 0x40:
		s.skip, s.since_ms = .Csi, now_ms
	case used == 2:
		return arrow(s, b)
	}
	return .None
}

@(private)
arrow :: proc(s: ^State, b: u8) -> Effect {
	if s.focus != .Browse || (b != 'A' && b != 'B') {return .None}
	s.notice = .None
	return .Up if b == 'A' else .Down
}

@(private)
fail :: proc(s: ^State, fault: Fault) -> Effect {
	s.fault = fault
	return .Fail
}

@(private)
refuse :: proc(s: ^State) -> Effect {
	if s.focus == .Browse {return .None}
	s.notice = .Rejected_Text
	return .Redraw
}

@(private)
marker_byte :: proc(s: ^State, b: u8, now_ms: i64) -> Effect {
	if s.marker_used == 0 {
		// An escape may interrupt a scalar. The scalar is refused.
		effect := Effect.None
		if s.scalar_need > 0 {
			s.scalar_need = 0
			effect = refuse(s)
		}
		s.marker_used = 1
		s.since_ms = now_ms
		return effect
	}
	if b != START[s.marker_used] {return fail(s, .Protocol)}
	s.marker_used += 1
	if s.marker_used == len(START) {
		s.marker_used = 0
		s.pasting, s.poisoned = true, false
		s.staged, s.end_used, s.consumed = 0, 0, 0
	}
	return .None
}

// The end marker holds ESC only at its start, so after a mismatch the longest
// suffix that matches an end prefix is a lone ESC or nothing.
@(private)
paste_byte :: proc(s: ^State, b: u8) -> Effect {
	s.consumed += 1
	if b == END[s.end_used] {
		s.end_used += 1
		if s.end_used == len(END) {return finish_paste(s)}
	} else {
		if s.end_used > 0 {s.poisoned = true}
		s.end_used = 1 if b == 0x1b else 0
		if b != 0x1b {stage_byte(s, b)}
	}
	if s.consumed - s.end_used > MAX_BODY {return fail(s, .Overflow)}
	return .None
}

@(private)
stage_byte :: proc(s: ^State, b: u8) {
	if s.poisoned {return}
	if b < 0x20 || b == 0x7f || s.staged == MAX_TEXT {
		s.poisoned = true
		return
	}
	s.stage[s.staged] = b
	s.staged += 1
}

@(private)
finish_paste :: proc(s: ^State) -> Effect {
	s.pasting = false
	s.end_used = 0
	staged := s.staged
	s.staged = 0
	if s.focus == .Browse {
		s.notice = .Paste_Ignored
		return .Redraw
	}
	if !s.poisoned && staged == 0 {return .None}
	if s.poisoned || !append_text(s, s.stage[:staged]) {
		s.notice = .Paste_Rejected
	} else {
		s.notice = .None
	}
	return .Redraw
}

@(private)
lead_byte :: proc(s: ^State, b: u8, now_ms: i64) -> Effect {
	need := 0
	switch b {
	case 0xc2 ..= 0xdf:
		need = 2
	case 0xe0 ..= 0xef:
		need = 3
	case 0xf0 ..= 0xf4:
		need = 4
	case:
		return refuse(s)
	}
	s.scalar[0] = b
	s.scalar_used, s.scalar_need = 1, need
	s.since_ms = now_ms
	return .None
}

// A bad continuation is consumed with its scalar. It never acts as a key.
@(private)
scalar_byte :: proc(s: ^State, b: u8) -> Effect {
	low, high := u8(0x80), u8(0xbf)
	if s.scalar_used == 1 {
		switch s.scalar[0] {
		case 0xe0:
			low = 0xa0
		case 0xed:
			high = 0x9f
		case 0xf0:
			low = 0x90
		case 0xf4:
			high = 0x8f
		}
	}
	if b < low || b > high {
		s.scalar_need = 0
		return refuse(s)
	}
	s.scalar[s.scalar_used] = b
	s.scalar_used += 1
	if s.scalar_used < s.scalar_need {return .None}
	s.scalar_need = 0
	if s.focus == .Browse {return .None}
	return typed(s, s.scalar[:s.scalar_used])
}

@(private)
typed :: proc(s: ^State, add: []u8) -> Effect {
	if !fits(s.used, len(add)) {
		s.notice = .Text_Full
	} else if !append_text(s, add) {
		s.notice = .Rejected_Text
	} else {
		s.notice = .None
	}
	return .Redraw
}

@(private)
browse_byte :: proc(s: ^State, b: u8) -> Effect {
	effect: Effect
	switch b {
	case 3, 4, 'q':
		return .Quit
	case 'j':
		effect = .Down
	case 'k':
		effect = .Up
	case 'r':
		effect = .Refresh
	case '/':
		s.focus, s.used = .Edit, 0
		effect = .Redraw
	case:
		return .None
	}
	s.notice = .None
	return effect
}

@(private)
edit_byte :: proc(s: ^State, b: u8) -> Effect {
	switch b {
	case 3:
		return .Quit
	case 4:
		s.notice = .Eof_Refused
		return .Redraw
	case 7:
		s.focus, s.used, s.notice = .Browse, 0, .None
		return .Redraw
	case 8, 127:
		drop_cluster(s)
		s.notice = .None
		return .Redraw
	case '\r', '\n':
		if s.used == 0 {
			s.notice = .Empty_Find
			return .Redraw
		}
		return .Find
	}
	if b < 0x20 {return refuse(s)}
	one := [1]u8{b}
	return typed(s, one[:])
}

@(private)
drop_cluster :: proc(s: ^State) {
	last, offset := 0, 0
	it := utf8.decode_grapheme_iterator_make(draft(s))
	for cluster, _ in utf8.decode_grapheme_iterate(&it) {
		last = offset
		offset += len(cluster)
	}
	s.used = last
}

// Appends all of add or nothing. The whole candidate is checked in local storage,
// so a refusal writes nothing to the draft.
@(private)
append_text :: proc(s: ^State, add: []u8) -> bool {
	if !fits(s.used, len(add)) || !text_ok(string(add)) {return false}
	candidate: [MAX_TEXT]u8
	n := copy(candidate[:], s.text[:s.used])
	n += copy(candidate[n:], add)
	if !clusters_ok(string(candidate[:n])) {return false}
	copy(s.text[s.used:], add)
	s.used = n
	return true
}

@(private)
text_ok :: proc(text: string) -> bool {
	if !utf8.valid_string(text) {return false}
	for r in text {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) || is_format(r) {return false}
	}
	return true
}

// Unicode general category Cf.
@(private)
is_format :: proc(r: rune) -> bool {
	switch r {
	case 0x00ad, 0x061c, 0x06dd, 0x070f, 0x08e2, 0x180e, 0xfeff, 0x110bd, 0x110cd, 0xe0001:
		return true
	case 0x0600 ..= 0x0605, 0x0890 ..= 0x0891, 0x200b ..= 0x200f, 0x202a ..= 0x202e:
		return true
	case 0x2060 ..= 0x2064, 0x2066 ..= 0x206f, 0xfff9 ..= 0xfffb:
		return true
	case 0x13430 ..= 0x1343f, 0x1bca0 ..= 0x1bca3, 0x1d173 ..= 0x1d17a, 0xe0020 ..= 0xe007f:
		return true
	}
	return false
}

@(private)
clusters_ok :: proc(text: string) -> bool {
	it := utf8.decode_grapheme_iterator_make(text)
	for cluster, g in utf8.decode_grapheme_iterate(&it) {
		if g.width < 1 || g.width > 2 || len(cluster) > MAX_CLUSTER {return false}
		first, _ := utf8.decode_rune_in_string(cluster)
		if is_mark(first) {return false}
	}
	return true
}

// A cluster cannot begin with a Mark. Grapheme_Extend carries the enclosing
// marks and the other extenders that need a preceding base.
@(private)
is_mark :: proc(r: rune) -> bool {
	return unicode.is_nonspacing_mark(r) || unicode.is_spacing_mark(r) || unicode.is_grapheme_extend(r)
}

@(private)
fold :: proc(r: rune) -> rune {
	if r >= 0xff01 && r <= 0xff5e {return r - 0xfee0}
	return r
}

@(private)
prefix_matches :: proc(query, row: string) -> bool {
	q, rest := query, row
	for len(q) > 0 {
		if len(rest) == 0 {return false}
		a, an := utf8.decode_rune_in_string(q)
		b, bn := utf8.decode_rune_in_string(rest)
		if fold(a) != fold(b) {return false}
		q, rest = q[an:], rest[bn:]
	}
	return true
}
