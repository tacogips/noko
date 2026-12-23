package workflowdescription

import "core:mem"
import "core:unicode/utf8"

// A small strict JSON tree with a canonical encoder. Object keys are decoded
// and unique. Numbers keep their authored spelling.

@(private)
MAX_DEPTH :: 64
@(private)
MAX_DOCUMENT :: 1024 * 1024
@(private)
MAX_OUTPUT :: 16 * 1024 * 1024

@(private)
Kind :: enum u8 {Null, True, False, Number, String, Array, Object}

// text borrows the source or the document pool. keys parallels items.
@(private)
Value :: struct {
	kind: Kind,
	text: string,
	keys: [dynamic]string,
	items: [dynamic]Value,
}

@(private)
Json_Error :: enum u8 {None, Invalid, Out_Of_Memory}

// A document owns its pool and tree. Shallow copies of values borrow both.
@(private)
Document :: struct {
	root: Value,
	pool: []u8,
	allocator: mem.Allocator,
}

@(private)
Parser :: struct {
	source: string,
	at, used, depth: int,
	pool: []u8,
	allocator: mem.Allocator,
}

@(private)
new_value :: proc(kind: Kind, a: mem.Allocator) -> (v: Value) {
	v.kind = kind
	v.keys.allocator = a
	v.items.allocator = a
	return
}

// Release only this value's own arrays.
@(private)
release_arrays :: proc(v: ^Value) {
	delete(v.keys)
	delete(v.items)
	v^ = {}
}

@(private)
destroy_value :: proc(v: ^Value) {
	for &child in v.items {destroy_value(&child)}
	release_arrays(v)
}

@(private)
destroy_document :: proc(doc: ^Document) {
	destroy_value(&doc.root)
	if doc.pool != nil {delete(doc.pool, doc.allocator)}
	doc^ = {}
}

@(private)
parse_document :: proc(source: string, a: mem.Allocator) -> (doc: Document, err: Json_Error) {
	if len(source) > MAX_DOCUMENT || !utf8.valid_string(source) {return {}, .Invalid}
	pool, pool_error := make([]u8, max(len(source), 1), a)
	if pool_error != nil {return {}, .Out_Of_Memory}
	doc.pool, doc.allocator = pool, a
	p := Parser{source = source, pool = pool, allocator = a}
	doc.root, err = parse_value(&p)
	if err == .None {
		skip_space(&p)
		if p.at != len(source) {err = .Invalid}
	}
	if err != .None {destroy_document(&doc)}
	return
}

@(private)
skip_space :: proc(p: ^Parser) {
	for p.at < len(p.source) {
		switch p.source[p.at] {
		case ' ', '\t', '\r', '\n': p.at += 1
		case: return
		}
	}
}

@(private)
peek :: proc(p: ^Parser) -> u8 {
	return p.source[p.at] if p.at < len(p.source) else 0
}

@(private)
parse_value :: proc(p: ^Parser) -> (v: Value, err: Json_Error) {
	skip_space(p)
	switch peek(p) {
	case '{', '[':
		if p.depth == MAX_DEPTH {return {}, .Invalid}
		object := peek(p) == '{'
		p.at += 1
		p.depth += 1
		v = new_value(.Object if object else .Array, p.allocator)
		err = parse_members(p, &v)
		p.depth -= 1
		if err != .None {destroy_value(&v)}
		return
	case '"':
		v.kind = .String
		v.text, err = parse_string(p)
		return
	case 't': return parse_word(p, "true", .True)
	case 'f': return parse_word(p, "false", .False)
	case 'n': return parse_word(p, "null", .Null)
	}
	return parse_number(p)
}

@(private)
parse_word :: proc(p: ^Parser, word: string, kind: Kind) -> (Value, Json_Error) {
	if len(p.source) - p.at < len(word) || p.source[p.at:p.at + len(word)] != word {return {}, .Invalid}
	p.at += len(word)
	return {kind = kind, text = word}, .None
}

@(private)
digits :: proc(p: ^Parser) -> int {
	start := p.at
	for c := peek(p); c >= '0' && c <= '9'; c = peek(p) {p.at += 1}
	return p.at - start
}

@(private)
parse_number :: proc(p: ^Parser) -> (Value, Json_Error) {
	start := p.at
	if peek(p) == '-' {p.at += 1}
	if peek(p) == '0' {
		p.at += 1
	} else if digits(p) == 0 {
		return {}, .Invalid
	}
	if peek(p) == '.' {
		p.at += 1
		if digits(p) == 0 {return {}, .Invalid}
	}
	if peek(p) == 'e' || peek(p) == 'E' {
		p.at += 1
		if peek(p) == '+' || peek(p) == '-' {p.at += 1}
		if digits(p) == 0 {return {}, .Invalid}
	}
	return {kind = .Number, text = p.source[start:p.at]}, .None
}

@(private)
parse_members :: proc(p: ^Parser, v: ^Value) -> Json_Error {
	closing: u8 = '}' if v.kind == .Object else ']'
	skip_space(p)
	if peek(p) == closing {
		p.at += 1
		return .None
	}
	for {
		key: string
		if v.kind == .Object {
			skip_space(p)
			if peek(p) != '"' {return .Invalid}
			key = parse_string(p) or_return
			for other in v.keys {
				if other == key {return .Invalid}
			}
			skip_space(p)
			if peek(p) != ':' {return .Invalid}
			p.at += 1
		}
		child := parse_value(p) or_return
		if _, e := append(&v.items, child); e != nil {
			destroy_value(&child)
			return .Out_Of_Memory
		}
		if v.kind == .Object {
			if _, e := append(&v.keys, key); e != nil {return .Out_Of_Memory}
		}
		skip_space(p)
		if peek(p) == closing {
			p.at += 1
			return .None
		}
		if peek(p) != ',' {return .Invalid}
		p.at += 1
	}
}

