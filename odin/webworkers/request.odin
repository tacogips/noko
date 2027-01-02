package webworkers

// Strict request bodies. Only the two accepted shapes are recognised, so every
// other JSON construct (nesting, fractions, strings as values) is refused.

Setting :: struct {
	enabled: bool,
	count:   u8,
}

@(private)
Scanner :: struct {
	data: []u8,
	at:   int,
}

@(private)
skip_space :: proc(s: ^Scanner) {
	for s.at < len(s.data) {
		switch s.data[s.at] {
		case ' ', '\t', '\r', '\n': s.at += 1
		case: return
		}
	}
}

@(private)
take :: proc(s: ^Scanner, want: u8) -> bool {
	skip_space(s)
	if s.at >= len(s.data) || s.data[s.at] != want {return false}
	s.at += 1
	return true
}

@(private)
literal :: proc(s: ^Scanner, word: string) -> bool {
	if len(s.data) - s.at < len(word) || string(s.data[s.at:s.at + len(word)]) != word {return false}
	s.at += len(word)
	return true
}

// A decoded object key in out. Only ASCII keys can match, so any other code
// point, escaped or raw, is refused.
@(private)
key :: proc(s: ^Scanner, out: []u8) -> (name: string, ok: bool) {
	if !take(s, '"') {return "", false}
	n := 0
	for s.at < len(s.data) {
		c := s.data[s.at]
		s.at += 1
		if c == '"' {return string(out[:n]), true}
		if c < 0x20 || c >= 0x80 || n >= len(out) {return "", false}
		if c == '\\' {
			// Accepted keys need no short escape, only \u00XX spellings.
			if !literal(s, "u00") || len(s.data) - s.at < 2 {return "", false}
			high, high_ok := hex_digit(s.data[s.at])
			low, low_ok := hex_digit(s.data[s.at + 1])
			if !high_ok || !low_ok || high >= 8 {return "", false}
			s.at += 2
			c = high * 16 + low
		}
		out[n] = c
		n += 1
	}
	return "", false
}

@(private)
hex_digit :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

@(private)
at_end :: proc(s: ^Scanner) -> bool {
	skip_space(s)
	return s.at == len(s.data)
}

// The empty object taken by start and stop.
parse_empty :: proc(body: []u8) -> bool {
	s := Scanner{data = body}
	return take(&s, '{') && take(&s, '}') && at_end(&s)
}

// Exactly {"enabled":bool,"count":1..4} in either order.
parse_setting :: proc(body: []u8) -> (setting: Setting, ok: bool) {
	s := Scanner{data = body}
	if !take(&s, '{') {return {}, false}
	has_enabled, has_count := false, false
	for member in 0 ..< 2 {
		if member > 0 && !take(&s, ',') {return {}, false}
		buf: [8]u8
		name := key(&s, buf[:]) or_return
		if !take(&s, ':') {return {}, false}
		skip_space(&s)
		switch name {
		case "enabled":
			if has_enabled {return {}, false}
			has_enabled = true
			if literal(&s, "true") {
				setting.enabled = true
			} else if !literal(&s, "false") {
				return {}, false
			}
		case "count":
			// One digit: leading zeros, signs and longer numbers fail below.
			if has_count || s.at >= len(s.data) || s.data[s.at] < '1' || s.data[s.at] > '0' + SLOTS_MAX {return {}, false}
			has_count = true
			setting.count = s.data[s.at] - '0'
			s.at += 1
		case:
			return {}, false
		}
	}
	if !take(&s, '}') || !at_end(&s) {return {}, false}
	return setting, true
}
