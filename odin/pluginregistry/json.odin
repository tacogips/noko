// A strict JSON reader that keeps the source span of every value, so a later
// write preserves opaque members byte for byte apart from insignificant space.
package pluginregistry

import "base:runtime"
import "core:slice"
import "core:unicode/utf8"

@(private)
MAX_DEPTH :: 32

@(private)
Kind :: enum u8 {
	Null,
	Bool,
	Number,
	String,
	Array,
	Object,
}

@(private)
Node :: struct {
	kind:             Kind,
	truth:            bool,
	start, end:       int,
	key_off, key_len: int,
	str_off, str_len: int,
	first, next:      int,
}

@(private)
Parser :: struct {
	src:       string,
	pos:       int,
	depth:     int,
	nodes:     [dynamic]Node,
	text:      [dynamic]u8,
	oom:       bool,
	allocator: runtime.Allocator,
}

@(private)
destroy_parser :: proc(p: ^Parser) {
	delete(p.nodes)
	delete(p.text)
}

// One complete value with nothing but space around it. The root is node 0.
@(private)
parse_json :: proc(p: ^Parser, src: string, allocator: runtime.Allocator) -> bool {
	p.src = src
	p.allocator = allocator
	p.nodes = make([dynamic]Node, allocator)
	p.text = make([dynamic]u8, allocator)
	if !utf8.valid_string(src) {return false}
	if _, ok := parse_value(p); !ok {return false}
	skip_space(p)
	return p.pos == len(p.src)
}

@(private)
skip_space :: proc(p: ^Parser) {
	for p.pos < len(p.src) {
		switch p.src[p.pos] {
		case ' ', '\t', '\r', '\n':
			p.pos += 1
		case:
			return
		}
	}
}

@(private)
eat :: proc(p: ^Parser, c: u8) -> bool {
	skip_space(p)
	if p.pos < len(p.src) && p.src[p.pos] == c {
		p.pos += 1
		return true
	}
	return false
}

@(private)
push_byte :: proc(p: ^Parser, c: u8) {
	if _, err := append(&p.text, c); err != nil {p.oom = true}
}

@(private)
hex4 :: proc(p: ^Parser) -> (v: rune, ok: bool) {
	if len(p.src) - p.pos < 4 {return}
	for _ in 0 ..< 4 {
		c := p.src[p.pos]
		d: rune
		switch c {
		case '0' ..= '9':
			d = rune(c - '0')
		case 'a' ..= 'f':
			d = rune(c - 'a') + 10
		case 'A' ..= 'F':
			d = rune(c - 'A') + 10
		case:
			return 0, false
		}
		v = v * 16 + d
		p.pos += 1
	}
	return v, true
}

@(private)
parse_string :: proc(p: ^Parser) -> (off, n: int, ok: bool) {
	if !eat(p, '"') {return}
	off = len(p.text)
	for p.pos < len(p.src) && !p.oom {
		c := p.src[p.pos]
		p.pos += 1
		if c == '"' {return off, len(p.text) - off, true}
		if c < 0x20 {return}
		if c != '\\' {
			push_byte(p, c)
			continue
		}
		if p.pos >= len(p.src) {return}
		e := p.src[p.pos]
		p.pos += 1
		switch e {
		case '"', '\\', '/':
			push_byte(p, e)
		case 'b':
			push_byte(p, '\b')
		case 'f':
			push_byte(p, '\f')
		case 'n':
			push_byte(p, '\n')
		case 'r':
			push_byte(p, '\r')
		case 't':
			push_byte(p, '\t')
		case 'u':
			r := hex4(p) or_return
			if r >= 0xdc00 && r <= 0xdfff {return}
			if r >= 0xd800 && r <= 0xdbff {
				if len(p.src) - p.pos < 2 || p.src[p.pos] != '\\' || p.src[p.pos + 1] != 'u' {return}
				p.pos += 2
				low := hex4(p) or_return
				if low < 0xdc00 || low > 0xdfff {return}
				r = 0x10000 + (r - 0xd800) * 0x400 + (low - 0xdc00)
			}
			buf, width := utf8.encode_rune(r)
			for i in 0 ..< width {push_byte(p, buf[i])}
		case:
			return
		}
	}
	return
}

