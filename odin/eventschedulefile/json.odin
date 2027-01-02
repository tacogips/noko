package eventschedulefile

// Strict bounded JSON with byte spans, so one boolean can be patched without
// rewriting anything else. Numbers are checked and never converted. Object keys
// are compared after escape decoding.

import "core:unicode/utf8"

@(private)
MAX_DOCUMENT :: 1 << 20
@(private)
MAX_NODES :: 1 << 16
@(private)
MAX_DEPTH :: 128
@(private)
MAX_MEMBERS :: 4096

@(private)
Node_Kind :: enum u8 {
	Null,
	Bool,
	Number,
	String,
	Array,
	Object,
}

@(private)
Node :: struct {
	kind:    Node_Kind,
	boolean: bool,
	start:   int, // byte span of the value
	end:     int,
	key:     string, // decoded member name inside an object
	text:    string, // decoded string value
	first:   int, // first child, 0 for none
	sibling: int, // next sibling, 0 for none
	count:   int, // children
}

@(private)
Parser :: struct {
	data:    []u8,
	nodes:   []Node,
	used:    int,
	text:    []u8, // decoded strings, never longer than the input
	written: int,
	at:      int,
	reason:  string,
}

// An upper bound of the node count: the root, every opener and every comma.
@(private)
node_bound :: proc(data: []u8) -> int {
	n := 1
	for c in data {
		if c == '{' || c == '[' || c == ',' {
			n += 1
		}
	}
	return n
}

@(private)
fail :: proc(p: ^Parser, reason: string) -> bool {
	if p.reason == "" {
		p.reason = reason
	}
	return false
}

@(private)
skip_space :: proc(p: ^Parser) {
	for p.at < len(p.data) {
		switch p.data[p.at] {
		case ' ', '\t', '\n', '\r':
			p.at += 1
		case:
			return
		}
	}
}

@(private)
peek :: proc(p: ^Parser) -> u8 {
	return p.data[p.at] if p.at < len(p.data) else 0
}

@(private)
hex4 :: proc(p: ^Parser) -> (v: rune, ok: bool) {
	if p.at + 4 > len(p.data) {
		return 0, false
	}
	for _ in 0 ..< 4 {
		c := p.data[p.at]
		p.at += 1
		switch c {
		case '0' ..= '9':
			v = v * 16 + rune(c - '0')
		case 'a' ..= 'f':
			v = v * 16 + rune(c - 'a') + 10
		case 'A' ..= 'F':
			v = v * 16 + rune(c - 'A') + 10
		case:
			return 0, false
		}
	}
	return v, true
}

@(private)
emit_rune :: proc(p: ^Parser, r: rune) {
	bytes, width := utf8.encode_rune(r)
	p.written += copy(p.text[p.written:], bytes[:width])
}

@(private)
parse_string :: proc(p: ^Parser) -> (out: string, ok: bool) {
	if peek(p) != '"' {
		return "", fail(p, "expected a string")
	}
	p.at += 1
	start := p.written
	for p.at < len(p.data) {
		c := p.data[p.at]
		p.at += 1
		switch {
		case c == '"':
			return string(p.text[start:p.written]), true
		case c < 0x20:
			return "", fail(p, "control character in string")
		case c != '\\':
			p.text[p.written] = c
			p.written += 1
			continue
		}
		e := peek(p)
		p.at += 1
		switch e {
		case '"', '\\', '/':
			emit_rune(p, rune(e))
		case 'b':
			emit_rune(p, '\b')
		case 'f':
			emit_rune(p, '\f')
		case 'n':
			emit_rune(p, '\n')
		case 'r':
			emit_rune(p, '\r')
		case 't':
			emit_rune(p, '\t')
		case 'u':
			r, good := hex4(p)
			if !good {
				return "", fail(p, "invalid escape")
			}
			if r >= 0xD800 && r <= 0xDFFF {
				if r >= 0xDC00 || p.at + 2 > len(p.data) || p.data[p.at] != '\\' || p.data[p.at + 1] != 'u' {
					return "", fail(p, "lone surrogate")
				}
				p.at += 2
				low, low_ok := hex4(p)
				if !low_ok || low < 0xDC00 || low > 0xDFFF {
					return "", fail(p, "lone surrogate")
				}
				r = 0x10000 + (r - 0xD800) << 10 + (low - 0xDC00)
			}
			emit_rune(p, r)
		case:
			return "", fail(p, "invalid escape")
		}
	}
	return "", fail(p, "unterminated string")
}

