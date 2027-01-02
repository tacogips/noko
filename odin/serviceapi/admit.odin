package serviceapi

import "core:mem"

// Document admission. The vendored engine accepts fragments, directives, aliases and
// merged duplicate selections. The service allows none of them, so one lexical pass
// over the decoded query refuses them before the engine plans anything. The pass
// reads borrowed bytes, keeps its sets on the stack and never expands anything.

MAX_LEVELS :: 8 // brace levels the pass tracks, the engine depth limit is stricter
MAX_JSON_DEPTH :: 8 // envelope nesting, covers {"variables":{"scopes":["read"]}}

Gate :: enum u8 {
	Ok,
	Bad_Request,
	Syntax,
	Unsupported,
	Validation,
	Depth,
	Selections,
	Out_Of_Memory,
}

// -- envelope --------------------------------------------------------------

@(private)
is_space :: proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r'
}

@(private)
skip_space :: proc "contextless" (s: string, i: ^int) {
	for i^ < len(s) && is_space(s[i^]) {i^ += 1}
}

// Position after the closing quote of the string that starts at s[i]. Returns the
// bounds of the raw text between the quotes.
@(private)
raw_string :: proc "contextless" (s: string, i: ^int) -> (raw: string, ok: bool) {
	if i^ >= len(s) || s[i^] != '"' {return "", false}
	start := i^ + 1
	j := start
	for j < len(s) {
		c := s[j]
		if c < 0x20 {return "", false}
		if c == '\\' {
			j += 2
			continue
		}
		if c == '"' {
			i^ = j + 1
			return s[start:j], true
		}
		j += 1
	}
	return "", false
}

