package flowplan

import "core:unicode/utf8"

// Preorder. The children occupy [index+1,next). Keys are tokens too.
// All spans refer to the caller's source or decoded buffer.
@(private)
Token_Kind :: enum u8 {Object, Array, Key, Text, Number, True, False, Null}
@(private)
Token :: struct {
	kind: Token_Kind,
	start, end, next, offset, size: u32,
}
#assert(size_of(Token) <= 48)
@(private)
Syntax :: enum u8 {None, Invalid_Json, Limit}
@(private)
Position :: struct {object: bool, ordinal: u32}
@(private)
Scan :: struct {
	code: Syntax,
	at, count, used, depth: int,
	path: [64]Position,
}

// Scalar grammar shared with the original flowgraph scanner.
@(private)
is_ws :: proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r'
}

@(private)
skip_ws :: proc "contextless" (d: []u8, i: int) -> int {
	i := i
	for i < len(d) && is_ws(d[i]) {
		i += 1
	}
	return i
}

@(private)
hex_val :: proc "contextless" (c: u8) -> (v: u32, ok: bool) {
	switch {
	case c >= '0' && c <= '9': return u32(c - '0'), true
	case c >= 'a' && c <= 'f': return u32(c - 'a') + 10, true
	case c >= 'A' && c <= 'F': return u32(c - 'A') + 10, true
	}
	return 0, false
}

// Length of the well-formed UTF-8 sequence at i (lead byte >= 0x80), else 0.
// Rejects overlongs, surrogates and code points above U+10FFFF.
@(private)
utf8_len :: proc "contextless" (d: []u8, i: int) -> int {
	cont :: proc "contextless" (d: []u8, i: int, lo, hi: u8) -> bool {
		return i < len(d) && d[i] >= lo && d[i] <= hi
	}
	c := d[i]
	switch {
	case c >= 0xC2 && c <= 0xDF:
		if cont(d, i + 1, 0x80, 0xBF) { return 2 }
	case c == 0xE0:
		if cont(d, i + 1, 0xA0, 0xBF) && cont(d, i + 2, 0x80, 0xBF) { return 3 }
	case c == 0xED:
		if cont(d, i + 1, 0x80, 0x9F) && cont(d, i + 2, 0x80, 0xBF) { return 3 }
	case c >= 0xE1 && c <= 0xEF:
		if cont(d, i + 1, 0x80, 0xBF) && cont(d, i + 2, 0x80, 0xBF) { return 3 }
	case c == 0xF0:
		if cont(d, i + 1, 0x90, 0xBF) && cont(d, i + 2, 0x80, 0xBF) && cont(d, i + 3, 0x80, 0xBF) { return 4 }
	case c >= 0xF1 && c <= 0xF3:
		if cont(d, i + 1, 0x80, 0xBF) && cont(d, i + 2, 0x80, 0xBF) && cont(d, i + 3, 0x80, 0xBF) { return 4 }
	case c == 0xF4:
		if cont(d, i + 1, 0x80, 0x8F) && cont(d, i + 2, 0x80, 0xBF) && cont(d, i + 3, 0x80, 0xBF) { return 4 }
	}
	return 0
}

// RFC 8259 number grammar, checked without conversion.
@(private)
scan_number :: proc "contextless" (d: []u8, i: int) -> (int, Syntax) {
	i := i
	n := len(d)
	digit :: proc "contextless" (d: []u8, i: int) -> bool {
		return i < len(d) && d[i] >= '0' && d[i] <= '9'
	}
	if i < n && d[i] == '-' { i += 1 }
	if !digit(d, i) { return i, .Invalid_Json }
	if d[i] == '0' {
		i += 1
	} else {
		for digit(d, i) { i += 1 }
	}
	if i < n && d[i] == '.' {
		i += 1
		if !digit(d, i) { return i, .Invalid_Json }
		for digit(d, i) { i += 1 }
	}
	if i < n && (d[i] == 'e' || d[i] == 'E') {
		i += 1
		if i < n && (d[i] == '+' || d[i] == '-') { i += 1 }
		if !digit(d, i) { return i, .Invalid_Json }
		for digit(d, i) { i += 1 }
	}
	return i, .None
}

@(private)
quad :: proc "contextless" (d: []u8, i: ^int) -> (v: u32, ok: bool) {
	for _ in 0..<4 {
		if i^ == len(d) {return 0,false}
		h := hex_val(d[i^]) or_return
		v = (v << 4) | h
		i^ += 1
	}
	return v,true
}

