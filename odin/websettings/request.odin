// Strict request bodies. One flat object with the expected keys, each at most
// once, and nothing after it. Every other JSON shape is refused.
package websettings

import "core:unicode"
import "core:unicode/utf8"

Issue_Request :: struct {
	name:        Text(NAME_MAX),
	scope:       Scope,
	has_expires: bool,
	expires_at:  i64,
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
		case ' ', '\t', '\r', '\n':
			s.at += 1
		case:
			return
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
	skip_space(s)
	if len(s.data) - s.at < len(word) || string(s.data[s.at:s.at + len(word)]) != word {return false}
	s.at += len(word)
	return true
}

@(private)
at_end :: proc(s: ^Scanner) -> bool {
	skip_space(s)
	return s.at == len(s.data)
}

@(private)
hex4 :: proc(s: ^Scanner) -> (value: rune, ok: bool) {
	if len(s.data) - s.at < 4 {return 0, false}
	for _ in 0 ..< 4 {
		c := s.data[s.at]
		s.at += 1
		switch c {
		case '0' ..= '9':
			value = value * 16 + rune(c - '0')
		case 'a' ..= 'f':
			value = value * 16 + rune(c - 'a' + 10)
		case 'A' ..= 'F':
			value = value * 16 + rune(c - 'A' + 10)
		case:
			return 0, false
		}
	}
	return value, true
}

// One escaped code point after the backslash.
@(private)
escape :: proc(s: ^Scanner) -> (r: rune, ok: bool) {
	if s.at >= len(s.data) {return 0, false}
	c := s.data[s.at]
	s.at += 1
	switch c {
	case '"', '\\', '/':
		return rune(c), true
	case 'b':
		return '\b', true
	case 'f':
		return '\f', true
	case 'n':
		return '\n', true
	case 'r':
		return '\r', true
	case 't':
		return '\t', true
	case 'u':
		high := hex4(s) or_return
		if high >= 0xdc00 && high <= 0xdfff {return 0, false}
		if high < 0xd800 || high > 0xdbff {return high, true}
		if len(s.data) - s.at < 2 || s.data[s.at] != '\\' || s.data[s.at + 1] != 'u' {return 0, false}
		s.at += 2
		low := hex4(s) or_return
		if low < 0xdc00 || low > 0xdfff {return 0, false}
		return 0x10000 + (high - 0xd800) << 10 + (low - 0xdc00), true
	}
	return 0, false
}

// A decoded string into out. A value longer than out is refused.
@(private)
string_value :: proc(s: ^Scanner, out: []u8) -> (n: int, ok: bool) {
	if !take(s, '"') {return 0, false}
	for s.at < len(s.data) {
		c := s.data[s.at]
		if c == '"' {
			s.at += 1
			return n, utf8.valid_string(string(out[:n]))
		}
		if c < 0x20 {return 0, false}
		if c == '\\' {
			s.at += 1
			r := escape(s) or_return
			encoded, width := utf8.encode_rune(r)
			if width > len(out) - n {return 0, false}
			copy(out[n:], encoded[:width])
			n += width
			continue
		}
		if n >= len(out) {return 0, false}
		out[n] = c
		n += 1
		s.at += 1
	}
	return 0, false
}

// Calls field once per member. The handler reports false for unknown or
// repeated keys and bad values.
@(private)
object_fields :: proc(body: []u8, user: ^$T, field: proc(user: ^T, s: ^Scanner, key: string) -> bool) -> bool {
	if !utf8.valid_string(string(body)) {return false}
	s := Scanner{data = body}
	if !take(&s, '{') {return false}
	if take(&s, '}') {return at_end(&s)}
	for {
		name: [32]u8
		n := string_value(&s, name[:]) or_return
		if !take(&s, ':') || !field(user, &s, string(name[:n])) {return false}
		if take(&s, '}') {return at_end(&s)}
		if !take(&s, ',') {return false}
	}
}

