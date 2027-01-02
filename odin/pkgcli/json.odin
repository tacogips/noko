// Strict JSON for package evidence: valid UTF-8, unique keys, bounded depth.
package pkgcli

import "core:slice"
import "core:strings"
import "core:unicode/utf8"

@(private)
Kind :: enum u8 {
	Null,
	Bool,
	Int,
	Float,
	String,
	Array,
	Object,
}

// Object members are keys[i] with items[i]. s holds string or number text.
// An ordered object keeps its member order when typed order is requested.
@(private)
Value :: struct {
	kind:    Kind,
	b:       bool,
	s:       string,
	keys:    []string,
	items:   []Value,
	ordered: bool,
}

@(private)
MAX_DEPTH :: 128

@(private)
Parser :: struct {
	data: string,
	pos:  int,
}

@(private)
skip_space :: proc(p: ^Parser) {
	for p.pos < len(p.data) {
		switch p.data[p.pos] {
		case ' ', '\t', '\n', '\r': p.pos += 1
		case: return
		}
	}
}

@(private)
eat :: proc(p: ^Parser, c: u8) -> bool {
	skip_space(p)
	if p.pos < len(p.data) && p.data[p.pos] == c {
		p.pos += 1
		return true
	}
	return false
}

@(private)
hex4 :: proc(p: ^Parser) -> (value: rune, ok: bool) {
	if len(p.data) - p.pos < 4 {return 0, false}
	for _ in 0 ..< 4 {
		c := p.data[p.pos]
		p.pos += 1
		d: rune
		switch c {
		case '0' ..= '9': d = rune(c - '0')
		case 'a' ..= 'f': d = rune(c - 'a') + 10
		case 'A' ..= 'F': d = rune(c - 'A') + 10
		case: return 0, false
		}
		value = value * 16 + d
	}
	return value, true
}

@(private)
parse_string :: proc(p: ^Parser) -> (string, bool) {
	if !eat(p, '"') {return "", false}
	b := strings.builder_make()
	for p.pos < len(p.data) {
		c := p.data[p.pos]
		p.pos += 1
		if c == '"' {return strings.to_string(b), true}
		if c < 0x20 {return "", false}
		if c != '\\' {
			if strings.write_byte(&b, c) != 1 {return "", false}
			continue
		}
		if p.pos >= len(p.data) {return "", false}
		e := p.data[p.pos]
		p.pos += 1
		switch e {
		case '"', '\\', '/':
			if strings.write_byte(&b, e) != 1 {return "", false}
		case 'b':
			if strings.write_byte(&b, '\b') != 1 {return "", false}
		case 'f':
			if strings.write_byte(&b, '\f') != 1 {return "", false}
		case 'n':
			if strings.write_byte(&b, '\n') != 1 {return "", false}
		case 'r':
			if strings.write_byte(&b, '\r') != 1 {return "", false}
		case 't':
			if strings.write_byte(&b, '\t') != 1 {return "", false}
		case 'u':
			r, ok := hex4(p)
			if !ok {return "", false}
			if r >= 0xD800 && r <= 0xDBFF {
				if len(p.data) - p.pos < 6 || p.data[p.pos] != '\\' || p.data[p.pos + 1] != 'u' {return "", false}
				p.pos += 2
				low, lok := hex4(p)
				if !lok || low < 0xDC00 || low > 0xDFFF {return "", false}
				r = 0x10000 + (r - 0xD800) * 0x400 + (low - 0xDC00)
			} else if r >= 0xDC00 && r <= 0xDFFF {
				return "", false
			}
			if _, failed := strings.write_rune(&b, r); failed != nil {return "", false}
		case: return "", false
		}
	}
	return "", false
}

@(private)
digits :: proc(p: ^Parser) -> int {
	start := p.pos
	for p.pos < len(p.data) && p.data[p.pos] >= '0' && p.data[p.pos] <= '9' {p.pos += 1}
	return p.pos - start
}

