package modelfetch

// A forward JSON scanner: it validates the whole document, allocates only for
// strings the decoder asks for and bounds nesting. The provider documents are
// larger than a tree parser's node bound allows.

import "core:mem"
import "core:unicode/utf8"

MAX_DEPTH :: 32

@(private)
Scanner :: struct {
	data:  []u8,
	pos:   int,
	depth: int,
	bad:   bool,
}

@(private)
Kind :: enum {
	Invalid,
	Object,
	Array,
	String,
	Number,
	True,
	False,
	Null,
}

@(private)
skip_space :: proc(s: ^Scanner) {
	for s.pos < len(s.data) {
		switch s.data[s.pos] {
		case ' ', '\t', '\r', '\n': s.pos += 1
		case: return
		}
	}
}

@(private)
peek_kind :: proc(s: ^Scanner) -> Kind {
	skip_space(s)
	if s.bad || s.pos >= len(s.data) {
		return .Invalid
	}
	switch s.data[s.pos] {
	case '{': return .Object
	case '[': return .Array
	case '"': return .String
	case '-', '0' ..= '9': return .Number
	case 't': return .True
	case 'f': return .False
	case 'n': return .Null
	}
	return .Invalid
}

@(private)
fail :: proc(s: ^Scanner) {
	s.bad = true
}

@(private)
eat :: proc(s: ^Scanner, c: u8) -> bool {
	skip_space(s)
	if !s.bad && s.pos < len(s.data) && s.data[s.pos] == c {
		s.pos += 1
		return true
	}
	return false
}

@(private)
hex_value :: proc(c: u8) -> int {
	switch c {
	case '0' ..= '9': return int(c - '0')
	case 'a' ..= 'f': return int(c - 'a') + 10
	case 'A' ..= 'F': return int(c - 'A') + 10
	}
	return -1
}

@(private)
hex4 :: proc(s: ^Scanner) -> int {
	if s.pos + 4 > len(s.data) {
		return -1
	}
	v := 0
	for i in 0 ..< 4 {
		d := hex_value(s.data[s.pos + i])
		if d < 0 {
			return -1
		}
		v = v << 4 | d
	}
	s.pos += 4
	return v
}

// Reads one string. With a nil buffer it only validates. It returns the number
// of bytes written and false when the buffer was too small.
@(private)
read_string :: proc(s: ^Scanner, buf: []u8) -> (n: int, fits: bool) {
	fits = true
	if !eat(s, '"') {
		fail(s)
		return
	}
	put :: proc(buf: []u8, n: ^int, fits: ^bool, bytes: []u8) {
		if buf == nil {
			return
		}
		if n^ + len(bytes) > len(buf) {
			fits^ = false
			return
		}
		n^ += copy(buf[n^:], bytes)
	}
	for {
		if s.pos >= len(s.data) {
			fail(s)
			return
		}
		c := s.data[s.pos]
		switch {
		case c == '"':
			s.pos += 1
			return
		case c < 0x20:
			fail(s)
			return
		case c == '\\':
			s.pos += 1
			if s.pos >= len(s.data) {
				fail(s)
				return
			}
			e := s.data[s.pos]
			s.pos += 1
			one: [1]u8
			switch e {
			case '"', '\\', '/': one[0] = e
			case 'b': one[0] = 8
			case 'f': one[0] = 12
			case 'n': one[0] = '\n'
			case 'r': one[0] = '\r'
			case 't': one[0] = '\t'
			case 'u':
				v := hex4(s)
				if v < 0 {
					fail(s)
					return
				}
				if v >= 0xd800 && v < 0xdc00 {
					if s.pos + 2 > len(s.data) || s.data[s.pos] != '\\' || s.data[s.pos + 1] != 'u' {
						fail(s)
						return
					}
					s.pos += 2
					low := hex4(s)
					if low < 0xdc00 || low > 0xdfff {
						fail(s)
						return
					}
					v = 0x10000 + ((v - 0xd800) << 10) + (low - 0xdc00)
				} else if v >= 0xdc00 && v <= 0xdfff {
					fail(s)
					return
				}
				enc, size := utf8.encode_rune(rune(v))
				put(buf, &n, &fits, enc[:size])
				continue
			case:
				fail(s)
				return
			}
			put(buf, &n, &fits, one[:])
		case c < 0x80:
			put(buf, &n, &fits, s.data[s.pos:s.pos + 1])
			s.pos += 1
		case:
			r, size := utf8.decode_rune(s.data[s.pos:])
			if r == utf8.RUNE_ERROR && size <= 1 {
				fail(s)
				return
			}
			put(buf, &n, &fits, s.data[s.pos:s.pos + size])
			s.pos += size
		}
	}
}

// A wanted string, copied. A string over `limit` bytes is Bad_Model territory
// and is reported through long.
@(private)
string_value :: proc(s: ^Scanner, a: mem.Allocator) -> (value: string, long: bool) {
	if peek_kind(s) != .String {
		fail(s)
		return
	}
	buf: [1024]u8
	n, fits := read_string(s, buf[:])
	if s.bad {
		return
	}
	if !fits {
		return "", true
	}
	out, err := make([]u8, n, a)
	if err != nil {
		fail(s)
		return
	}
	copy(out, buf[:n])
	return string(out), false
}

