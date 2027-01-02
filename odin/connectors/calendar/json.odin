// Strict JSON that keeps the spelling of numbers, sorts the members of every
// object by key bytes and refuses duplicate keys, so that no body or answer
// loses a member silently. The writer also hides the access token.
package connector_calendar

import "core:mem"
import "core:slice"
import "core:unicode/utf8"

MAX_DEPTH :: 128

@(private)
REDACTED :: "[REDACTED]"

Json_Kind :: enum u8 {
	Null,
	Bool,
	Number,
	String,
	Object,
	Array,
}

// text is the literal for Null, Bool and Number, and the decoded value for
// String. members of an array have an empty key.
Value :: struct {
	kind:    Json_Kind,
	text:    string,
	members: [dynamic]Member,
}

Member :: struct {
	key:   string,
	value: Value,
}

Json_Error :: enum u8 {
	None,
	Syntax,
	Memory,
	Limit, // more members than the caller allows
}

// The members and elements that one answer of Google may hold, in all its
// containers together. A tree takes at most 4 * size_of(Member) bytes for each.
@(private)
MAX_RESPONSE_MEMBERS :: 262_144

Write_Error :: enum u8 {
	None,
	Memory,
	Unsafe, // the finished text would show the token
}

@(private)
Parser :: struct {
	text:      string,
	at:        int,
	members:   int, // how many more may be added
	allocator: mem.Allocator,
}

// lifetime: strings without an escape and numbers borrow from data; the rest
// lives in allocator, which must be an arena. Both outlive the value.
// max_members bounds the tree of an answer; arguments are bounded by argv.
json_parse :: proc(data: []u8, allocator: mem.Allocator, max_members := max(int)) -> (Value, Json_Error) {
	p := Parser{text = string(data), members = max_members, allocator = allocator}
	if !utf8.valid_string(p.text) {return {}, .Syntax}
	skip_space(&p)
	v, e := parse_value(&p, 0)
	if e != .None {return {}, e}
	skip_space(&p)
	if p.at != len(p.text) {return {}, .Syntax}
	return v, .None
}

@(private)
skip_space :: proc(p: ^Parser) {
	for p.at < len(p.text) {
		switch p.text[p.at] {
		case ' ', '\t', '\n', '\r':
			p.at += 1
		case:
			return
		}
	}
}

@(private)
peek :: proc(p: ^Parser) -> u8 {
	return p.at < len(p.text) ? p.text[p.at] : 0
}

@(private)
take :: proc(p: ^Parser, c: u8) -> bool {
	if peek(p) != c {return false}
	p.at += 1
	return true
}

// depth counts the containers around this value.
@(private)
parse_value :: proc(p: ^Parser, depth: int) -> (Value, Json_Error) {
	switch peek(p) {
	case '{':
		return parse_container(p, depth, .Object, '}')
	case '[':
		return parse_container(p, depth, .Array, ']')
	case '"':
		s, e := parse_string(p)
		if e != .None {return {}, e}
		return {kind = .String, text = s}, .None
	case 't':
		return parse_word(p, "true", .Bool)
	case 'f':
		return parse_word(p, "false", .Bool)
	case 'n':
		return parse_word(p, "null", .Null)
	}
	return parse_number(p)
}

@(private)
parse_word :: proc(p: ^Parser, word: string, kind: Json_Kind) -> (Value, Json_Error) {
	if len(p.text) - p.at < len(word) || p.text[p.at:p.at + len(word)] != word {return {}, .Syntax}
	p.at += len(word)
	return {kind = kind, text = word}, .None
}

@(private)
digits :: proc(p: ^Parser) -> int {
	start := p.at
	for p.at < len(p.text) && p.text[p.at] >= '0' && p.text[p.at] <= '9' {p.at += 1}
	return p.at - start
}

@(private)
parse_number :: proc(p: ^Parser) -> (Value, Json_Error) {
	start := p.at
	take(p, '-')
	if !take(p, '0') && digits(p) == 0 {return {}, .Syntax}
	if take(p, '.') && digits(p) == 0 {return {}, .Syntax}
	if take(p, 'e') || take(p, 'E') {
		if !take(p, '+') {take(p, '-')}
		if digits(p) == 0 {return {}, .Syntax}
	}
	return {kind = .Number, text = p.text[start:p.at]}, .None
}