@(private)
parse_number :: proc(p: ^Parser) -> (Value, bool) {
	start := p.pos
	kind := Kind.Int
	if p.pos < len(p.data) && p.data[p.pos] == '-' {p.pos += 1}
	lead := p.pos
	n := digits(p)
	if n == 0 || (n > 1 && p.data[lead] == '0') {return {}, false}
	if p.pos < len(p.data) && p.data[p.pos] == '.' {
		p.pos += 1
		kind = .Float
		if digits(p) == 0 {return {}, false}
	}
	if p.pos < len(p.data) && (p.data[p.pos] == 'e' || p.data[p.pos] == 'E') {
		p.pos += 1
		kind = .Float
		if p.pos < len(p.data) && (p.data[p.pos] == '+' || p.data[p.pos] == '-') {p.pos += 1}
		if digits(p) == 0 {return {}, false}
	}
	return Value{kind = kind, s = p.data[start:p.pos]}, true
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> (v: Value, ok: bool) {
	if depth > MAX_DEPTH {return}
	skip_space(p)
	if p.pos >= len(p.data) {return}
	rest := p.data[p.pos:]
	switch rest[0] {
	case '"':
		s := parse_string(p) or_return
		return Value{kind = .String, s = s}, true
	case '[':
		p.pos += 1
		items := make([dynamic]Value)
		if !eat(p, ']') {
			for {
				item := parse_value(p, depth + 1) or_return
				if _, failed := append(&items, item); failed != nil {return}
				if eat(p, ']') {break}
				if !eat(p, ',') {return}
			}
		}
		return Value{kind = .Array, items = items[:]}, true
	case '{':
		p.pos += 1
		keys := make([dynamic]string)
		items := make([dynamic]Value)
		seen := make(map[string]bool)
		if !eat(p, '}') {
			for {
				skip_space(p)
				key := parse_string(p) or_return
				if key in seen {return}
				seen[key] = true
				if key not_in seen {return} // a lost insert would admit a duplicate
				if !eat(p, ':') {return}
				item := parse_value(p, depth + 1) or_return
				// keys[i] and items[i] stay paired on every return.
				if _, failed := append(&keys, key); failed != nil {return}
				if _, failed := append(&items, item); failed != nil {return}
				if eat(p, '}') {break}
				if !eat(p, ',') {return}
			}
		}
		return Value{kind = .Object, keys = keys[:], items = items[:]}, true
	}
	if strings.has_prefix(rest, "true") {
		p.pos += 4
		return Value{kind = .Bool, b = true}, true
	}
	if strings.has_prefix(rest, "false") {
		p.pos += 5
		return Value{kind = .Bool}, true
	}
	if strings.has_prefix(rest, "null") {
		p.pos += 4
		return Value{kind = .Null}, true
	}
	return parse_number(p)
}

// Results borrow data and live in the current allocator.
@(private)
parse_json :: proc(data: []u8) -> (Value, bool) {
	text := string(data)
	if !utf8.valid_string(text) {return {}, false}
	p := Parser{data = text}
	v, ok := parse_value(&p, 0)
	skip_space(&p)
	if !ok || p.pos != len(text) {return {}, false}
	return v, true
}

@(private)
get :: proc(v: Value, key: string) -> (Value, bool) {
	if v.kind != .Object {return {}, false}
	for k, i in v.keys {
		if k == key {return v.items[i], true}
	}
	return {}, false
}

@(private)
text_of :: proc(v: Value, key: string) -> string {
	x, ok := get(v, key)
	return x.s if ok && x.kind == .String else ""
}

// An object of equally many keys and items, or false without them.
@(private)
object :: proc(keys: []string, items: []Value) -> (Value, bool) #optional_ok {
	k, k_failed := slice.clone(keys)
	i, i_failed := slice.clone(items)
	if k_failed != nil || i_failed != nil || len(k) != len(keys) || len(i) != len(items) {return {}, false}
	return Value{kind = .Object, keys = k, items = i}, true
}

@(private)
str :: proc(s: string) -> Value {
	return Value{kind = .String, s = s}
}

@(private)
write_string :: proc(b: ^strings.Builder, s: string) {
	HEX := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"': strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case '\b': strings.write_string(b, "\\b")
		case '\t': strings.write_string(b, "\\t")
		case '\n': strings.write_string(b, "\\n")
		case '\f': strings.write_string(b, "\\f")
		case '\r': strings.write_string(b, "\\r")
		case:
			if c < 0x20 {
				strings.write_string(b, "\\u00")
				strings.write_byte(b, HEX[c >> 4])
				strings.write_byte(b, HEX[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private)
newline :: proc(b: ^strings.Builder, indent: int) {
	strings.write_byte(b, '\n')
	for _ in 0 ..< indent {strings.write_string(b, "  ")}
}

// Keys sort by UTF-8 bytes at every depth unless typed order is requested for
// an ordered object. Array order is preserved.
@(private)
write_value :: proc(b: ^strings.Builder, v: Value, pretty: bool, indent: int, typed: bool) {
	switch v.kind {
	case .Null: strings.write_string(b, "null")
	case .Bool: strings.write_string(b, "true" if v.b else "false")
	case .Int, .Float: strings.write_string(b, v.s)
	case .String: write_string(b, v.s)
	case .Array:
		strings.write_byte(b, '[')
		for item, i in v.items {
			if i > 0 {strings.write_byte(b, ',')}
			if pretty {newline(b, indent + 1)}
			write_value(b, item, pretty, indent + 1, typed)
		}
		if pretty && len(v.items) > 0 {newline(b, indent)}
		strings.write_byte(b, ']')
	case .Object:
		order, failed := make([]int, len(v.keys))
		if failed != nil {return} // a latched caller refuses the short text
		for i in 0 ..< len(order) {
			order[i] = i
			if typed && v.ordered {continue}
			for j := i; j > 0 && v.keys[order[j]] < v.keys[order[j - 1]]; j -= 1 {
				order[j], order[j - 1] = order[j - 1], order[j]
			}
		}
		strings.write_byte(b, '{')
		for at, i in order {
			if i > 0 {strings.write_byte(b, ',')}
			if pretty {newline(b, indent + 1)}
			write_string(b, v.keys[at])
			strings.write_string(b, ": " if pretty else ":")
			write_value(b, v.items[at], pretty, indent + 1, typed)
		}
		if pretty && len(v.keys) > 0 {newline(b, indent)}
		strings.write_byte(b, '}')
	}
}

@(private)
encode_json :: proc(v: Value, pretty := false, typed := false) -> string {
	b := strings.builder_make()
	write_value(&b, v, pretty, 0, typed)
	return strings.to_string(b)
}
