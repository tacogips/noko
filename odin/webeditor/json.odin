package webeditor

// Strict request decoding and a token locator for workflow documents that the
// plan compiler already accepted.

import "core:unicode/utf8"

@(private)
Cursor :: struct {
	d: []u8,
	i: int,
}

@(private)
space :: proc(c: ^Cursor) {
	for c.i < len(c.d) {
		switch c.d[c.i] {
		case ' ', '\t', '\n', '\r': c.i += 1
		case: return
		}
	}
}

@(private)
eat :: proc(c: ^Cursor, b: u8) -> bool {
	space(c)
	if c.i >= len(c.d) || c.d[c.i] != b {return false}
	c.i += 1
	space(c)
	return true
}

@(private)
hex4 :: proc(c: ^Cursor) -> (value: u32, ok: bool) {
	if len(c.d) - c.i < 4 {return 0, false}
	for _ in 0 ..< 4 {
		b := c.d[c.i]
		switch b {
		case '0' ..= '9': value = value * 16 + u32(b - '0')
		case 'a' ..= 'f': value = value * 16 + u32(b - 'a') + 10
		case 'A' ..= 'F': value = value * 16 + u32(b - 'A') + 10
		case: return 0, false
		}
		c.i += 1
	}
	return value, true
}

// Decode the string at the cursor. n counts all decoded bytes, so n greater
// than len(out) means the value did not fit.
@(private)
read_string :: proc(c: ^Cursor, out: []u8) -> (n: int, ok: bool) {
	push :: proc(out: []u8, n: ^int, b: u8) {
		if n^ < len(out) {out[n^] = b}
		n^ += 1
	}
	if c.i >= len(c.d) || c.d[c.i] != '"' {return}
	c.i += 1
	for c.i < len(c.d) {
		b := c.d[c.i]
		c.i += 1
		if b == '"' {return n, true}
		if b < 0x20 {return}
		if b != '\\' {
			push(out, &n, b)
			continue
		}
		if c.i >= len(c.d) {return}
		e := c.d[c.i]
		c.i += 1
		switch e {
		case '"', '\\', '/': push(out, &n, e)
		case 'b': push(out, &n, 8)
		case 'f': push(out, &n, 12)
		case 'n': push(out, &n, 10)
		case 'r': push(out, &n, 13)
		case 't': push(out, &n, 9)
		case 'u':
			value := hex4(c) or_return
			if value >= 0xDC00 && value <= 0xDFFF {return}
			if value >= 0xD800 && value <= 0xDBFF {
				if len(c.d) - c.i < 2 || c.d[c.i] != '\\' || c.d[c.i + 1] != 'u' {return}
				c.i += 2
				low := hex4(c) or_return
				if low < 0xDC00 || low > 0xDFFF {return}
				value = 0x10000 + ((value - 0xD800) << 10) + (low - 0xDC00)
			}
			bytes, width := utf8.encode_rune(rune(value))
			for k in 0 ..< width {push(out, &n, bytes[k])}
		case: return
		}
	}
	return
}

Field :: enum u8 {
	Source_Id,
	View,
	Expected_Revision,
	Node_Id,
	Expected_Asset,
	Choice,
	Restore,
}
Fields :: bit_set[Field]

Request :: struct {
	present:                        Fields,
	source, view, revision, node:   Small,
	asset:                          Small,
	choice:                         int,
}

@(private)
field_of :: proc(key: string) -> (Field, bool) {
	switch key {
	case "sourceId": return .Source_Id, true
	case "view": return .View, true
	case "expectedRevision": return .Expected_Revision, true
	case "nodeId": return .Node_Id, true
	case "expectedAssetRevision": return .Expected_Asset, true
	case "choice": return .Choice, true
	case "restore": return .Restore, true
	}
	return {}, false
}

