package workdeliverables

// Strict bounded JSON tree. Duplicate keys, true, false, signed, fractional
// and exponent numbers, lone surrogates, control characters and trailing
// bytes are all refused. Numbers are unsigned 64 bit integers only. Strings
// are decoded once into one byte pool and referenced by offset.

import "core:mem"
import "core:unicode/utf8"

Node_Kind :: enum u8 {
	Null,
	Number,
	String,
	Array,
	Object,
}

Node :: struct {
	kind:  Node_Kind,
	num:   u64,
	off:   int, // string bytes in the pool
	len:   int,
	kids:  int, // first child slot
	count: int, // children, two slots per object member
}

Doc :: struct {
	nodes: [dynamic]Node,
	kids:  [dynamic]int,
	pool:  [dynamic]u8,
}

doc_release :: proc(d: ^Doc) {
	delete(d.nodes)
	delete(d.kids)
	delete(d.pool)
	d^ = {}
}

node_str :: proc(d: ^Doc, i: int) -> string {
	n := d.nodes[i]
	return string(d.pool[n.off:n.off + n.len])
}

child :: proc(d: ^Doc, i: int, k: int) -> int {
	return d.kids[d.nodes[i].kids + k]
}

@(private)
Parser :: struct {
	data:  []u8,
	at:    int,
	doc:   ^Doc,
	why:   Reason,
	limit: int,
}

// Parse one JSON value that spans the whole input.
json_parse :: proc(data: []u8, limit: int, allocator: mem.Allocator) -> (d: Doc, root: int, why: Reason) {
	if len(data) == 0 {return {}, -1, .Invalid}
	if len(data) > limit {return {}, -1, .Limit}
	d.nodes = make([dynamic]Node, 0, 16, allocator)
	d.kids = make([dynamic]int, 0, 16, allocator)
	d.pool = make([dynamic]u8, 0, 64, allocator)
	p := Parser {
		data  = data,
		doc   = &d,
		limit = limit,
	}
	root = parse_value(&p, 0)
	if root >= 0 {
		skip_ws(&p)
		if p.at != len(data) {
			p.why = .Invalid
			root = -1
		}
	}
	if root < 0 {
		doc_release(&d)
		if p.why == .None {p.why = .Invalid}
		return {}, -1, p.why
	}
	return d, root, .None
}

@(private)
fail :: proc(p: ^Parser, why: Reason) -> int {
	if p.why == .None {p.why = why}
	return -1
}

@(private)
skip_ws :: proc(p: ^Parser) {
	for p.at < len(p.data) {
		switch p.data[p.at] {
		case ' ', '\t', '\n', '\r': p.at += 1
		case: return
		}
	}
}

@(private)
add_node :: proc(p: ^Parser, n: Node) -> int {
	if _, err := append(&p.doc.nodes, n); err != .None {return fail(p, .Out_Of_Memory)}
	return len(p.doc.nodes) - 1
}

@(private)
hex4 :: proc(p: ^Parser) -> (v: u32, ok: bool) {
	if p.at + 4 > len(p.data) {return 0, false}
	for i in 0 ..< 4 {
		c := p.data[p.at + i]
		d: u32
		switch {
		case c >= '0' && c <= '9': d = u32(c - '0')
		case c >= 'a' && c <= 'f': d = u32(c - 'a') + 10
		case c >= 'A' && c <= 'F': d = u32(c - 'A') + 10
		case: return 0, false
		}
		v = v * 16 + d
	}
	p.at += 4
	return v, true
}

@(private)
pool_put :: proc(p: ^Parser, b: ..u8) -> bool {
	if _, err := append(&p.doc.pool, ..b); err != .None {
		fail(p, .Out_Of_Memory)
		return false
	}
	return true
}

