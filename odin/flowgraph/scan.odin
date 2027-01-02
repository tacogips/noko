package flowgraph

// Phase 2 of design.md: one strict UTF-8 JSON value, validated left to right
// over the whole snapshot with a fixed 64-entry container stack and no
// allocation. The first violation in byte order wins, so a malformed or
// over-deep skipped payload always reports before any projection error.
//
// The helpers below the scanner (`decode_string`, `skip_value`) are only for
// bytes this scanner already accepted. They allocate nothing.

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

// Four hex digits starting at i.
@(private)
hex4 :: proc "contextless" (d: []u8, i: int) -> (v: u32, ok: bool) {
	if i < 0 || i + 4 > len(d) { return 0, false }
	for k in 0 ..< 4 {
		h := hex_val(d[i + k]) or_return
		v = v << 4 | h
	}
	return v, true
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

// d[i] is the opening quote. Returns the index after the closing quote.
@(private)
scan_string :: proc "contextless" (d: []u8, i: int) -> (int, Code) {
	i := i
	i += 1
	n := len(d)
	for i < n {
		c := d[i]
		switch {
		case c == '"':
			return i + 1, .None
		case c < 0x20:
			return i, .Invalid_Json
		case c == '\\':
			i += 1
			if i >= n { return i, .Invalid_Json }
			switch d[i] {
			case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
				i += 1
			case 'u':
				v, ok := hex4(d, i + 1)
				if !ok { return i, .Invalid_Json }
				i += 5
				if v >= 0xD800 && v <= 0xDBFF {
					if i + 1 >= n || d[i] != '\\' || d[i + 1] != 'u' { return i, .Invalid_Json }
					lo, lok := hex4(d, i + 2)
					if !lok || lo < 0xDC00 || lo > 0xDFFF { return i, .Invalid_Json }
					i += 6
				} else if v >= 0xDC00 && v <= 0xDFFF {
					return i, .Invalid_Json
				}
			case:
				return i, .Invalid_Json
			}
		case c < 0x80:
			i += 1
		case:
			l := utf8_len(d, i)
			if l == 0 { return i, .Invalid_Json }
			i += l
		}
	}
	return i, .Invalid_Json
}

// RFC 8259 number grammar, checked without conversion.
@(private)
scan_number :: proc "contextless" (d: []u8, i: int) -> (int, Code) {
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
scan_literal :: proc "contextless" (d: []u8, i: int, lit: string) -> (int, Code) {
	if i + len(lit) > len(d) || string(d[i:i + len(lit)]) != lit {
		return i, .Invalid_Json
	}
	return i + len(lit), .None
}

// Validate the whole snapshot. `.Limit` means a container opened at depth 65.
scan_json :: proc "contextless" (d: []u8) -> Code {
	Mode :: enum u8 {
		Value,
		Key,
		After,
	}
	stack: [MAX_DEPTH]u8 // 'o' object, 'a' array
	sp := 0
	i := 0
	n := len(d)
	mode := Mode.Value
	c: Code
	for {
		switch mode {
		case .Value:
			i = skip_ws(d, i)
			if i >= n { return .Invalid_Json }
			switch d[i] {
			case '{':
				if sp == MAX_DEPTH { return .Limit }
				stack[sp] = 'o'
				sp += 1
				i = skip_ws(d, i + 1)
				if i < n && d[i] == '}' {
					sp -= 1
					i += 1
					mode = .After
				} else {
					mode = .Key
				}
			case '[':
				if sp == MAX_DEPTH { return .Limit }
				stack[sp] = 'a'
				sp += 1
				i = skip_ws(d, i + 1)
				if i < n && d[i] == ']' {
					sp -= 1
					i += 1
					mode = .After
				}
			case '"':
				i, c = scan_string(d, i)
				if c != .None { return c }
				mode = .After
			case 't':
				i, c = scan_literal(d, i, "true")
				if c != .None { return c }
				mode = .After
			case 'f':
				i, c = scan_literal(d, i, "false")
				if c != .None { return c }
				mode = .After
			case 'n':
				i, c = scan_literal(d, i, "null")
				if c != .None { return c }
				mode = .After
			case '-', '0' ..= '9':
				i, c = scan_number(d, i)
				if c != .None { return c }
				mode = .After
			case:
				return .Invalid_Json
			}
		case .Key:
			i = skip_ws(d, i)
			if i >= n || d[i] != '"' { return .Invalid_Json }
			i, c = scan_string(d, i)
			if c != .None { return c }
			i = skip_ws(d, i)
			if i >= n || d[i] != ':' { return .Invalid_Json }
			i += 1
			mode = .Value
		case .After:
			i = skip_ws(d, i)
			if sp == 0 {
				return .None if i == n else .Invalid_Json
			}
			if i >= n { return .Invalid_Json }
			switch d[i] {
			case ',':
				i += 1
				mode = .Key if stack[sp - 1] == 'o' else .Value
			case '}':
				if stack[sp - 1] != 'o' { return .Invalid_Json }
				sp -= 1
				i += 1
			case ']':
				if stack[sp - 1] != 'a' { return .Invalid_Json }
				sp -= 1
				i += 1
			case:
				return .Invalid_Json
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Helpers for bytes that scan_json accepted.
// ---------------------------------------------------------------------------

// d[p] is the opening quote of a validated string.
@(private)
skip_string :: proc "contextless" (d: []u8, p: int) -> int {
	i := p + 1
	for i < len(d) {
		switch d[i] {
		case '"':  return i + 1
		case '\\': i += 2
		case:      i += 1
		}
	}
	return i
}

// Skip one validated value of any type without retaining anything.
@(private)
skip_value :: proc "contextless" (d: []u8, p: int) -> int {
	i := p
	n := len(d)
	switch d[p] {
	case '"':
		return skip_string(d, p)
	case '{', '[':
		depth := 0
		for i < n {
			switch d[i] {
			case '"':
				i = skip_string(d, i)
				continue
			case '{', '[':
				depth += 1
			case '}', ']':
				depth -= 1
				if depth == 0 { return i + 1 }
			}
			i += 1
		}
		return i
	}
	for i < n {
		switch d[i] {
		case ',', '}', ']', ' ', '\t', '\n', '\r':
			return i
		}
		i += 1
	}
	return i
}

// Decode the validated string at d[p] into out. Bytes beyond len(out) are
// counted but not stored; `over` reports that. Returns the index after the
// closing quote and the decoded length.
@(private)
decode_string :: proc "contextless" (d: []u8, p: int, out: []u8) -> (end, n: int, over: bool) {
	put :: proc "contextless" (out: []u8, n: ^int, b: u8) {
		if n^ < len(out) { out[n^] = b }
		n^ += 1
	}
	i := p + 1
	for i < len(d) && d[i] != '"' {
		c := d[i]
		if c != '\\' {
			put(out, &n, c)
			i += 1
			continue
		}
		e := d[i + 1]
		i += 2
		switch e {
		case 'b': put(out, &n, 8)
		case 'f': put(out, &n, 12)
		case 'n': put(out, &n, 10)
		case 'r': put(out, &n, 13)
		case 't': put(out, &n, 9)
		case 'u':
			v, _ := hex4(d, i)
			i += 4
			if v >= 0xD800 && v <= 0xDBFF {
				lo, _ := hex4(d, i + 2)
				i += 6
				v = 0x10000 + ((v - 0xD800) << 10) + (lo - 0xDC00)
			}
			switch {
			case v < 0x80:
				put(out, &n, u8(v))
			case v < 0x800:
				put(out, &n, u8(0xC0 | v >> 6))
				put(out, &n, u8(0x80 | v & 0x3F))
			case v < 0x10000:
				put(out, &n, u8(0xE0 | v >> 12))
				put(out, &n, u8(0x80 | (v >> 6) & 0x3F))
				put(out, &n, u8(0x80 | v & 0x3F))
			case:
				put(out, &n, u8(0xF0 | v >> 18))
				put(out, &n, u8(0x80 | (v >> 12) & 0x3F))
				put(out, &n, u8(0x80 | (v >> 6) & 0x3F))
				put(out, &n, u8(0x80 | v & 0x3F))
			}
		case:
			put(out, &n, e) // " \ /
		}
	}
	return i + 1, n, n > len(out)
}