// Non-empty, trimmed, bounded and free of control characters.
name_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > NAME_MAX || !utf8.valid_string(name) {return false}
	first, _ := utf8.decode_rune_in_string(name)
	last, _ := utf8.decode_last_rune_in_string(name)
	if unicode.is_white_space(first) || unicode.is_white_space(last) {return false}
	for r in name {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {return false}
	}
	return true
}

// A canonical positive i64 written as plain digits.
@(private)
positive_integer :: proc(s: ^Scanner) -> (value: i64, ok: bool) {
	skip_space(s)
	if s.at >= len(s.data) || s.data[s.at] < '1' || s.data[s.at] > '9' {return 0, false}
	for s.at < len(s.data) && s.data[s.at] >= '0' && s.data[s.at] <= '9' {
		digit := i64(s.data[s.at] - '0')
		if value > (max(i64) - digit) / 10 {return 0, false}
		value = value * 10 + digit
		s.at += 1
	}
	return value, true
}

@(private)
Issue_Fields :: struct {
	request:                       Issue_Request,
	has_name, has_scope, has_time: bool,
}

@(private)
issue_field :: proc(f: ^Issue_Fields, s: ^Scanner, key: string) -> bool {
	switch key {
	case "name":
		if f.has_name {return false}
		f.has_name = true
		buf: [NAME_MAX]u8
		n := string_value(s, buf[:]) or_return
		if !name_valid(string(buf[:n])) {return false}
		f.request.name = text_make(NAME_MAX, string(buf[:n])) or_return
		return true
	case "scope":
		if f.has_scope {return false}
		f.has_scope = true
		buf: [8]u8
		n := string_value(s, buf[:]) or_return
		for name, scope in scope_names {
			if string(buf[:n]) == name {
				f.request.scope = scope
				return true
			}
		}
		return false
	case "expiresAt":
		if f.has_time {return false}
		f.has_time = true
		if literal(s, "null") {return true}
		f.request.expires_at = positive_integer(s) or_return
		f.request.has_expires = true
		return true
	}
	return false
}

// An expiry must lie after now.
parse_issue :: proc(body: []u8, now: i64) -> (request: Issue_Request, ok: bool) {
	f: Issue_Fields
	if !object_fields(body, &f, issue_field) || !f.has_name || !f.has_scope {return {}, false}
	if f.request.has_expires && f.request.expires_at <= now {return {}, false}
	return f.request, true
}

@(private)
Policy_Fields :: struct {
	seen, require: bool,
}

@(private)
policy_field :: proc(f: ^Policy_Fields, s: ^Scanner, key: string) -> bool {
	if key != "requireClientKey" || f.seen {return false}
	f.seen = true
	if literal(s, "true") {
		f.require = true
		return true
	}
	return literal(s, "false")
}

parse_policy :: proc(body: []u8) -> (require: bool, ok: bool) {
	f: Policy_Fields
	if !object_fields(body, &f, policy_field) || !f.seen {return false, false}
	return f.require, true
}

@(private)
Revoke_Fields :: struct {
	seen: bool,
	id:   Text(ID_MAX),
}

@(private)
revoke_field :: proc(f: ^Revoke_Fields, s: ^Scanner, key: string) -> bool {
	if key != "id" || f.seen {return false}
	f.seen = true
	buf: [ID_MAX]u8
	n := string_value(s, buf[:]) or_return
	if !id_valid(string(buf[:n])) {return false}
	f.id = text_make(ID_MAX, string(buf[:n])) or_return
	return true
}

parse_revoke :: proc(body: []u8) -> (id: Text(ID_MAX), ok: bool) {
	f: Revoke_Fields
	if !object_fields(body, &f, revoke_field) || !f.seen {return {}, false}
	return f.id, true
}

@(private)
no_field :: proc(seen: ^bool, s: ^Scanner, key: string) -> bool {
	return false
}

// Exactly the empty object.
parse_empty :: proc(body: []u8) -> bool {
	unused: bool
	return object_fields(body, &unused, no_field)
}
