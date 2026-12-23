// The root identifier edit. Only the one root "id" string token may change.
// Keys and values are decoded before comparison, so an escaped spelling cannot
// hide a second identifier.
package workflowcopy

import "core:mem"

MAX_DEFINITION_BYTES :: 1024 * 1024
@(private)
MAX_DEPTH :: 64
@(private)
MAX_IDENTITY_BYTES :: 128

Identity_Error :: enum u8 {None, Malformed, Missing, Duplicate, Legacy, Mismatch, Out_Of_Memory}

@(private)
Scanner :: struct {
	source: []u8,
	at:     int,
}

@(private)
skip_space :: proc(s: ^Scanner) {
	for s.at < len(s.source) {
		switch s.source[s.at] {
		case ' ', '\t', '\r', '\n':
			s.at += 1
		case:
			return
		}
	}
}

@(private)
take :: proc(s: ^Scanner, c: u8) -> bool {
	skip_space(s)
	if s.at >= len(s.source) || s.source[s.at] != c {return false}
	s.at += 1
	return true
}

@(private)
hex_digit :: proc(c: u8) -> (int, bool) {
	switch c {
	case '0' ..= '9':
		return int(c - '0'), true
	case 'a' ..= 'f':
		return int(c - 'a') + 10, true
	case 'A' ..= 'F':
		return int(c - 'A') + 10, true
	}
	return 0, false
}

// The decoded text of one string. Text beyond the buffer or outside ASCII can
// never equal an identifier, so it is only marked.
@(private)
Text :: struct {
	buf:   [MAX_IDENTITY_BYTES]u8,
	n:     int,
	exact: bool,
}

@(private)
put_byte :: proc(t: ^Text, c: u8) {
	if t.n >= len(t.buf) {
		t.exact = false
		return
	}
	t.buf[t.n] = c
	t.n += 1
}

@(private)
is_text :: proc(t: ^Text, want: string) -> bool {
	return t.exact && string(t.buf[:t.n]) == want
}

@(private)
scan_string :: proc(s: ^Scanner, t: ^Text) -> bool {
	t.n, t.exact = 0, true
	if !take(s, '"') {return false}
	for s.at < len(s.source) {
		c := s.source[s.at]
		s.at += 1
		if c == '"' {return true}
		if c < 0x20 {return false}
		if c != '\\' {
			put_byte(t, c)
			continue
		}
		if s.at >= len(s.source) {return false}
		e := s.source[s.at]
		s.at += 1
		switch e {
		case '"', '\\', '/':
			put_byte(t, e)
		case 'b', 'f', 'n', 'r', 't':
			t.exact = false
		case 'u':
			if len(s.source) - s.at < 4 {return false}
			code := 0
			for i in 0 ..< 4 {
				d, ok := hex_digit(s.source[s.at + i])
				if !ok {return false}
				code = code * 16 + d
			}
			s.at += 4
			if code < 0x80 {
				put_byte(t, u8(code))
			} else {
				t.exact = false
			}
		case:
			return false
		}
	}
	return false
}

@(private)
skip_value :: proc(s: ^Scanner, depth: int) -> bool {
	if depth > MAX_DEPTH {return false}
	skip_space(s)
	if s.at >= len(s.source) {return false}
	t: Text
	switch s.source[s.at] {
	case '"':
		return scan_string(s, &t)
	case '{':
		s.at += 1
		if take(s, '}') {return true}
		for {
			if !scan_string(s, &t) || !take(s, ':') || !skip_value(s, depth + 1) {return false}
			if take(s, '}') {return true}
			if !take(s, ',') {return false}
		}
	case '[':
		s.at += 1
		if take(s, ']') {return true}
		for {
			if !skip_value(s, depth + 1) {return false}
			if take(s, ']') {return true}
			if !take(s, ',') {return false}
		}
	}
	start := s.at
	for s.at < len(s.source) {
		switch s.source[s.at] {
		case '0' ..= '9', 'a' ..= 'z', 'A' ..= 'Z', '+', '-', '.':
			s.at += 1
			continue
		}
		break
	}
	return s.at > start
}

// The half open byte span of the root identifier token, quotes included. The
// decoded value must equal expected. A legacy "workflowId" root key is refused.
root_id_span :: proc(source: []u8, expected: string) -> (start, end: int, err: Identity_Error) {
	if len(source) > MAX_DEFINITION_BYTES {return 0, 0, .Malformed}
	s := Scanner{source = source}
	if !take(&s, '{') {return 0, 0, .Malformed}
	found, legacy := 0, false
	matches := false
	if !take(&s, '}') {
		for {
			key, value: Text
			if !scan_string(&s, &key) || !take(&s, ':') {return 0, 0, .Malformed}
			skip_space(&s)
			if is_text(&key, "id") {
				found += 1
				from := s.at
				if !scan_string(&s, &value) {return 0, 0, .Malformed}
				start, end = from, s.at
				matches = is_text(&value, expected)
			} else {
				if is_text(&key, "workflowId") {legacy = true}
				if !skip_value(&s, 1) {return 0, 0, .Malformed}
			}
			if take(&s, '}') {break}
			if !take(&s, ',') {return 0, 0, .Malformed}
		}
	}
	skip_space(&s)
	if s.at != len(s.source) {return 0, 0, .Malformed}
	if legacy {return 0, 0, .Legacy}
	if found == 0 {return 0, 0, .Missing}
	if found > 1 {return 0, 0, .Duplicate}
	if !matches {return 0, 0, .Mismatch}
	return start, end, .None
}

// An identifier that needs no JSON escape. Catalog rules are stricter.
@(private)
plain_identifier :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > MAX_IDENTITY_BYTES {return false}
	for i in 0 ..< len(id) {
		c := id[i]
		if c < 0x21 || c > 0x7e || c == '"' || c == '\\' {return false}
	}
	return true
}

// The exported definition. Equal identifiers give identical bytes. The caller
// owns the result and releases it with the same allocator.
render :: proc(source: []u8, source_id, result_id: string, a: mem.Allocator) -> ([]u8, Identity_Error) {
	start, end, err := root_id_span(source, source_id)
	if err != .None {return nil, err}
	same := result_id == source_id
	if !same && !plain_identifier(result_id) {return nil, .Malformed}
	size := len(source)
	if !same {
		// Signed lengths first. The old token may be longer than the new one.
		old_bytes: int = end - start
		new_bytes: int = len(result_id) + 2
		size = len(source) - old_bytes + new_bytes
		if size > MAX_DEFINITION_BYTES {return nil, .Malformed}
	}
	out, alloc_err := make([]u8, size, a)
	if alloc_err != nil {return nil, .Out_Of_Memory}
	if same {
		copy(out, source)
		return out, .None
	}
	at := copy(out, source[:start])
	out[at] = '"'
	at += 1
	at += copy(out[at:], result_id)
	out[at] = '"'
	at += 1
	copy(out[at:], source[end:])
	return out, .None
}

// True only when every byte outside the root identifier token is unchanged and
// the result carries exactly the new identifier.
rename_is_confined :: proc(source, out: []u8, source_id, result_id: string) -> bool {
	a, b, e1 := root_id_span(source, source_id)
	c, d, e2 := root_id_span(out, result_id)
	if e1 != .None || e2 != .None {return false}
	if source_id == result_id {return string(source) == string(out)}
	return string(source[:a]) == string(out[:c]) && string(source[b:]) == string(out[d:])
}
