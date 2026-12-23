package agenthook

// Private strict JSON scanner. It validates every byte, including branches that
// are never captured, and keeps only the facts the decision needs. It has no
// recursion and no allocation. At most MAX_DEPTH containers may be open.

import "core:unicode/utf8"

// Facts about the top-level object. The last occurrence of a key wins.
@(private)
Payload :: struct {
	object:         bool,
	session:        bool, // session_id is a nonempty string
	cwd:            bool, // cwd is a nonempty string
	named:          bool, // hook_event_name is a nonempty string
	event:          Event,
	bad_transcript: bool,
	bad_model:      bool,
}

@(private)
Key :: enum u8 {
	Other,
	Session,
	Event_Name,
	Cwd,
	Transcript,
	Model,
}

@(private)
Value_Kind :: enum u8 {
	Other,
	Null,
	String,
}

@(private)
Text_Mode :: enum u8 {
	Discard,
	Exact,
	Event,
}

@(private)
Scanner :: struct {
	data: []u8,
	pos:  int,
}

@(private)
peek :: proc(s: ^Scanner) -> u8 {
	return s.data[s.pos] if s.pos < len(s.data) else 0
}

@(private)
skip_space :: proc(s: ^Scanner) {
	for s.pos < len(s.data) {
		switch s.data[s.pos] {
		case ' ', '\t', '\n', '\r':
			s.pos += 1
		case:
			return
		}
	}
}

@(private)
hex4 :: proc(s: ^Scanner) -> (value: rune, ok: bool) {
	if len(s.data) - s.pos < 4 {
		return 0, false
	}
	for _ in 0 ..< 4 {
		c := s.data[s.pos]
		digit: rune
		switch c {
		case '0' ..= '9':
			digit = rune(c - '0')
		case 'a' ..= 'f':
			digit = rune(c - 'a') + 10
		case 'A' ..= 'F':
			digit = rune(c - 'A') + 10
		case:
			return 0, false
		}
		value = value * 16 + digit
		s.pos += 1
	}
	return value, true
}

@(private)
escape :: proc(s: ^Scanner) -> (r: rune, ok: bool) {
	if s.pos >= len(s.data) {
		return 0, false
	}
	c := s.data[s.pos]
	s.pos += 1
	switch c {
	case '"', '\\', '/':
		return rune(c), true
	case 'b':
		return 0x08, true
	case 'f':
		return 0x0C, true
	case 'n':
		return 0x0A, true
	case 'r':
		return 0x0D, true
	case 't':
		return 0x09, true
	case 'u':
		high := hex4(s) or_return
		if high >= 0xDC00 && high <= 0xDFFF {
			return 0, false
		}
		if high < 0xD800 || high > 0xDBFF {
			return high, true
		}
		if len(s.data) - s.pos < 2 || s.data[s.pos] != '\\' || s.data[s.pos + 1] != 'u' {
			return 0, false
		}
		s.pos += 2
		low := hex4(s) or_return
		if low < 0xDC00 || low > 0xDFFF {
			return 0, false
		}
		return 0x10000 + (high - 0xD800) * 0x400 + (low - 0xDC00), true
	}
	return 0, false
}

// Scans one string that starts at the current quote.
@(private)
scan_string :: proc(s: ^Scanner, mode: Text_Mode, text: ^Text) -> bool {
	if peek(s) != '"' {
		return false
	}
	s.pos += 1
	text^ = {}
	for s.pos < len(s.data) {
		c := s.data[s.pos]
		r: rune
		switch {
		case c == '"':
			s.pos += 1
			return true
		case c == '\\':
			s.pos += 1
			decoded, ok := escape(s)
			if !ok {
				return false
			}
			r = decoded
		case c < 0x20:
			return false
		case c < 0x80:
			r = rune(c)
			s.pos += 1
		case:
			decoded, size := utf8.decode_rune(s.data[s.pos:])
			r = decoded
			s.pos += size
		}
		text.any = true
		switch mode {
		case .Discard:
		case .Exact:
			if r < 128 {
				text_push(text, u8(r))
			} else {
				text.over = true
			}
		case .Event:
			event_push(text, r)
		}
	}
	return false
}

@(private)
digits :: proc(s: ^Scanner) -> bool {
	start := s.pos
	for peek(s) >= '0' && peek(s) <= '9' {
		s.pos += 1
	}
	return s.pos > start
}