@(private)
parse_container :: proc(p: ^Parser, depth: int, kind: Json_Kind, close: u8) -> (Value, Json_Error) {
	if depth >= MAX_DEPTH {return {}, .Syntax}
	p.at += 1
	v := Value{kind = kind, members = make([dynamic]Member, p.allocator)}
	skip_space(p)
	if take(p, close) {return v, .None}
	for {
		// Refused before anything is allocated for it.
		if p.members <= 0 {return {}, .Limit}
		p.members -= 1
		m: Member
		if kind == .Object {
			if peek(p) != '"' {return {}, .Syntax}
			key, e := parse_string(p)
			if e != .None {return {}, e}
			m.key = key
			skip_space(p)
			if !take(p, ':') {return {}, .Syntax}
			skip_space(p)
		}
		child, e := parse_value(p, depth + 1)
		if e != .None {return {}, e}
		m.value = child
		// Doubling from one, so that many small containers stay small.
		if len(v.members) == cap(v.members) && reserve(&v.members, max(1, 2 * cap(v.members))) != nil {return {}, .Memory}
		n, merr := append(&v.members, m)
		if merr != nil || n != 1 {return {}, .Memory}
		skip_space(p)
		if take(p, close) {break}
		if !take(p, ',') {return {}, .Syntax}
		skip_space(p)
	}
	if kind == .Object {
		slice.sort_by(v.members[:], proc(a, b: Member) -> bool {return a.key < b.key})
		for i in 1 ..< len(v.members) {
			if v.members[i - 1].key == v.members[i].key {return {}, .Syntax}
		}
	}
	return v, .None
}

