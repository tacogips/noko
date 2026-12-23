package localweb

import "core:strings"

Cleanup :: enum u8 {
	Preserve,
	Remove,
}

// Remove only safe state that is still byte identical to this publication.
cleanup_decision :: proc(present, safe: bool, current, published: []u8) -> Cleanup {
	if !present || !safe || string(current) != string(published) {return .Preserve}
	return .Remove
}

// Sorted compact discovery record in buf.
render_record :: proc(buf: []u8, pid: int, port: u16, probe_token: string) -> string {
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, `{"host":"127.0.0.1","pid":`)
	strings.write_int(&b, pid)
	strings.write_string(&b, `,"port":`)
	strings.write_int(&b, int(port))
	strings.write_string(&b, `,"probe_token":"`)
	strings.write_string(&b, probe_token)
	strings.write_string(&b, `"}`)
	return strings.to_string(b)
}

@(private)
Scanner :: struct {
	data: string,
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
take :: proc(s: ^Scanner, c: u8) -> bool {
	skip_space(s)
	if s.at >= len(s.data) || s.data[s.at] != c {return false}
	s.at += 1
	return true
}

// The raw text between quotes. escaped reports that it is not literal.
@(private)
take_string :: proc(s: ^Scanner) -> (text: string, escaped: bool, ok: bool) {
	if !take(s, '"') {return "", false, false}
	start := s.at
	for s.at < len(s.data) {
		c := s.data[s.at]
		if c == '"' {
			text = s.data[start:s.at]
			s.at += 1
			return text, escaped, true
		}
		if c < 0x20 {break}
		if c == '\\' {
			escaped = true
			s.at += 1
			if s.at >= len(s.data) {break}
			switch s.data[s.at] {
			case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
			case 'u':
				if s.at + 4 >= len(s.data) {return "", false, false}
				for k in 1 ..= 4 {
					if _, hex := hex_value(s.data[s.at + k]); !hex {return "", false, false}
				}
				s.at += 4
			case: return "", false, false
			}
		}
		s.at += 1
	}
	return "", false, false
}

// A literal or a nonnegative integer. number is -1 for every other scalar.
@(private)
take_scalar :: proc(s: ^Scanner) -> (number: i64, ok: bool) {
	literals := [?]string{"null", "true", "false"}
	for literal in literals {
		if strings.has_prefix(s.data[s.at:], literal) {
			s.at += len(literal)
			return -1, true
		}
	}
	start := s.at
	for s.at < len(s.data) && s.data[s.at] >= '0' && s.data[s.at] <= '9' {
		if number > 1 << 40 {return -1, false}
		number = number * 10 + i64(s.data[s.at] - '0')
		s.at += 1
	}
	digits := s.at - start
	if digits == 0 || (digits > 1 && s.data[start] == '0') {return -1, false}
	return number, true
}

// An unambiguous flat JSON object with the exact loopback host and an integer
// port from 1 through 65535. Other scalar members are ignored.
parse_record :: proc(data: []u8) -> (port: u16, ok: bool) {
	port, _, ok = scan_record(data)
	return
}

// The record of an authenticated probe also needs one unescaped probe token of
// TOKEN_BYTES lowercase hex. token borrows data.
parse_probe_record :: proc(data: []u8) -> (port: u16, token: string, ok: bool) {
	port, token, ok = scan_record(data)
	if !ok || !probe_token_ok(token) {return 0, "", false}
	return
}

probe_token_ok :: proc(token: string) -> bool {
	if len(token) != TOKEN_BYTES {return false}
	for i in 0 ..< len(token) {
		switch token[i] {
		case '0' ..= '9', 'a' ..= 'f':
		case: return false
		}
	}
	return true
}

// token is empty unless probe_token was a literal string.
@(private)
scan_record :: proc(data: []u8) -> (port: u16, token: string, ok: bool) {
	if len(data) == 0 || len(data) > RECORD_MAX || !valid_utf8(string(data)) {return 0, "", false}
	s := Scanner{data = string(data)}
	if !take(&s, '{') {return 0, "", false}
	keys: [16]string
	count := 0
	host_seen := false
	number: i64 = 0
	for {
		key, key_escaped, key_ok := take_string(&s)
		if !key_ok || key_escaped || count == len(keys) || !take(&s, ':') {return 0, "", false}
		for seen in keys[:count] {
			if seen == key {return 0, "", false}
		}
		keys[count] = key
		count += 1
		skip_space(&s)
		if s.at < len(s.data) && s.data[s.at] == '"' {
			value, value_escaped, value_ok := take_string(&s)
			if !value_ok || key == "port" {return 0, "", false}
			if key == "host" {
				if value_escaped || value != LOOPBACK_HOST {return 0, "", false}
				host_seen = true
			}
			if key == "probe_token" && !value_escaped {token = value}
		} else {
			value, value_ok := take_scalar(&s)
			if !value_ok || key == "host" {return 0, "", false}
			if key == "port" {
				if value < 1 || value > 65535 {return 0, "", false}
				number = value
			}
		}
		if take(&s, ',') {continue}
		break
	}
	if !take(&s, '}') {return 0, "", false}
	skip_space(&s)
	if s.at != len(s.data) || !host_seen || number == 0 {return 0, "", false}
	return u16(number), token, true
}