// JSON number grammar only. No range is applied.
@(private)
scan_number :: proc(s: ^Scanner) -> bool {
	if peek(s) == '-' {
		s.pos += 1
	}
	if peek(s) == '0' {
		s.pos += 1
	} else if !digits(s) {
		return false
	}
	if peek(s) == '.' {
		s.pos += 1
		if !digits(s) {
			return false
		}
	}
	if peek(s) == 'e' || peek(s) == 'E' {
		s.pos += 1
		if peek(s) == '+' || peek(s) == '-' {
			s.pos += 1
		}
		if !digits(s) {
			return false
		}
	}
	return true
}

@(private)
literal :: proc(s: ^Scanner, word: string) -> bool {
	if len(s.data) - s.pos < len(word) || string(s.data[s.pos:s.pos + len(word)]) != word {
		return false
	}
	s.pos += len(word)
	return true
}

@(private)
key_of :: proc(text: ^Text) -> Key {
	if text.over {
		return .Other
	}
	switch string(text.buf[:text.n]) {
	case "session_id":
		return .Session
	case "hook_event_name":
		return .Event_Name
	case "cwd":
		return .Cwd
	case "transcript_path":
		return .Transcript
	case "model":
		return .Model
	}
	return .Other
}

// Reads `"key" :` and the space after it.
@(private)
scan_key :: proc(s: ^Scanner) -> (key: Key, ok: bool) {
	text: Text
	if !scan_string(s, .Exact, &text) {
		return .Other, false
	}
	skip_space(s)
	if peek(s) != ':' {
		return .Other, false
	}
	s.pos += 1
	skip_space(s)
	return key_of(&text), true
}

@(private)
record :: proc(out: ^Payload, key: Key, kind: Value_Kind, text: ^Text) {
	nonempty := kind == .String && text.any
	switch key {
	case .Other:
	case .Session:
		out.session = nonempty
	case .Cwd:
		out.cwd = nonempty
	case .Event_Name:
		out.named = nonempty
		out.event = event_match(text) if nonempty else .Unknown
	case .Transcript:
		out.bad_transcript = kind == .Other
	case .Model:
		out.bad_model = kind != .String
	}
}

@(private)
scan_payload :: proc(data: []u8) -> (out: Payload, ok: bool) {
	if !utf8.valid_string(string(data)) {
		return {}, false
	}
	s := Scanner{data = data}
	in_object: [MAX_DEPTH]bool
	depth := 0
	key := Key.Other
	text: Text
	skip_space(&s)
	out.object = peek(&s) == '{'
	for {
		// One value starts here. Only direct members of the top object count.
		member := depth == 1 && out.object
		c := peek(&s)
		if c == '{' || c == '[' {
			if member {
				text = {}
				record(&out, key, .Other, &text)
			}
			if depth == MAX_DEPTH {
				return {}, false
			}
			object := c == '{'
			in_object[depth] = object
			depth += 1
			s.pos += 1
			skip_space(&s)
			closing: u8 = '}' if object else ']'
			if peek(&s) != closing {
				if object {
					key = scan_key(&s) or_return
				}
				continue
			}
			s.pos += 1
			depth -= 1
		} else {
			kind := Value_Kind.Other
			switch c {
			case '"':
				kind = .String
				mode := Text_Mode.Discard
				if member && key == .Event_Name {
					mode = .Event
				}
				if !scan_string(&s, mode, &text) {
					return {}, false
				}
			case 'n':
				kind = .Null
				if !literal(&s, "null") {
					return {}, false
				}
			case 't':
				if !literal(&s, "true") {
					return {}, false
				}
			case 'f':
				if !literal(&s, "false") {
					return {}, false
				}
			case:
				if !scan_number(&s) {
					return {}, false
				}
			}
			if member {
				record(&out, key, kind, &text)
			}
		}
		// Close finished containers until another value is expected.
		for {
			skip_space(&s)
			if depth == 0 {
				return out, s.pos == len(s.data)
			}
			object := in_object[depth - 1]
			mark := peek(&s)
			s.pos += 1
			if mark == ',' {
				skip_space(&s)
				if object {
					key = scan_key(&s) or_return
				}
				break
			}
			closing: u8 = '}' if object else ']'
			if mark != closing {
				return {}, false
			}
			depth -= 1
		}
	}
}