@(private)
parse_hex :: proc(p: ^Parser) -> (value: rune, ok: bool) {
	for _ in 0 ..< 4 {
		c := peek(p)
		digit: rune
		switch c {
		case '0' ..= '9': digit = rune(c - '0')
		case 'a' ..= 'f': digit = rune(c - 'a') + 10
		case 'A' ..= 'F': digit = rune(c - 'A') + 10
		case: return 0, false
		}
		value = value * 16 + digit
		p.at += 1
	}
	return value, true
}

@(private)
pool_push :: proc(p: ^Parser, b: u8) {
	p.pool[p.used] = b
	p.used += 1
}

// Decoded text is never longer than its spelling, so the pool cannot overflow.
@(private)
parse_string :: proc(p: ^Parser) -> (string, Json_Error) {
	p.at += 1
	start := p.used
	for p.at < len(p.source) {
		c := p.source[p.at]
		p.at += 1
		if c == '"' {return string(p.pool[start:p.used]), .None}
		if c < 0x20 {return "", .Invalid}
		if c != '\\' {
			pool_push(p, c)
			continue
		}
		escape := peek(p)
		p.at += 1
		switch escape {
		case '"', '\\', '/': pool_push(p, escape)
		case 'b': pool_push(p, 8)
		case 'f': pool_push(p, 12)
		case 'n': pool_push(p, 10)
		case 'r': pool_push(p, 13)
		case 't': pool_push(p, 9)
		case 'u':
			r, ok := parse_hex(p)
			if !ok || (r >= 0xdc00 && r <= 0xdfff) {return "", .Invalid}
			if r >= 0xd800 && r <= 0xdbff {
				if peek(p) != '\\' {return "", .Invalid}
				p.at += 1
				if peek(p) != 'u' {return "", .Invalid}
				p.at += 1
				low, low_ok := parse_hex(p)
				if !low_ok || low < 0xdc00 || low > 0xdfff {return "", .Invalid}
				r = 0x10000 + ((r - 0xd800) << 10) + (low - 0xdc00)
			}
			bytes, n := utf8.encode_rune(r)
			for i in 0 ..< n {pool_push(p, bytes[i])}
		case:
			return "", .Invalid
		}
	}
	return "", .Invalid
}

// The index of a key, or -1.
@(private)
member_index :: proc(v: Value, key: string) -> int {
	for other, i in v.keys {
		if other == key {return i}
	}
	return -1
}

// Visit unique keys in byte order without allocating. n counts earlier visits.
@(private)
sorted_index :: proc(v: Value, previous: string, n: int) -> int {
	best := -1
	for key, i in v.keys {
		if (n == 0 || key > previous) && (best < 0 || key < v.keys[best]) {best = i}
	}
	return best
}

@(private)
Writer :: struct {
	bytes: [dynamic]u8,
	out_of_memory, too_large: bool,
}

@(private)
put :: proc(w: ^Writer, text: string) {
	if w.out_of_memory || w.too_large || len(text) == 0 {return}
	if len(text) > MAX_OUTPUT - len(w.bytes) {
		w.too_large = true
		return
	}
	if _, e := append(&w.bytes, text); e != nil {w.out_of_memory = true}
}

@(private)
put_string :: proc(w: ^Writer, text: string) {
	hex := "0123456789abcdef"
	put(w, `"`)
	start := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c >= 0x20 && c != '"' && c != '\\' {continue}
		put(w, text[start:i])
		start = i + 1
		switch c {
		case '"': put(w, `\"`)
		case '\\': put(w, `\\`)
		case 8: put(w, `\b`)
		case 9: put(w, `\t`)
		case 10: put(w, `\n`)
		case 12: put(w, `\f`)
		case 13: put(w, `\r`)
		case:
			code := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}
			put(w, string(code[:]))
		}
	}
	put(w, text[start:])
	put(w, `"`)
}

@(private)
put_break :: proc(w: ^Writer, pretty: bool, depth: int) {
	if !pretty {return}
	put(w, "\n")
	for _ in 0 ..< depth {put(w, "  ")}
}

@(private)
encode :: proc(w: ^Writer, v: Value, pretty: bool, depth: int) {
	switch v.kind {
	case .Null: put(w, "null")
	case .True: put(w, "true")
	case .False: put(w, "false")
	case .Number: put(w, v.text)
	case .String: put_string(w, v.text)
	case .Array, .Object:
		object := v.kind == .Object
		put(w, "{" if object else "[")
		previous := ""
		for n in 0 ..< len(v.items) {
			i := n
			if object {
				i = sorted_index(v, previous, n)
				previous = v.keys[i]
			}
			if n > 0 {put(w, ",")}
			put_break(w, pretty, depth + 1)
			if object {
				put_string(w, v.keys[i])
				put(w, ": " if pretty else ":")
			}
			encode(w, v.items[i], pretty, depth + 1)
		}
		if len(v.items) > 0 {put_break(w, pretty, depth)}
		put(w, "}" if object else "]")
	}
}