@(private)
digits :: proc(p: ^Parser) -> int {
	n := 0
	for p.pos < len(p.src) && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
		p.pos += 1
		n += 1
	}
	return n
}

@(private)
parse_number :: proc(p: ^Parser) -> bool {
	if p.pos < len(p.src) && p.src[p.pos] == '-' {p.pos += 1}
	lead := p.pos
	n := digits(p)
	if n == 0 || (n > 1 && p.src[lead] == '0') {return false}
	if p.pos < len(p.src) && p.src[p.pos] == '.' {
		p.pos += 1
		if digits(p) == 0 {return false}
	}
	if p.pos < len(p.src) && (p.src[p.pos] == 'e' || p.src[p.pos] == 'E') {
		p.pos += 1
		if p.pos < len(p.src) && (p.src[p.pos] == '+' || p.src[p.pos] == '-') {p.pos += 1}
		if digits(p) == 0 {return false}
	}
	return true
}

@(private)
literal :: proc(p: ^Parser, word: string) -> bool {
	if len(p.src) - p.pos < len(word) || p.src[p.pos:p.pos + len(word)] != word {return false}
	p.pos += len(word)
	return true
}

@(private)
parse_value :: proc(p: ^Parser) -> (index: int, ok: bool) {
	skip_space(p)
	if p.pos >= len(p.src) || p.depth >= MAX_DEPTH {return}
	index = len(p.nodes)
	if _, err := append(&p.nodes, Node{start = p.pos, first = -1, next = -1}); err != nil {
		p.oom = true
		return
	}
	switch p.src[p.pos] {
	case '{', '[':
		object := p.src[p.pos] == '{'
		p.nodes[index].kind = object ? .Object : .Array
		p.pos += 1
		p.depth += 1
		defer p.depth -= 1
		close: u8 = object ? '}' : ']'
		last := -1
		count := 0
		if !eat(p, close) {
			for {
				key_off, key_len := 0, 0
				if object {
					skip_space(p)
					key_off, key_len = parse_string(p) or_return
					if !eat(p, ':') {return}
				}
				child := parse_value(p) or_return
				p.nodes[child].key_off, p.nodes[child].key_len = key_off, key_len
				if last < 0 {
					p.nodes[index].first = child
				} else {
					p.nodes[last].next = child
				}
				last = child
				count += 1
				if eat(p, close) {break}
				if !eat(p, ',') {return}
			}
		}
		if object && count > 1 {
			if !unique_keys(p, index, count) {return}
		}
	case '"':
		p.nodes[index].kind = .String
		off, n := parse_string(p) or_return
		p.nodes[index].str_off, p.nodes[index].str_len = off, n
	case 't':
		p.nodes[index].kind = .Bool
		p.nodes[index].truth = true
		if !literal(p, "true") {return}
	case 'f':
		p.nodes[index].kind = .Bool
		if !literal(p, "false") {return}
	case 'n':
		if !literal(p, "null") {return}
	case:
		p.nodes[index].kind = .Number
		if !parse_number(p) {return}
	}
	p.nodes[index].end = p.pos
	return index, !p.oom
}

@(private)
unique_keys :: proc(p: ^Parser, object, count: int) -> bool {
	keys, err := make([]string, count, p.allocator)
	if err != nil {
		p.oom = true
		return false
	}
	defer delete(keys, p.allocator)
	i := 0
	for child := p.nodes[object].first; child >= 0; child = p.nodes[child].next {
		keys[i] = node_key(p, child)
		i += 1
	}
	slice.sort(keys)
	for k in 1 ..< count {
		if keys[k] == keys[k - 1] {return false}
	}
	return true
}

// Views into the decoded text. They stay valid once parsing has finished.
@(private)
node_key :: proc(p: ^Parser, i: int) -> string {
	n := p.nodes[i]
	return string(p.text[n.key_off:n.key_off + n.key_len])
}

@(private)
node_string :: proc(p: ^Parser, i: int) -> string {
	n := p.nodes[i]
	return string(p.text[n.str_off:n.str_off + n.str_len])
}