// One flat UTF-8 object. Duplicate decoded keys, members outside allowed,
// nulls, nesting, wrong types and trailing values are refused.
decode_request :: proc(body: []u8, allowed, required: Fields) -> (request: Request, ok: bool) {
	if !utf8.valid_string(string(body)) {return}
	c := Cursor{d = body}
	eat(&c, '{') or_return
	for !eat(&c, '}') {
		if request.present != {} {eat(&c, ',') or_return}
		key: [32]u8
		n := read_string(&c, key[:]) or_return
		if n > len(key) {return}
		field := field_of(string(key[:n])) or_return
		if field not_in allowed || field in request.present {return}
		eat(&c, ':') or_return
		target: ^Small
		switch field {
		case .Source_Id: target = &request.source
		case .View: target = &request.view
		case .Expected_Revision: target = &request.revision
		case .Node_Id: target = &request.node
		case .Expected_Asset: target = &request.asset
		case .Choice:
			if c.i >= len(c.d) || (c.d[c.i] != '0' && c.d[c.i] != '1') {return}
			request.choice = int(c.d[c.i] - '0')
			c.i += 1
		case .Restore:
			if len(c.d) - c.i < 4 || string(c.d[c.i:c.i + 4]) != "true" {return}
			c.i += 4
		}
		if target != nil {
			length := read_string(&c, target.buf[:]) or_return
			if length == 0 || length > ID_MAX {return}
			target.n = length
		}
		request.present += {field}
	}
	space(&c)
	if c.i != len(c.d) || request.present & required != required {return}
	return request, true
}

// Skip one value of an accepted document.
@(private)
skip :: proc(c: ^Cursor) {
	space(c)
	depth := 0
	for c.i < len(c.d) {
		switch c.d[c.i] {
		case '"':
			_, _ = read_string(c, nil)
		case '{', '[':
			depth += 1
			c.i += 1
		case '}', ']':
			if depth == 0 {return}
			depth -= 1
			c.i += 1
		case ',', ' ', '\t', '\n', '\r':
			if depth == 0 {return}
			c.i += 1
		case:
			c.i += 1
		}
		if depth == 0 && c.i > 0 {
			switch c.d[c.i - 1] {
			case '"', '}', ']': return
			}
		}
	}
}

@(private)
member :: proc(d: []u8, at: int, name: string) -> (int, bool) {
	c := Cursor{d = d, i = at}
	if !eat(&c, '{') {return 0, false}
	for c.i < len(c.d) && c.d[c.i] != '}' {
		key: [64]u8
		n, ok := read_string(&c, key[:])
		if !ok || !eat(&c, ':') {return 0, false}
		if n <= len(key) && string(key[:n]) == name {return c.i, true}
		skip(&c)
		_ = eat(&c, ',')
	}
	return 0, false
}

@(private)
string_is :: proc(d: []u8, at: int, want: string) -> bool {
	c := Cursor{d = d, i = at}
	buf: [128]u8
	n, ok := read_string(&c, buf[:])
	return ok && n <= len(buf) && string(buf[:n]) == want
}

// The element of the root array `list` whose string member key equals value
// and, when needs is set, that also has target.equals.
@(private)
element :: proc(d: []u8, list, key, value: string, needs_equals: bool) -> (int, bool) {
	root := Cursor{d = d}
	space(&root)
	at, found := member(d, root.i, list)
	if !found {return 0, false}
	c := Cursor{d = d, i = at}
	if !eat(&c, '[') {return 0, false}
	for c.i < len(c.d) && c.d[c.i] != ']' {
		start := c.i
		id_at, has := member(d, start, key)
		if has && string_is(d, id_at, value) {
			if !needs_equals {return start, true}
			if target, ok := member(d, start, "target"); ok {
				if _, equals := member(d, target, "equals"); equals {return start, true}
			}
		}
		skip(&c)
		_ = eat(&c, ',')
	}
	return 0, false
}

@(private)
value_end :: proc(d: []u8, at: int) -> int {
	c := Cursor{d = d, i = at}
	skip(&c)
	return c.i
}

Span :: struct {
	lo, hi: int,
}

// The root "id" string of an accepted document.
root_id_is :: proc(d: []u8, want: string) -> bool {
	c := Cursor{d = d}
	space(&c)
	at, ok := member(d, c.i, "id")
	return ok && string_is(d, at, want)
}

// The node object and its "text" token.
node_span :: proc(d: []u8, node: string) -> (object, token: Span, ok: bool) {
	start := element(d, "nodes", "id", node, false) or_return
	at := member(d, start, "text") or_return
	return {start, value_end(d, start)}, {at, value_end(d, at)}, true
}

// The "equals" token of the branch leaving step.
equals_span :: proc(d: []u8, step: string) -> (token: Span, ok: bool) {
	start := element(d, "transitions", "fromStepId", step, true) or_return
	target := member(d, start, "target") or_return
	at := member(d, target, "equals") or_return
	return {at, value_end(d, at)}, true
}