@(private)
digits :: proc(p: ^Parser) -> int {
	n := 0
	for peek(p) >= '0' && peek(p) <= '9' {
		p.at += 1
		n += 1
	}
	return n
}

@(private)
parse_number :: proc(p: ^Parser) -> bool {
	if peek(p) == '-' {
		p.at += 1
	}
	if peek(p) == '0' {
		p.at += 1
	} else if digits(p) == 0 {
		return fail(p, "expected a value")
	}
	if peek(p) == '.' {
		p.at += 1
		if digits(p) == 0 {
			return fail(p, "invalid number")
		}
	}
	if peek(p) == 'e' || peek(p) == 'E' {
		p.at += 1
		if peek(p) == '+' || peek(p) == '-' {
			p.at += 1
		}
		if digits(p) == 0 {
			return fail(p, "invalid number")
		}
	}
	return true
}

@(private)
literal :: proc(p: ^Parser, word: string) -> bool {
	if p.at + len(word) > len(p.data) || string(p.data[p.at:p.at + len(word)]) != word {
		return fail(p, "expected a value")
	}
	p.at += len(word)
	return true
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> (index: int, ok: bool) {
	if depth > MAX_DEPTH {
		return 0, fail(p, "exceeded resource bounds")
	}
	skip_space(p)
	if p.used >= len(p.nodes) {
		return 0, fail(p, "exceeded resource bounds")
	}
	index = p.used
	p.used += 1
	node := &p.nodes[index]
	node^ = {start = p.at}
	switch peek(p) {
	case '"':
		node.kind = .String
		node.text = parse_string(p) or_return
	case '{', '[':
		object := peek(p) == '{'
		node.kind = .Object if object else .Array
		close: u8 = '}' if object else ']'
		p.at += 1
		skip_space(p)
		last := 0
		for peek(p) != close {
			if last != 0 {
				if peek(p) != ',' {
					return 0, fail(p, "expected a separator")
				}
				p.at += 1
				skip_space(p)
			}
			key: string
			if object {
				key = parse_string(p) or_return
				skip_space(p)
				if peek(p) != ':' {
					return 0, fail(p, "expected a separator")
				}
				p.at += 1
				if node.count >= MAX_MEMBERS {
					return 0, fail(p, "exceeded resource bounds")
				}
				for other := node.first; other != 0; other = p.nodes[other].sibling {
					if p.nodes[other].key == key {
						return 0, fail(p, "duplicate key")
					}
				}
			}
			child := parse_value(p, depth + 1) or_return
			p.nodes[child].key = key
			if last == 0 {
				node.first = child
			} else {
				p.nodes[last].sibling = child
			}
			last = child
			node.count += 1
			skip_space(p)
		}
		p.at += 1
	case 't':
		node.kind, node.boolean = .Bool, true
		literal(p, "true") or_return
	case 'f':
		node.kind = .Bool
		literal(p, "false") or_return
	case 'n':
		literal(p, "null") or_return
	case:
		node.kind = .Number
		parse_number(p) or_return
	}
	node.end = p.at
	return index, true
}

// Parses the whole input into node 0.
@(private)
parse_document :: proc(p: ^Parser) -> bool {
	if !utf8.valid_string(string(p.data)) {
		return fail(p, "invalid UTF-8")
	}
	_ = parse_value(p, 1) or_return
	skip_space(p)
	if p.at != len(p.data) {
		return fail(p, "trailing data")
	}
	return true
}

@(private)
member :: proc(p: ^Parser, object: int, name: string) -> (int, bool) {
	for i := p.nodes[object].first; i != 0; i = p.nodes[i].sibling {
		if p.nodes[i].key == name {
			return i, true
		}
	}
	return 0, false
}