@(private)
parse_string :: proc(p: ^Parser) -> int {
	if p.at >= len(p.data) || p.data[p.at] != '"' {return fail(p, .Invalid)}
	p.at += 1
	start := len(p.doc.pool)
	for {
		if p.at >= len(p.data) {return fail(p, .Invalid)}
		c := p.data[p.at]
		p.at += 1
		switch {
		case c == '"':
			text := string(p.doc.pool[start:])
			if !utf8.valid_string(text) {return fail(p, .Invalid)}
			return add_node(p, Node{kind = .String, off = start, len = len(p.doc.pool) - start})
		case c < 0x20: return fail(p, .Invalid)
		case c == '\\':
			if p.at >= len(p.data) {return fail(p, .Invalid)}
			e := p.data[p.at]
			p.at += 1
			ok := true
			switch e {
			case '"', '\\', '/': ok = pool_put(p, e)
			case 'b': ok = pool_put(p, 8)
			case 'f': ok = pool_put(p, 12)
			case 'n': ok = pool_put(p, 10)
			case 'r': ok = pool_put(p, 13)
			case 't': ok = pool_put(p, 9)
			case 'u':
				v, hok := hex4(p)
				if !hok {return fail(p, .Invalid)}
				if v >= 0xd800 && v <= 0xdbff {
					if p.at + 2 > len(p.data) || p.data[p.at] != '\\' || p.data[p.at + 1] != 'u' {return fail(p, .Invalid)}
					p.at += 2
					lo, lok := hex4(p)
					if !lok || lo < 0xdc00 || lo > 0xdfff {return fail(p, .Invalid)}
					v = 0x10000 + ((v - 0xd800) << 10) + (lo - 0xdc00)
				} else if v >= 0xdc00 && v <= 0xdfff {
					return fail(p, .Invalid)
				}
				if v == 0 {return fail(p, .Invalid)}
				enc, n := utf8.encode_rune(rune(v))
				ok = pool_put(p, ..enc[:n])
			case: return fail(p, .Invalid)
			}
			if !ok {return -1}
		case:
			if !pool_put(p, c) {return -1}
		}
		if len(p.doc.pool) - start > p.limit {return fail(p, .Limit)}
	}
}

@(private)
parse_number :: proc(p: ^Parser) -> int {
	start := p.at
	v: u64
	for p.at < len(p.data) && p.data[p.at] >= '0' && p.data[p.at] <= '9' {
		d := u64(p.data[p.at] - '0')
		if v > (max(u64) - d) / 10 {return fail(p, .Invalid)}
		v = v * 10 + d
		p.at += 1
	}
	n := p.at - start
	if n == 0 || (n > 1 && p.data[start] == '0') {return fail(p, .Invalid)}
	if p.at < len(p.data) {
		switch p.data[p.at] {
		case '.', 'e', 'E', '-', '+': return fail(p, .Invalid)
		}
	}
	return add_node(p, Node{kind = .Number, num = v})
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> int {
	skip_ws(p)
	if p.at >= len(p.data) {return fail(p, .Invalid)}
	if depth >= MAX_DEPTH {return fail(p, .Limit)}
	switch c := p.data[p.at]; c {
	case 'n':
		if p.at + 4 <= len(p.data) && string(p.data[p.at:p.at + 4]) == "null" {
			p.at += 4
			return add_node(p, Node{kind = .Null})
		}
		return fail(p, .Invalid)
	case '"': return parse_string(p)
	case '0' ..= '9': return parse_number(p)
	case '[': return parse_container(p, depth, false)
	case '{': return parse_container(p, depth, true)
	}
	return fail(p, .Invalid)
}

@(private)
parse_container :: proc(p: ^Parser, depth: int, is_object: bool) -> int {
	close_c: u8 = is_object ? '}' : ']'
	p.at += 1
	slots: [2 * MAX_ENTRIES]int
	n := 0
	skip_ws(p)
	if p.at < len(p.data) && p.data[p.at] == close_c {
		p.at += 1
	} else {
		for {
			if is_object {
				if n >= 2 * MAX_ENTRIES {return fail(p, .Limit)}
				skip_ws(p)
				k := parse_string(p)
				if k < 0 {return -1}
				key := node_str(p.doc, k)
				for j := 0; j < n; j += 2 {
					if node_str(p.doc, slots[j]) == key {return fail(p, .Invalid)}
				}
				skip_ws(p)
				if p.at >= len(p.data) || p.data[p.at] != ':' {return fail(p, .Invalid)}
				p.at += 1
				v := parse_value(p, depth + 1)
				if v < 0 {return -1}
				slots[n], slots[n + 1] = k, v
				n += 2
			} else {
				if n >= MAX_ENTRIES {return fail(p, .Limit)}
				v := parse_value(p, depth + 1)
				if v < 0 {return -1}
				slots[n] = v
				n += 1
			}
			skip_ws(p)
			if p.at >= len(p.data) {return fail(p, .Invalid)}
			c := p.data[p.at]
			p.at += 1
			if c == close_c {break}
			if c != ',' {return fail(p, .Invalid)}
		}
	}
	first := len(p.doc.kids)
	if _, err := append(&p.doc.kids, ..slots[:n]); err != .None {return fail(p, .Out_Of_Memory)}
	return add_node(p, Node{kind = is_object ? .Object : .Array, kids = first, count = n})
}
