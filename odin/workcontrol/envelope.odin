package workcontrol

// The closed request envelope of the write host. The body must be one JSON
// object with exactly the keys "query" and "variables" and nothing else. The
// decoded query must equal the fixed document byte for byte. The variables must
// be one object whose keys are exactly the listed names, each once, each with a
// string value. Every key is compared after its escapes are decoded, so an
// escaped duplicate such as "query" is a duplicate. Pure and allocation
// free. This check runs before the GraphQL engine and only narrows what the
// engine accepts. It never reads or stores a value.

@(private)
Scan :: struct {
	body: []u8,
	pos:  int,
}

@(private)
scan_ws :: proc "contextless" (s: ^Scan) {
	for s.pos < len(s.body) {
		switch s.body[s.pos] {
		case ' ', '\t', '\n', '\r': s.pos += 1
		case: return
		}
	}
}

@(private)
hex4 :: proc "contextless" (s: ^Scan) -> (v: u32, ok: bool) {
	if s.pos + 4 > len(s.body) { return 0, false }
	for _ in 0 ..< 4 {
		c := s.body[s.pos]
		s.pos += 1
		d: u32
		switch {
		case c >= '0' && c <= '9': d = u32(c - '0')
		case c >= 'a' && c <= 'f': d = u32(c - 'a') + 10
		case c >= 'A' && c <= 'F': d = u32(c - 'A') + 10
		case: return 0, false
		}
		v = v << 4 | d
	}
	return v, true
}

// Decode one JSON string at the cursor and report whether the decoded bytes
// equal want. A mismatch still validates the whole string. Malformed input
// returns ok false. Any non-ASCII text can never equal an ASCII want.
@(private)
scan_string :: proc "contextless" (s: ^Scan, want: string) -> (equal: bool, ok: bool) {
	if s.pos >= len(s.body) || s.body[s.pos] != '"' { return false, false }
	s.pos += 1
	equal = true
	n := 0
	put :: proc "contextless" (eq: ^bool, cnt: ^int, text: string, b: u8) {
		if cnt^ >= len(text) || text[cnt^] != b { eq^ = false }
		cnt^ += 1
	}
	for {
		if s.pos >= len(s.body) { return false, false }
		c := s.body[s.pos]
		s.pos += 1
		switch {
		case c == '"':
			return equal && n == len(want), true
		case c < 0x20:
			return false, false
		case c >= 0x80:
			equal = false
		case c == '\\':
			if s.pos >= len(s.body) { return false, false }
			e := s.body[s.pos]
			s.pos += 1
			switch e {
			case '"', '\\', '/': put(&equal, &n, want, e)
			case 'b': put(&equal, &n, want, 8)
			case 'f': put(&equal, &n, want, 12)
			case 'n': put(&equal, &n, want, 10)
			case 'r': put(&equal, &n, want, 13)
			case 't': put(&equal, &n, want, 9)
			case 'u':
				v, hok := hex4(s)
				if !hok { return false, false }
				if v >= 0xd800 && v <= 0xdbff {
					// A high surrogate must be followed by an escaped low one.
					if s.pos + 2 > len(s.body) || s.body[s.pos] != '\\' || s.body[s.pos + 1] != 'u' { return false, false }
					s.pos += 2
					lo, lok := hex4(s)
					if !lok || lo < 0xdc00 || lo > 0xdfff { return false, false }
					equal = false
				} else if v >= 0xdc00 && v <= 0xdfff {
					return false, false
				} else if v >= 0x80 {
					equal = false
				} else {
					put(&equal, &n, want, u8(v))
				}
			case: return false, false
			}
		case: put(&equal, &n, want, c)
		}
	}
}

// The variables object: exactly the names, each once, each with a string value.
@(private)
scan_variables :: proc "contextless" (s: ^Scan, names: []string) -> bool {
	if len(names) == 0 || len(names) > 16 || s.pos >= len(s.body) || s.body[s.pos] != '{' { return false }
	s.pos += 1
	seen: u32
	count := 0
	for {
		scan_ws(s)
		start := s.pos
		matched := -1
		for name, i in names {
			s.pos = start
			equal, ok := scan_string(s, name)
			if !ok { return false }
			if equal { matched = i }
		}
		if matched < 0 || seen & (1 << u32(matched)) != 0 { return false }
		seen |= 1 << u32(matched)
		count += 1
		scan_ws(s)
		if s.pos >= len(s.body) || s.body[s.pos] != ':' { return false }
		s.pos += 1
		scan_ws(s)
		_, vok := scan_string(s, "")
		if !vok { return false }
		scan_ws(s)
		if s.pos >= len(s.body) { return false }
		if s.body[s.pos] == ',' {
			s.pos += 1
			continue
		}
		if s.body[s.pos] == '}' {
			s.pos += 1
			break
		}
		return false
	}
	return count == len(names)
}

// True only for the closed envelope described above.
wc_envelope_ok :: proc "contextless" (body: []u8, document: string, names: []string) -> bool {
	s := Scan{body = body}
	scan_ws(&s)
	if s.pos >= len(body) || body[s.pos] != '{' { return false }
	s.pos += 1
	seen_query, seen_vars := false, false
	for {
		scan_ws(&s)
		start := s.pos
		is_query, qok := scan_string(&s, "query")
		if !qok { return false }
		s.pos = start
		is_vars, vok := scan_string(&s, "variables")
		if !vok || (!is_query && !is_vars) { return false }
		scan_ws(&s)
		if s.pos >= len(body) || body[s.pos] != ':' { return false }
		s.pos += 1
		scan_ws(&s)
		if is_query {
			if seen_query { return false }
			seen_query = true
			same, ok := scan_string(&s, document)
			if !ok || !same { return false }
		} else {
			if seen_vars { return false }
			seen_vars = true
			if !scan_variables(&s, names) { return false }
		}
		scan_ws(&s)
		if s.pos >= len(body) { return false }
		if body[s.pos] == ',' {
			s.pos += 1
			continue
		}
		if body[s.pos] == '}' {
			s.pos += 1
			break
		}
		return false
	}
	scan_ws(&s)
	return s.pos == len(body) && seen_query && seen_vars
}
