// Keys of the topic and Needs You screens, which act. Unlike nav_step, no byte
// of an escape sequence or paste can become a key, however its bytes are split.
// Contract: docs/migration/noko-tui-topics.md
package terminalinput

Desk_Key :: enum u8 {Other, Open, Back, Message, Line, Submit, Cancel, Yes, No, Confirm, Deny}

Desk_State :: struct {
	using keys: State,
	escaped:    bool, // a lone escape acted; the rest of a sequence may follow
}

// Start the message draft. Browse focus only.
desk_edit :: proc(d: ^Desk_State) {
	if d.fault != .None || d.focus != .Browse {return}
	d.focus, d.used, d.notice = .Edit, 0, .None
}

// Drop the draft. With close the focus returns to browse.
desk_clear :: proc(d: ^Desk_State, close: bool) {
	d.used, d.notice = 0, .None
	if close {d.focus = .Browse}
}

// Call on every read and idle poll. Only a paste can time out.
desk_tick :: proc(d: ^Desk_State, now_ms: i64) -> (effect: Effect, key: Desk_Key) {
	if d.fault != .None || d.pasting {return tick(d, now_ms), .Other}
	if d.skip == .None && d.marker_used == 1 && now_ms - d.since_ms >= ESCAPE_MS {
		d.marker_used, d.escaped = 0, true
		return .None, .Back
	}
	if d.scalar_need > 0 && now_ms - d.since_ms >= ESCAPE_MS {
		d.scalar_need = 0
		return refuse(d), .Other
	}
	return .None, .Other
}

desk_step :: proc(d: ^Desk_State, b: u8, now_ms: i64) -> (effect: Effect, key: Desk_Key) {
	if d.fault != .None || d.pasting {return step(d, b, now_ms), .Other}
	if d.escaped {
		d.escaped = false
		if b == '[' || b == 'O' {d.marker_used = 1}
	}
	if d.skip != .None || d.marker_used > 0 {
		// An unfinished sequence waits for its end without a time limit.
		d.since_ms = now_ms
		return sequence_byte(d, b, now_ms), .Other
	}
	if d.scalar_need > 0 {return step(d, b, now_ms), .Other}
	if d.focus == .Edit {
		switch b {
		case '\t': return .None, .Line
		case '\r', '\n': return .None, .Submit
		}
		return step(d, b, now_ms), .Other
	}
	switch b {
	case '/': return .None, .Other
	case '\r', '\n': return .None, .Open
	case 'b': return .None, .Back
	case 'm': return .None, .Message
	case 'c': return .None, .Cancel
	case 'a': return .None, .Yes
	case 'x': return .None, .No
	case 'y': return .None, .Confirm
	case 'n': return .None, .Deny
	}
	return step(d, b, now_ms), .Other
}
