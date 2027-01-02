// Strict bounded JSON for local declarations. Duplicate keys, trailing bytes,
// invalid UTF-8 and nesting beyond MAX_DEPTH are refused.
package nodecataloglocal

import "core:strings"
import "core:unicode/utf8"

MAX_DEPTH :: 64

@(private)
Kind :: enum u8 {Null, Bool, Number, String, Array, Object}

// Object members are keys[i] with items[i]. Everything lives in one arena.
@(private)
Value :: struct {
	kind:    Kind,
	boolean: bool,
	text:    string,
	keys:    []string,
	items:   []Value,
}

@(private)
Parse_Error :: enum u8 {None, Invalid, Limit}

@(private)
Parser :: struct {
	data: string,
	at:   int,
	err:  Parse_Error,
}

// The result borrows `data`. The caller passes an arena as the allocator.
@(private)
parse_json :: proc(data: string, allocator := context.allocator) -> (value: Value, err: Parse_Error) {
	context.allocator = allocator
	if !utf8.valid_string(data) {
		return {}, .Invalid
	}
	p := Parser{data = data}
	value = parse_value(&p, 0)
	skip_space(&p)
	if p.err == .None && p.at != len(p.data) {
		p.err = .Invalid
	}
	return value, p.err
}

@(private)
member :: proc(v: Value, key: string) -> (Value, bool) {
	if v.kind == .Object {
		for name, i in v.keys {
			if name == key {
				return v.items[i], true
			}
		}
	}
	return {}, false
}

@(private)
skip_space :: proc(p: ^Parser) {
	for p.at < len(p.data) {
		switch p.data[p.at] {
		case ' ', '\t', '\n', '\r': p.at += 1
		case: return
		}
	}
}

@(private)
take :: proc(p: ^Parser, c: u8) -> bool {
	skip_space(p)
	if p.at < len(p.data) && p.data[p.at] == c {
		p.at += 1
		return true
	}
	return false
}

@(private)
refuse :: proc(p: ^Parser, err := Parse_Error.Invalid) -> Value {
	if p.err == .None {
		p.err = err
	}
	return {}
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> Value {
	skip_space(p)
	if p.err != .None || p.at >= len(p.data) {
		return refuse(p)
	}
	switch p.data[p.at] {
	case '{', '[':
		if depth >= MAX_DEPTH {
			return refuse(p, .Limit)
		}
		object := p.data[p.at] == '{'
		close: u8 = object ? '}' : ']'
		p.at += 1
		keys := make([dynamic]string)
		items := make([dynamic]Value)
		seen := make(map[string]bool)
		if !take(p, close) {
			for {
				if object {
					skip_space(p)
					key, ok := parse_string(p)
					if !ok || key in seen || !take(p, ':') {
						return refuse(p)
					}
					seen[key] = true
					append(&keys, key)
				}
				append(&items, parse_value(p, depth + 1))
				if p.err != .None {
					return {}
				}
				if take(p, close) {
					break
				}
				if !take(p, ',') {
					return refuse(p)
				}
			}
		}
		return Value{kind = object ? .Object : .Array, keys = keys[:], items = items[:]}
	case '"':
		text, ok := parse_string(p)
		if !ok {
			return refuse(p)
		}
		return Value{kind = .String, text = text}
	case 't':
		return parse_word(p, "true", Value{kind = .Bool, boolean = true})
	case 'f':
		return parse_word(p, "false", Value{kind = .Bool})
	case 'n':
		return parse_word(p, "null", Value{})
	}
	return parse_number(p)
}

@(private)
parse_word :: proc(p: ^Parser, word: string, value: Value) -> Value {
	if !strings.has_prefix(p.data[p.at:], word) {
		return refuse(p)
	}
	p.at += len(word)
	return value
}

@(private)
digits :: proc(p: ^Parser) -> bool {
	start := p.at
	for p.at < len(p.data) && p.data[p.at] >= '0' && p.data[p.at] <= '9' {
		p.at += 1
	}
	return p.at > start
}

@(private)
peek_is :: proc(p: ^Parser, c: u8) -> bool {
	return p.at < len(p.data) && p.data[p.at] == c
}

@(private)
parse_number :: proc(p: ^Parser) -> Value {
	if peek_is(p, '-') {
		p.at += 1
	}
	if peek_is(p, '0') {
		p.at += 1
	} else if !digits(p) {
		return refuse(p)
	}
	if peek_is(p, '.') {
		p.at += 1
		if !digits(p) {
			return refuse(p)
		}
	}
	if peek_is(p, 'e') || peek_is(p, 'E') {
		p.at += 1
		if peek_is(p, '+') || peek_is(p, '-') {
			p.at += 1
		}
		if !digits(p) {
			return refuse(p)
		}
	}
	return Value{kind = .Number}
}

@(private)
hex4 :: proc(p: ^Parser) -> (value: rune, ok: bool) {
	if len(p.data) - p.at < 4 {
		return 0, false
	}
	for _ in 0 ..< 4 {
		c := p.data[p.at]
		p.at += 1
		switch c {
		case '0' ..= '9': value = value * 16 + rune(c - '0')
		case 'a' ..= 'f': value = value * 16 + rune(c - 'a') + 10
		case 'A' ..= 'F': value = value * 16 + rune(c - 'A') + 10
		case: return 0, false
		}
	}
	return value, true
}

@(private)
parse_string :: proc(p: ^Parser) -> (text: string, ok: bool) {
	if !peek_is(p, '"') {
		return "", false
	}
	p.at += 1
	b := strings.builder_make()
	for p.at < len(p.data) {
		c := p.data[p.at]
		p.at += 1
		if c == '"' {
			return strings.to_string(b), true
		}
		if c < 0x20 {
			return "", false
		}
		if c != '\\' {
			strings.write_byte(&b, c)
			continue
		}
		if p.at >= len(p.data) {
			return "", false
		}
		e := p.data[p.at]
		p.at += 1
		switch e {
		case '"', '\\', '/': strings.write_byte(&b, e)
		case 'b': strings.write_byte(&b, 8)
		case 'f': strings.write_byte(&b, 12)
		case 'n': strings.write_byte(&b, 10)
		case 'r': strings.write_byte(&b, 13)
		case 't': strings.write_byte(&b, 9)
		case 'u':
			r := hex4(p) or_return
			if r >= 0xdc00 && r <= 0xdfff {
				return "", false
			}
			if r >= 0xd800 && r <= 0xdbff {
				if !strings.has_prefix(p.data[p.at:], "\\u") {
					return "", false
				}
				p.at += 2
				low := hex4(p) or_return
				if low < 0xdc00 || low > 0xdfff {
					return "", false
				}
				r = 0x10000 + (r - 0xd800) * 0x400 + (low - 0xdc00)
			}
			strings.write_rune(&b, r)
		case:
			return "", false
		}
	}
	return "", false
}