@(private)
quoted :: proc "contextless" (d, pool: []u8, s: ^Scan) -> bool {
	i := s.at + 1
	defer s.at = i
	for i < len(d) {
		c := d[i]
		if c == '"' {i += 1; return true}
		if c < 32 {return false}
		if c >= 128 {
			n := utf8_len(d,i)
			if n == 0 {return false}
			copy(pool[s.used:],d[i:i+n])
			s.used += n
			i += n
			continue
		}
		if c == '\\' {
			i += 1
			if i == len(d) {return false}
			c = d[i]
			switch c {
			case '"','/','\\':
			case 'b': c = 8
			case 'f': c = 12
			case 'n': c = 10
			case 'r': c = 13
			case 't': c = 9
			case 'u':
				i += 1
				start := i
				x := quad(d,&i) or_return
				if x >= 0xdc00 && x <= 0xdfff {i = start; return false}
				if x >= 0xd800 && x <= 0xdbff {
					if i >= len(d) || d[i] != '\\' {return false}
					i += 1
					if i >= len(d) || d[i] != 'u' {return false}
					i += 1
					y := quad(d,&i) or_return
					if y < 0xdc00 || y > 0xdfff {i -= 4; return false}
					x = 0x10000 + ((x-0xd800)<<10) + y-0xdc00
				}
				buf,n := utf8.encode_rune(rune(x))
				copy(pool[s.used:],buf[:n])
				s.used += n
				continue
			case: return false
			}
		}
		pool[s.used] = c
		s.used += 1
		i += 1
	}
	return false
}

// Caller clears both buffers on failure. Smaller tape slices allow testing
// overflow precedence without constructing a full-sized document.
@(private)
scan :: proc "contextless" (d, pool: []u8, tape: []Token) -> (s: Scan) {
	if len(d) > 1048576 || len(pool) < len(d) {s.code = .Limit; return}
	s.code = .Invalid_Json
	opens: [64]int
	overflow: Scan
	key, after := false,false
	for {
		s.at = skip_ws(d,s.at)
		if s.at == len(d) {
			if after && s.depth == 0 {
				if overflow.code != .None {return overflow}
				s.code = .None
			}
			return
		}
		c := d[s.at]
		if after {
			if s.depth == 0 {return}
			pos := &s.path[s.depth-1]
			if c == ',' {
				pos.ordinal += 1
				key,after = pos.object,false
				s.at += 1
				continue
			}
			if c != (pos.object ? '}' : ']') {return}
			s.at += 1
			s.depth -= 1
			idx := opens[s.depth]
			if idx < len(tape) && idx < 65536 {
				tape[idx].end = u32(s.at)
				tape[idx].next = u32(s.count)
			}
			continue
		}
		if key && c != '"' {return}
		idx := s.count
		store := idx < len(tape) && idx < 65536
		if !store && overflow.code == .None {
			overflow = s
			overflow.code = .Limit
		}
		s.count += 1
		t := Token{start=u32(s.at),next=u32(s.count)}
		after = true
		switch c {
		case '{','[':
			if s.depth == 64 {s.code = .Limit; return}
			object := c == '{'
			t.kind = object ? .Object : .Array
			s.at = skip_ws(d,s.at+1)
			if s.at < len(d) && d[s.at] == (object ? '}' : ']') {
				s.at += 1
			} else {
				opens[s.depth] = idx
				s.path[s.depth] = Position{object,0}
				s.depth += 1
				key,after = object,false
			}
		case '"':
			t.kind = key ? .Key : .Text
			t.offset = u32(s.used)
			if !quoted(d,pool,&s) {return}
			t.size = u32(s.used)-t.offset
		case 't','f','n':
			lit := c == 't' ? "true" : c == 'f' ? "false" : "null"
			t.kind = c == 't' ? .True : c == 'f' ? .False : .Null
			for j in 0..<len(lit) {
				if s.at == len(d) || d[s.at] != lit[j] {return}
				s.at += 1
			}
		case:
			err: Syntax
			s.at,err = scan_number(d,s.at)
			if err != .None {return}
			t.kind = .Number
		}
		t.end = u32(s.at)
		if store {tape[idx] = t}
		if t.kind == .Key {
			s.at = skip_ws(d,s.at)
			if s.at == len(d) || d[s.at] != ':' {return}
			s.at += 1
			key,after = false,false
		}
	}
}