@(private)
hex_digit :: proc "contextless" (c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

// The four digits of a \u escape.
@(private)
parse_unit :: proc(p: ^Parser) -> (rune, bool) {
	if len(p.text) - p.at < 4 {return 0, false}
	r: rune
	for _ in 0 ..< 4 {
		d, ok := hex_digit(p.text[p.at])
		if !ok {return 0, false}
		r = r * 16 + rune(d)
		p.at += 1
	}
	return r, true
}

@(private)
put :: proc(out: ^[dynamic]u8, s: string) -> bool {
	n, e := append(out, s)
	return e == nil && n == len(s)
}

// p is at the opening quote.
@(private)
parse_string :: proc(p: ^Parser) -> (string, Json_Error) {
	p.at += 1
	start := p.at
	for p.at < len(p.text) {
		c := p.text[p.at]
		if c == '"' {
			p.at += 1
			return p.text[start:p.at - 1], .None
		}
		if c < 0x20 {return "", .Syntax}
		if c == '\\' {break}
		p.at += 1
	}
	out := make([dynamic]u8, p.allocator)
	if !put(&out, p.text[start:p.at]) {return "", .Memory}
	for p.at < len(p.text) {
		c := p.text[p.at]
		if c == '"' {
			p.at += 1
			return string(out[:]), .None
		}
		if c < 0x20 {return "", .Syntax}
		if c != '\\' {
			from := p.at
			for p.at < len(p.text) && p.text[p.at] >= 0x20 && p.text[p.at] != '"' && p.text[p.at] != '\\' {p.at += 1}
			if !put(&out, p.text[from:p.at]) {return "", .Memory}
			continue
		}
		p.at += 1
		escape := peek(p)
		p.at += 1
		decoded: string
		switch escape {
		case '"':  decoded = "\""
		case '\\': decoded = "\\"
		case '/':  decoded = "/"
		case 'b':  decoded = "\b"
		case 'f':  decoded = "\f"
		case 'n':  decoded = "\n"
		case 'r':  decoded = "\r"
		case 't':  decoded = "\t"
		case 'u':
			r, ok := parse_unit(p)
			if !ok || (r >= 0xdc00 && r <= 0xdfff) {return "", .Syntax}
			if r >= 0xd800 && r <= 0xdbff {
				if !take(p, '\\') || !take(p, 'u') {return "", .Syntax}
				low, lok := parse_unit(p)
				if !lok || low < 0xdc00 || low > 0xdfff {return "", .Syntax}
				r = 0x10000 + (r - 0xd800) << 10 + (low - 0xdc00)
			}
			bytes, n := utf8.encode_rune(r)
			if !put(&out, string(bytes[:n])) {return "", .Memory}
			continue
		case:
			return "", .Syntax
		}
		if !put(&out, decoded) {return "", .Memory}
	}
	return "", .Syntax
}

// The member of an object. lifetime: points into v and ends when v's members
// are changed.
json_get :: proc(v: ^Value, key: string) -> (^Value, bool) {
	if v == nil || v.kind != .Object {return nil, false}
	for &m in v.members {
		if m.key == key {return &m.value, true}
	}
	return nil, false
}

// The member of an object when it is a string.
json_string :: proc(v: ^Value, key: string) -> (string, bool) {
	m, ok := json_get(v, key)
	if !ok || m.kind != .String {return "", false}
	return m.text, true
}

// Sets a string member and keeps the key order. v is an object made by
// json_parse; key and text outlive it.
json_set_text :: proc(v: ^Value, key, text: string) -> bool {
	at := len(v.members)
	for &m, i in v.members {
		if m.key == key {
			m.value = {kind = .String, text = text}
			return true
		}
		if m.key > key {
			at = i
			break
		}
	}
	ok, e := inject_at(&v.members, at, Member{key = key, value = {kind = .String, text = text}})
	return ok && e == nil
}

// A JSON string as serde_json writes it, with every occurrence of the token
// replaced. A nil hide replaces nothing.
@(private)
write_text :: proc(out: ^[dynamic]u8, s: string, hide: ^Matcher) -> bool {
	HEX := "0123456789abcdef"
	if !put(out, "\"") {return false}
	start, end: int
	found: bool
	if hide != nil {start, end, found = matcher_find(hide, s, 0)}
	from, i := 0, 0
	for i < len(s) {
		c := s[i]
		hidden := found && i == start
		if !hidden && c >= 0x20 && c != '"' && c != '\\' {
			i += 1
			continue
		}
		if !put(out, s[from:i]) {return false}
		if hidden {
			if !put(out, REDACTED) {return false}
			i = end
			from = i
			start, end, found = matcher_find(hide, s, i)
			continue
		}
		escape: string
		buffer := [6]u8{'\\', 'u', '0', '0', HEX[c >> 4], HEX[c & 15]}
		switch c {
		case '"':  escape = `\"`
		case '\\': escape = `\\`
		case '\b': escape = `\b`
		case '\t': escape = `\t`
		case '\n': escape = `\n`
		case '\f': escape = `\f`
		case '\r': escape = `\r`
		case:      escape = string(buffer[:])
		}
		if !put(out, escape) {return false}
		i += 1
		from = i
	}
	return put(out, s[from:]) && put(out, "\"")
}

// Compact, in the order of the members. A nil hide hides nothing.
@(private)
json_write :: proc(out: ^[dynamic]u8, v: Value, hide: ^Matcher) -> Write_Error {
	switch v.kind {
	case .Null, .Bool, .Number:
		return put(out, v.text) ? .None : .Memory
	case .String:
		return write_text(out, v.text, hide) ? .None : .Memory
	case .Object, .Array:
	}
	object := v.kind == .Object
	if !put(out, object ? "{" : "[") {return .Memory}
	for m, i in v.members {
		if i > 0 && !put(out, ",") {return .Memory}
		if object {
			// A key is never rewritten: a token in it refuses the whole text.
			if hide != nil && matcher_holds(hide, m.key) {return .Unsafe}
			if !write_text(out, m.key, nil) || !put(out, ":") {return .Memory}
		}
		if e := json_write(out, m.value, hide); e != .None {return e}
	}
	return put(out, object ? "}" : "]") ? .None : .Memory
}

// One finished line for the user. It is searched once more for the token, and
// out is cleared on every failure. allocator holds the search tables until the
// return.
json_line :: proc(out: ^[dynamic]u8, v: Value, token: string, allocator := context.temp_allocator) -> Write_Error {
	token := token
	when MUTANT == "token_shown" {
		token = ""
	}
	hide: Matcher
	if !matcher_init(&hide, token, allocator) {
		clear(out)
		return .Memory
	}
	defer matcher_destroy(&hide)
	start := len(out)
	e := json_write(out, v, &hide)
	if e == .None && !put(out, "\n") {e = .Memory}
	if e == .None && matcher_holds(&hide, string(out[start:])) {e = .Unsafe}
	if e != .None {clear(out)}
	return e
}