@(private)
skip_number :: proc(s: ^Scanner) {
	digits :: proc(s: ^Scanner) -> int {
		n := 0
		for s.pos < len(s.data) && s.data[s.pos] >= '0' && s.data[s.pos] <= '9' {
			s.pos += 1
			n += 1
		}
		return n
	}
	if s.pos < len(s.data) && s.data[s.pos] == '-' {
		s.pos += 1
	}
	if s.pos < len(s.data) && s.data[s.pos] == '0' {
		s.pos += 1
	} else if digits(s) == 0 {
		fail(s)
		return
	}
	if s.pos < len(s.data) && s.data[s.pos] == '.' {
		s.pos += 1
		if digits(s) == 0 {
			fail(s)
			return
		}
	}
	if s.pos < len(s.data) && (s.data[s.pos] == 'e' || s.data[s.pos] == 'E') {
		s.pos += 1
		if s.pos < len(s.data) && (s.data[s.pos] == '+' || s.data[s.pos] == '-') {
			s.pos += 1
		}
		if digits(s) == 0 {
			fail(s)
		}
	}
}

@(private)
literal :: proc(s: ^Scanner, word: string) {
	if s.pos + len(word) > len(s.data) || string(s.data[s.pos:s.pos + len(word)]) != word {
		fail(s)
		return
	}
	s.pos += len(word)
}

// Containers: enter, then ask for the next member until done.
@(private)
enter :: proc(s: ^Scanner, open: u8) -> bool {
	if !eat(s, open) || s.depth >= MAX_DEPTH {
		fail(s)
		return false
	}
	s.depth += 1
	return true
}

// The next object key into buf. `long` says the key did not fit, so it is no
// wanted key. False at the end of the object or on error.
@(private)
next_member :: proc(s: ^Scanner, first: ^bool, buf: []u8) -> (key: string, ok: bool) {
	if eat(s, '}') {
		s.depth -= 1
		return "", false
	}
	if !first^ && !eat(s, ',') {
		fail(s)
		return "", false
	}
	first^ = false
	if peek_kind(s) != .String {
		fail(s)
		return "", false
	}
	n, fits := read_string(s, buf)
	if s.bad || !eat(s, ':') {
		fail(s)
		return "", false
	}
	return string(buf[:n]) if fits else "", true
}

@(private)
next_element :: proc(s: ^Scanner, first: ^bool) -> bool {
	if eat(s, ']') {
		s.depth -= 1
		return false
	}
	if !first^ && !eat(s, ',') {
		fail(s)
		return false
	}
	first^ = false
	return !s.bad
}

// Validate and pass over one value without allocation.
@(private)
skip_value :: proc(s: ^Scanner) {
	switch peek_kind(s) {
	case .Object:
		if !enter(s, '{') {
			return
		}
		first := true
		key: [1]u8
		for {
			_, more := next_member(s, &first, key[:])
			if !more {
				return
			}
			skip_value(s)
			if s.bad {
				return
			}
		}
	case .Array:
		if !enter(s, '[') {
			return
		}
		first := true
		for next_element(s, &first) {
			skip_value(s)
			if s.bad {
				return
			}
		}
	case .String: read_string(s, nil)
	case .Number: skip_number(s)
	case .True: literal(s, "true")
	case .False: literal(s, "false")
	case .Null: literal(s, "null")
	case .Invalid: fail(s)
	}
}

// Only whitespace may follow the document.
@(private)
at_end :: proc(s: ^Scanner) -> bool {
	skip_space(s)
	return !s.bad && s.pos == len(s.data) && s.depth == 0
}

// Quotes validate decoded key uniqueness throughout the response, including
// objects whose values the projection skips. The scratch is exactly body
// sized: decoded keys never occupy more bytes than their wire spellings.
@(private)
Strict_Scan :: struct {
	keys: []u8,
	used: int,
	members_left: int,
	allocator: mem.Allocator,
}

@(private)
strict_value :: proc(s: ^Scanner, scratch: ^Strict_Scan) -> Reason {
	#partial switch peek_kind(s) {
	case .Object:
		if !enter(s, '{') {return .Malformed}
		saved := scratch.used
		defer scratch.used = saved
		keys := make(map[string]bool, scratch.allocator)
		defer delete(keys)
		first := true
		for {
			buf := scratch.keys[scratch.used:]
			key, more := next_member(s, &first, buf)
			if s.bad {return .Malformed}
			if !more {return .None}
			if key in keys || scratch.members_left == 0 {return .Malformed}
			scratch.members_left -= 1
			scratch.used += len(key)
			if _, failed := map_insert(&keys, key, true); failed != nil {return .Memory}
			if why := strict_value(s, scratch); why != .None {return why}
		}
	case .Array:
		if !enter(s, '[') {return .Malformed}
		first := true
		for next_element(s, &first) {
			if why := strict_value(s, scratch); why != .None {return why}
		}
	case:
		skip_value(s)
	}
	return .Malformed if s.bad else .None
}
