// Package strictjson is the one strict JSON tree reader of the auth packages.
// Duplicate keys, invalid UTF-8, trailing bytes and deep nesting are refused.
// All memory comes from the caller allocator, which should be an arena.
package strictjson

import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

MAX_DEPTH :: 32
MAX_MEMBERS :: 4096

Kind :: enum u8 {
	Null,
	Bool,
	Number,
	String,
	Array,
	Object,
}

Node :: struct {
	kind:  Kind,
	flag:  bool,
	text:  string, // decoded string or number spelling
	keys:  []string,
	items: []Node,
}

@(private)
Parser :: struct {
	data:      string,
	at:        int,
	allocator: mem.Allocator,
}

@(private)
skip_space :: proc(p: ^Parser) {
	for p.at < len(p.data) {
		switch p.data[p.at] {
		case ' ', '\t', '\r', '\n':
			p.at += 1
		case:
			return
		}
	}
}

@(private)
eat :: proc(p: ^Parser, c: u8) -> bool {
	skip_space(p)
	if p.at >= len(p.data) || p.data[p.at] != c {return false}
	p.at += 1
	return true
}

@(private)
hex4 :: proc(p: ^Parser) -> (value: rune, ok: bool) {
	if p.at + 4 > len(p.data) {return 0, false}
	for _ in 0 ..< 4 {
		switch c := p.data[p.at]; c {
		case '0' ..= '9':
			value = value << 4 | rune(c - '0')
		case 'a' ..= 'f':
			value = value << 4 | rune(c - 'a' + 10)
		case 'A' ..= 'F':
			value = value << 4 | rune(c - 'A' + 10)
		case:
			return 0, false
		}
		p.at += 1
	}
	return value, true
}

@(private)
parse_string :: proc(p: ^Parser) -> (text: string, ok: bool) {
	if !eat(p, '"') {return "", false}
	// Escapes only shrink, so the raw length bounds the decoded length.
	end := p.at
	for end < len(p.data) && p.data[end] != '"' {
		if p.data[end] == '\\' {end += 1}
		end += 1
	}
	if end >= len(p.data) {return "", false}
	size := end - p.at
	out, err := make([]u8, size, p.allocator)
	if err != nil {return "", false}
	n := 0
	for p.at < end {
		c := p.data[p.at]
		if c < 0x20 {return "", false}
		if c != '\\' {
			out[n] = c
			n += 1
			p.at += 1
			continue
		}
		p.at += 1
		escape := p.data[p.at]
		p.at += 1
		switch escape {
		case '"', '\\', '/':
			out[n] = escape
		case 'b':
			out[n] = '\b'
		case 'f':
			out[n] = '\f'
		case 'n':
			out[n] = '\n'
		case 'r':
			out[n] = '\r'
		case 't':
			out[n] = '\t'
		case 'u':
			r := hex4(p) or_return
			if r >= 0xD800 && r <= 0xDBFF {
				if p.at + 2 > len(p.data) || p.data[p.at] != '\\' || p.data[p.at + 1] != 'u' {return "", false}
				p.at += 2
				low := hex4(p) or_return
				if low < 0xDC00 || low > 0xDFFF {return "", false}
				r = 0x10000 + (r - 0xD800) << 10 + (low - 0xDC00)
			} else if r >= 0xDC00 && r <= 0xDFFF {
				return "", false
			}
			encoded, width := utf8.encode_rune(r)
			copy(out[n:], encoded[:width])
			n += width
			continue
		case:
			return "", false
		}
		n += 1
	}
	if p.at != end {return "", false}
	p.at += 1
	return string(out[:n]), true
}

@(private)
digit_run :: proc(p: ^Parser) -> int {
	start := p.at
	for p.at < len(p.data) && p.data[p.at] >= '0' && p.data[p.at] <= '9' {p.at += 1}
	return p.at - start
}

@(private)
parse_number :: proc(p: ^Parser) -> (text: string, ok: bool) {
	start := p.at
	if p.at < len(p.data) && p.data[p.at] == '-' {p.at += 1}
	first := p.at
	count := digit_run(p)
	if count == 0 || (count > 1 && p.data[first] == '0') {return "", false}
	if p.at < len(p.data) && p.data[p.at] == '.' {
		p.at += 1
		if digit_run(p) == 0 {return "", false}
	}
	if p.at < len(p.data) && (p.data[p.at] == 'e' || p.data[p.at] == 'E') {
		p.at += 1
		if p.at < len(p.data) && (p.data[p.at] == '+' || p.data[p.at] == '-') {p.at += 1}
		if digit_run(p) == 0 {return "", false}
	}
	return p.data[start:p.at], true
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> (node: Node, ok: bool) {
	if depth > MAX_DEPTH {return {}, false}
	skip_space(p)
	if p.at >= len(p.data) {return {}, false}
	rest := p.data[p.at:]
	switch p.data[p.at] {
	case '"':
		node.kind = .String
		node.text = parse_string(p) or_return
	case '{':
		p.at += 1
		node.kind = .Object
		keys := make([dynamic]string, p.allocator)
		items := make([dynamic]Node, p.allocator)
		seen := make(map[string]bool, 16, p.allocator)
		if !eat(p, '}') {
			for {
				key := parse_string(p) or_return
				if key in seen || len(keys) >= MAX_MEMBERS {return {}, false}
				seen[key] = true
				if !eat(p, ':') {return {}, false}
				value := parse_value(p, depth + 1) or_return
				if _, err := append(&keys, key); err != nil {return {}, false}
				if _, err := append(&items, value); err != nil {return {}, false}
				if eat(p, '}') {break}
				if !eat(p, ',') {return {}, false}
			}
		}
		node.keys, node.items = keys[:], items[:]
	case '[':
		p.at += 1
		node.kind = .Array
		items := make([dynamic]Node, p.allocator)
		if !eat(p, ']') {
			for {
				if len(items) >= MAX_MEMBERS {return {}, false}
				value := parse_value(p, depth + 1) or_return
				if _, err := append(&items, value); err != nil {return {}, false}
				if eat(p, ']') {break}
				if !eat(p, ',') {return {}, false}
			}
		}
		node.items = items[:]
	case 't':
		if !strings.has_prefix(rest, "true") {return {}, false}
		p.at += 4
		node.kind, node.flag = .Bool, true
	case 'f':
		if !strings.has_prefix(rest, "false") {return {}, false}
		p.at += 5
		node.kind = .Bool
	case 'n':
		if !strings.has_prefix(rest, "null") {return {}, false}
		p.at += 4
		node.kind = .Null
	case:
		node.kind = .Number
		node.text = parse_number(p) or_return
	}
	return node, true
}

// The whole of `data` as one value.
parse :: proc(data: string, allocator: mem.Allocator) -> (root: Node, ok: bool) {
	if !utf8.valid_string(data) {return {}, false}
	p := Parser{data, 0, allocator}
	root = parse_value(&p, 0) or_return
	skip_space(&p)
	if p.at != len(p.data) {return {}, false}
	return root, true
}

member :: proc(node: Node, key: string) -> (Node, bool) {
	for name, i in node.keys {
		if name == key {return node.items[i], true}
	}
	return {}, false
}

// An object whose keys all belong to `allowed`.
only :: proc(node: Node, allowed: []string) -> bool {
	if node.kind != .Object {return false}
	for key in node.keys {
		if !slice.contains(allowed, key) {return false}
	}
	return true
}

text_member :: proc(node: Node, key: string) -> (string, bool) {
	value, found := member(node, key)
	if !found || value.kind != .String {return "", false}
	return value.text, true
}