// Skip one JSON value with a nesting cap. Only the shape matters here, the engine
// validates the content.
@(private)
skip_value :: proc "contextless" (s: string, i: ^int, depth: int) -> Gate {
	skip_space(s, i)
	if i^ >= len(s) {return .Bad_Request}
	switch s[i^] {
	case '"':
		_, ok := raw_string(s, i)
		return .Ok if ok else .Bad_Request
	case '{', '[':
		if depth >= MAX_JSON_DEPTH {return .Depth}
		close_byte: u8 = '}' if s[i^] == '{' else ']'
		is_object := close_byte == '}'
		i^ += 1
		skip_space(s, i)
		if i^ < len(s) && s[i^] == close_byte {
			i^ += 1
			return .Ok
		}
		for {
			skip_space(s, i)
			if is_object {
				if _, ok := raw_string(s, i); !ok {return .Bad_Request}
				skip_space(s, i)
				if i^ >= len(s) || s[i^] != ':' {return .Bad_Request}
				i^ += 1
			}
			if g := skip_value(s, i, depth + 1); g != .Ok {return g}
			skip_space(s, i)
			if i^ >= len(s) {return .Bad_Request}
			if s[i^] == ',' {
				i^ += 1
				continue
			}
			if s[i^] == close_byte {
				i^ += 1
				return .Ok
			}
			return .Bad_Request
		}
	}
	// Number or literal. Any run of the usual characters, the engine decides validity.
	start := i^
	for i^ < len(s) {
		c := s[i^]
		if (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '-' || c == '+' || c == '.' {
			i^ += 1
			continue
		}
		break
	}
	return .Ok if i^ > start else .Bad_Request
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

// Decode a JSON string body into allocator memory. A non ASCII code point becomes
// one 0xFF byte, which the document pass treats as inert text inside a string or
// comment and as a syntax error anywhere else.
@(private)
decode_json_string :: proc(raw: string, allocator: mem.Allocator) -> (owner: []u8, decoded: int, g: Gate) {
	buf, err := make([]u8, len(raw), allocator)
	if err != nil {return nil, 0, .Out_Of_Memory}
	n := 0
	i := 0
	for i < len(raw) {
		c := raw[i]
		if c != '\\' {
			buf[n] = c
			n += 1
			i += 1
			continue
		}
		if i + 1 >= len(raw) {
			delete(buf, allocator)
			return nil, 0, .Bad_Request
		}
		e := raw[i + 1]
		i += 2
		r: u8
		switch e {
		case '"': r = '"'
		case '\\': r = '\\'
		case '/': r = '/'
		case 'n': r = '\n'
		case 't': r = '\t'
		case 'r': r = '\r'
		case 'b': r = 0x08
		case 'f': r = 0x0C
		case 'u':
			if i + 4 > len(raw) {
				delete(buf, allocator)
				return nil, 0, .Bad_Request
			}
			cp: u32
			for k in 0 ..< 4 {
				h, ok := hex_val(raw[i + k])
				if !ok {
					delete(buf, allocator)
					return nil, 0, .Bad_Request
				}
				cp = cp << 4 | h
			}
			i += 4
			r = u8(cp) if cp < 0x80 else 0xFF
		case:
			delete(buf, allocator)
			return nil, 0, .Bad_Request
		}
		buf[n] = r
		n += 1
	}
	return buf, n, .Ok
}

// Find the one "query" member of the request object and decode it into allocator
// memory. A repeated member, a non string value or a malformed shape is refused.
@(private)
extract_query :: proc(body: string, allocator: mem.Allocator) -> (owner: []u8, decoded: int, g: Gate) {
	i := 0
	skip_space(body, &i)
	if i >= len(body) || body[i] != '{' {return nil, 0, .Bad_Request}
	i += 1
	skip_space(body, &i)
	found := false
	raw_query: string
	if i < len(body) && body[i] == '}' {return nil, 0, .Bad_Request}
	for {
		skip_space(body, &i)
		key, ok := raw_string(body, &i)
		if !ok {return nil, 0, .Bad_Request}
		skip_space(body, &i)
		if i >= len(body) || body[i] != ':' {return nil, 0, .Bad_Request}
		i += 1
		skip_space(body, &i)
		if key == "query" {
			if found {return nil, 0, .Bad_Request}
			found = true
			raw_query, ok = raw_string(body, &i)
			if !ok {return nil, 0, .Bad_Request}
		} else if skipped := skip_value(body, &i, 1); skipped != .Ok {
			return nil, 0, skipped
		}
		skip_space(body, &i)
		if i >= len(body) {return nil, 0, .Bad_Request}
		if body[i] == ',' {
			i += 1
			continue
		}
		if body[i] == '}' {
			i += 1
			break
		}
		return nil, 0, .Bad_Request
	}
	skip_space(body, &i)
	if i != len(body) || !found {return nil, 0, .Bad_Request}
	return decode_json_string(raw_query, allocator)
}

// -- document --------------------------------------------------------------

@(private)
Token_Kind :: enum u8 {
	Name,
	Value,
	Punct,
}

@(private)
is_name_start :: proc "contextless" (b: u8) -> bool {
	return b == '_' || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

@(private)
is_name_cont :: proc "contextless" (b: u8) -> bool {
	return is_name_start(b) || (b >= '0' && b <= '9')
}

// Next token or Ok with kind Punct and byte 0 at the end of the text.
@(private)
next_token :: proc "contextless" (q: string, i: ^int) -> (kind: Token_Kind, text: string, g: Gate) {
	for i^ < len(q) {
		b := q[i^]
		if is_space(b) || b == ',' {
			i^ += 1
			continue
		}
		if b == '#' {
			for i^ < len(q) && q[i^] != '\n' {i^ += 1}
			continue
		}
		break
	}
	if i^ >= len(q) {return .Punct, "", .Ok}
	start := i^
	b := q[start]
	switch {
	case b == '@': return .Punct, "", .Unsupported
	case b == '.': return .Punct, "", .Unsupported if len(q) - start >= 3 && q[start:start + 3] == "..." else .Syntax
	case b == '"':
		if len(q) - start >= 3 && q[start:start + 3] == `"""` {return .Value, "", .Unsupported}
		j := start + 1
		for {
			if j >= len(q) || q[j] == '\n' || q[j] == '\r' {return .Value, "", .Syntax}
			if q[j] == '\\' {
				j += 2
				continue
			}
			if q[j] == '"' {break}
			j += 1
		}
		i^ = j + 1
		return .Value, q[start:i^], .Ok
	case is_name_start(b):
		j := start + 1
		for j < len(q) && is_name_cont(q[j]) {j += 1}
		i^ = j
		return .Name, q[start:j], .Ok
	case b == '-' || (b >= '0' && b <= '9'):
		j := start + 1
		for j < len(q) && (is_name_cont(q[j]) || q[j] == '.' || q[j] == '-' || q[j] == '+') {j += 1}
		i^ = j
		return .Value, q[start:j], .Ok
	case b == '!' || b == '$' || b == '(' || b == ')' || b == ':' || b == '=' || b == '[' || b == ']' || b == '{' || b == '}':
		i^ += 1
		return .Punct, q[start:start + 1], .Ok
	}
	return .Punct, "", .Syntax
}

// One operation, one root, plain field selections. Fields repeat nowhere inside one
// selection set. At most `max_fields` field selections overall.
scan_document :: proc "contextless" (q: string, max_fields: int) -> Gate {
	seen: [MAX_LEVELS][MAX_FIELDS]string
	counts: [MAX_LEVELS]int
	total := 0
	level, parens := 0, 0
	closed := false
	i := 0
	for {
		kind, text, g := next_token(q, &i)
		if g != .Ok {return g}
		if len(text) == 0 {break} // end of text
		if closed {return .Syntax}
		switch kind {
		case .Punct:
			switch text[0] {
			case '(':
				if parens > 0 {return .Syntax}
				parens = 1
			case ')':
				if parens == 0 {return .Syntax}
				parens = 0
			case '{':
				if parens > 0 {return .Unsupported}
				if level >= MAX_LEVELS {return .Depth}
				counts[level] = 0
				level += 1
			case '}':
				if parens > 0 || level == 0 {return .Syntax}
				level -= 1
				if level == 0 {closed = true}
			case ':':
				if parens == 0 && level > 0 {return .Unsupported} // alias
			}
		case .Value:
			if parens == 0 && level > 0 {return .Syntax}
		case .Name:
			if text == "fragment" || text == "mutation" || text == "subscription" {return .Unsupported}
			if level > 0 && parens == 0 {
				if total >= max_fields {return .Selections}
				c := counts[level - 1]
				if c >= MAX_FIELDS {return .Selections}
				for k in 0 ..< c {
					if seen[level - 1][k] == text {return .Validation}
				}
				seen[level - 1][c] = text
				counts[level - 1] = c + 1
				total += 1
			}
		}
	}
	if level != 0 || parens != 0 || !closed {return .Syntax}
	return .Ok
}

MAX_FIELDS :: 64

// Admit one request body. The decoded query lives in allocator memory only during
// this call.
admit_body :: proc(body: []byte, max_fields: int, allocator: mem.Allocator) -> Gate {
	query, decoded, g := extract_query(string(body), allocator)
	if g != .Ok {return g}
	defer delete(query, allocator)
	return scan_document(string(query[:decoded]), max_fields)
}
