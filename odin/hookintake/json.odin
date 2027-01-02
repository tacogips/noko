package hookintake

// Strict JSON scanning and canonical encoding. One pass accepts exactly the
// RFC 8259 grammar with valid UTF-8, bounded depth and no duplicate object
// keys at any depth. The canonical form sorts object keys by decoded bytes,
// writes compact structure, normalizes string escapes and keeps number
// lexemes exactly. Numbers are never converted through floats. The canonical
// form is never longer than its input, so one allocation of the input length
// bounds the output.

import "base:runtime"
import "core:bytes"
import "core:slice"
import "core:unicode/utf8"
import policy "./policy"

@(private)
Scanner :: struct {
	data:  []u8,
	pos:   int,
	depth: int,
	alloc: runtime.Allocator,
}

@(private)
Member :: struct {
	key: [dynamic]u8,
	enc: [dynamic]u8,
}

@(private)
put :: proc(out: ^[dynamic]u8, data: []u8) -> bool {
	_, err := append(out, ..data)
	return err == nil
}

@(private)
put_byte :: proc(out: ^[dynamic]u8, b: u8) -> bool {
	_, err := append(out, b)
	return err == nil
}

@(private)
skip_ws :: proc(s: ^Scanner) {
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
expect :: proc(s: ^Scanner, c: u8) -> bool {
	if s.pos < len(s.data) && s.data[s.pos] == c {
		s.pos += 1
		return true
	}
	return false
}

@(private)
hex_val :: proc "contextless" (c: u8) -> int {
	switch {
	case c >= '0' && c <= '9':
		return int(c - '0')
	case c >= 'a' && c <= 'f':
		return int(c - 'a') + 10
	case c >= 'A' && c <= 'F':
		return int(c - 'A') + 10
	}
	return -1
}

@(private)
scan_hex4 :: proc(s: ^Scanner) -> (v: u32, ok: bool) {
	if s.pos + 4 > len(s.data) {
		return 0, false
	}
	for i in 0 ..< 4 {
		d := hex_val(s.data[s.pos + i])
		if d < 0 {
			return 0, false
		}
		v = v << 4 | u32(d)
	}
	s.pos += 4
	return v, true
}

// Appends the decoded bytes of one string. A negative limit means unbounded.
@(private)
scan_string :: proc(s: ^Scanner, dec: ^[dynamic]u8, limit: int) -> Error {
	if !expect(s, '"') {
		return .Bad_Json
	}
	for {
		if s.pos >= len(s.data) {
			return .Bad_Json
		}
		c := s.data[s.pos]
		switch {
		case c == '"':
			s.pos += 1
			return .None
		case c < 0x20:
			return .Bad_Json
		case c == '\\':
			s.pos += 1
			if s.pos >= len(s.data) {
				return .Bad_Json
			}
			e := s.data[s.pos]
			s.pos += 1
			ok := true
			switch e {
			case '"', '\\', '/':
				ok = put_byte(dec, e)
			case 'b':
				ok = put_byte(dec, 8)
			case 'f':
				ok = put_byte(dec, 12)
			case 'n':
				ok = put_byte(dec, 10)
			case 'r':
				ok = put_byte(dec, 13)
			case 't':
				ok = put_byte(dec, 9)
			case 'u':
				r, good := scan_hex4(s)
				if !good {
					return .Bad_Json
				}
				cp := r
				if r >= 0xD800 && r <= 0xDBFF {
					if !expect(s, '\\') || !expect(s, 'u') {
						return .Bad_Json
					}
					lo, good2 := scan_hex4(s)
					if !good2 || lo < 0xDC00 || lo > 0xDFFF {
						return .Bad_Json
					}
					cp = 0x10000 + ((r - 0xD800) << 10) + (lo - 0xDC00)
				} else if r >= 0xDC00 && r <= 0xDFFF {
					return .Bad_Json
				}
				enc, n := utf8.encode_rune(rune(cp))
				ok = put(dec, enc[:n])
			case:
				return .Bad_Json
			}
			if !ok {
				return .Out_Of_Memory
			}
		case c < 0x80:
			s.pos += 1
			if !put_byte(dec, c) {
				return .Out_Of_Memory
			}
		case:
			r, size := utf8.decode_rune(s.data[s.pos:])
			if r == utf8.RUNE_ERROR && size <= 1 {
				return .Bad_Json
			}
			if !put(dec, s.data[s.pos:s.pos + size]) {
				return .Out_Of_Memory
			}
			s.pos += size
		}
		if limit >= 0 && len(dec^) > limit {
			return .Bad_Json
		}
	}
}

// Scans one number lexeme. Reports whether it is a plain integer.
@(private)
scan_number :: proc(s: ^Scanner) -> (start, end: int, is_int: bool, err: Error) {
	start = s.pos
	is_int = true
	digits :: proc(s: ^Scanner) -> int {
		n := 0
		for s.pos < len(s.data) && s.data[s.pos] >= '0' && s.data[s.pos] <= '9' {
			s.pos += 1
			n += 1
		}
		return n
	}
	expect(s, '-')
	if s.pos >= len(s.data) {
		return 0, 0, false, .Bad_Json
	}
	if s.data[s.pos] == '0' {
		s.pos += 1
	} else if s.data[s.pos] >= '1' && s.data[s.pos] <= '9' {
		digits(s)
	} else {
		return 0, 0, false, .Bad_Json
	}
	if expect(s, '.') {
		is_int = false
		if digits(s) == 0 {
			return 0, 0, false, .Bad_Json
		}
	}
	if s.pos < len(s.data) && (s.data[s.pos] == 'e' || s.data[s.pos] == 'E') {
		is_int = false
		s.pos += 1
		if s.pos < len(s.data) && (s.data[s.pos] == '+' || s.data[s.pos] == '-') {
			s.pos += 1
		}
		if digits(s) == 0 {
			return 0, 0, false, .Bad_Json
		}
	}
	return start, s.pos, is_int, .None
}

@(private)
literal :: proc(s: ^Scanner, word: string) -> bool {
	n := len(word)
	if s.pos + n <= len(s.data) && string(s.data[s.pos:s.pos + n]) == word {
		s.pos += n
		return true
	}
	return false
}

@(private)
enc_string :: proc(out: ^[dynamic]u8, dec: []u8) -> bool {
	if !put_byte(out, '"') {
		return false
	}
	hex := "0123456789abcdef"
	for b in dec {
		ok := true
		switch b {
		case '"':
			ok = put(out, []u8{'\\', '"'})
		case '\\':
			ok = put(out, []u8{'\\', '\\'})
		case 8:
			ok = put(out, []u8{'\\', 'b'})
		case 12:
			ok = put(out, []u8{'\\', 'f'})
		case 10:
			ok = put(out, []u8{'\\', 'n'})
		case 13:
			ok = put(out, []u8{'\\', 'r'})
		case 9:
			ok = put(out, []u8{'\\', 't'})
		case:
			if b < 0x20 {
				ok = put(out, []u8{'\\', 'u', '0', '0', hex[b >> 4], hex[b & 15]})
			} else {
				ok = put_byte(out, b)
			}
		}
		if !ok {
			return false
		}
	}
	return put_byte(out, '"')
}

@(private)
member_less :: proc(a, b: Member) -> bool {
	return bytes.compare(a.key[:], b.key[:]) < 0
}

@(private)
free_members :: proc(members: ^[dynamic]Member) {
	for m in members^ {
		delete(m.key)
		delete(m.enc)
	}
	delete(members^)
}

@(private)
canon_object :: proc(s: ^Scanner, out: ^[dynamic]u8) -> Error {
	expect(s, '{')
	members := make([dynamic]Member, 0, 4, s.alloc)
	defer free_members(&members)
	skip_ws(s)
	if !expect(s, '}') {
		for {
			skip_ws(s)
			key := make([dynamic]u8, 0, 16, s.alloc)
			if e := scan_string(s, &key, -1); e != .None {
				delete(key)
				return e
			}
			skip_ws(s)
			enc := make([dynamic]u8, 0, 32, s.alloc)
			if !expect(s, ':') {
				delete(key)
				delete(enc)
				return .Bad_Json
			}
			if !enc_string(&enc, key[:]) || !put_byte(&enc, ':') {
				delete(key)
				delete(enc)
				return .Out_Of_Memory
			}
			if e := canon_value(s, &enc); e != .None {
				delete(key)
				delete(enc)
				return e
			}
			if _, err := append(&members, Member{key, enc}); err != nil {
				delete(key)
				delete(enc)
				return .Out_Of_Memory
			}
			skip_ws(s)
			if expect(s, ',') {
				continue
			}
			if expect(s, '}') {
				break
			}
			return .Bad_Json
		}
	}
	slice.sort_by(members[:], member_less)
	for i in 1 ..< len(members) {
		if bytes.equal(members[i - 1].key[:], members[i].key[:]) {
			return .Bad_Json
		}
	}
	if !put_byte(out, '{') {
		return .Out_Of_Memory
	}
	for m, i in members {
		if i > 0 && !put_byte(out, ',') {
			return .Out_Of_Memory
		}
		if !put(out, m.enc[:]) {
			return .Out_Of_Memory
		}
	}
	if !put_byte(out, '}') {
		return .Out_Of_Memory
	}
	return .None
}

@(private)
canon_array :: proc(s: ^Scanner, out: ^[dynamic]u8) -> Error {
	expect(s, '[')
	if !put_byte(out, '[') {
		return .Out_Of_Memory
	}
	skip_ws(s)
	if !expect(s, ']') {
		for first := true; ; first = false {
			if !first && !put_byte(out, ',') {
				return .Out_Of_Memory
			}
			if e := canon_value(s, out); e != .None {
				return e
			}
			skip_ws(s)
			if expect(s, ',') {
				continue
			}
			if expect(s, ']') {
				break
			}
			return .Bad_Json
		}
	}
	if !put_byte(out, ']') {
		return .Out_Of_Memory
	}
	return .None
}

// Appends the canonical form of the next value.
@(private)
canon_value :: proc(s: ^Scanner, out: ^[dynamic]u8) -> Error {
	skip_ws(s)
	if s.pos >= len(s.data) {
		return .Bad_Json
	}
	c := s.data[s.pos]
	switch {
	case c == '{' || c == '[':
		s.depth += 1
		if s.depth > policy.MAX_JSON_DEPTH {
			return .Bad_Json
		}
		e := canon_object(s, out) if c == '{' else canon_array(s, out)
		s.depth -= 1
		return e
	case c == '"':
		dec := make([dynamic]u8, 0, 16, s.alloc)
		defer delete(dec)
		if e := scan_string(s, &dec, -1); e != .None {
			return e
		}
		return .None if enc_string(out, dec[:]) else .Out_Of_Memory
	case c == 't' || c == 'f' || c == 'n':
		a := s.pos
		if !literal(s, "true") && !literal(s, "false") && !literal(s, "null") {
			return .Bad_Json
		}
		return .None if put(out, s.data[a:s.pos]) else .Out_Of_Memory
	case c == '-' || (c >= '0' && c <= '9'):
		a, b, _, e := scan_number(s)
		if e != .None {
			return e
		}
		return .None if put(out, s.data[a:b]) else .Out_Of_Memory
	}
	return .Bad_Json
}

// Starts a top-level object scan. The caller reads members with
// next_member and read_key, then calls finish_object.
@(private)
open_object :: proc(s: ^Scanner) -> bool {
	skip_ws(s)
	if !expect(s, '{') {
		return false
	}
	s.depth = 1
	return true
}

// Reports whether another member follows. `first` is true before the first.
@(private)
next_member :: proc(s: ^Scanner, first: bool) -> (more: bool, ok: bool) {
	skip_ws(s)
	if first {
		if expect(s, '}') {
			return false, true
		}
		return true, true
	}
	if expect(s, ',') {
		return true, true
	}
	if expect(s, '}') {
		return false, true
	}
	return false, false
}

@(private)
read_key :: proc(s: ^Scanner, dec: ^[dynamic]u8) -> Error {
	clear(dec)
	skip_ws(s)
	if e := scan_string(s, dec, 16); e != .None {
		return e
	}
	skip_ws(s)
	if !expect(s, ':') {
		return .Bad_Json
	}
	skip_ws(s)
	return .None
}

// Only trailing whitespace may follow the closed top-level object.
@(private)
finish_object :: proc(s: ^Scanner) -> bool {
	skip_ws(s)
	return s.pos == len(s.data)
}
