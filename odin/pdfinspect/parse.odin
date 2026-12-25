package pdfinspect

// Strict token level reader. It never scans stream payloads for syntax and
// every offset is checked before use. Nodes are stored in flat arrays and
// refer to each other by index, so there are no pointers to free.

import "core:mem"

@(private)
Kind :: enum u8 {
	None,
	Null,
	Bool,
	Int,
	Real,
	Name,
	Str,
	Ref,
	Array,
	Dict,
}

// Int: i is the value. Real: i is the value in thousandths. Bool: i is 0 or 1.
// Name and Str: i is the pool offset and j the byte length.
// Ref: i is the object number and j the generation.
// Array: i is the first item and j the count in `items`.
// Dict: i is the first pair and j the pair count in `items` (key, value).
@(private)
Node :: struct {
	kind: Kind,
	i, j: i64,
}

@(private)
Obj :: struct {
	live:   bool,
	stream: bool,
	gen:    u16,
	off:    u32,
	end:    u32,
	root:   u32,
	s_off:  u32,
	s_len:  u32,
	dec:    u64, // decoded size, set by the stream pass
	flate:  bool,
}

@(private)
Parser :: struct {
	b:       []u8,
	pos:     int,
	nodes:   [dynamic]Node,
	items:   [dynamic]u32,
	scratch: [dynamic]u32,
	pool:    [dynamic]u8,
	objs:    []Obj,
	budget:  ^Budget,
	fail:    Failure,
}

@(private)
parser_destroy :: proc(p: ^Parser, a: mem.Allocator) {
	delete(p.nodes)
	delete(p.items)
	delete(p.scratch)
	delete(p.pool)
	if p.objs != nil {
		delete(p.objs, a)
	}
}

@(private)
refuse :: proc(p: ^Parser, f: Failure) -> bool {
	if p.fail.status == .Ok {
		p.fail = f
	}
	return false
}

@(private)
is_ws :: proc "contextless" (c: u8) -> bool {
	return c == 0 || c == 9 || c == 10 || c == 12 || c == 13 || c == 32
}

@(private)
is_delim :: proc "contextless" (c: u8) -> bool {
	switch c {
	case '(', ')', '<', '>', '[', ']', '{', '}', '/', '%':
		return true
	}
	return false
}

@(private)
is_digit :: proc "contextless" (c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private)
hex_val :: proc "contextless" (c: u8) -> int {
	switch {
	case c >= '0' && c <= '9': return int(c - '0')
	case c >= 'a' && c <= 'f': return int(c - 'a') + 10
	case c >= 'A' && c <= 'F': return int(c - 'A') + 10
	}
	return -1
}

@(private)
skip_ws :: proc(p: ^Parser) {
	for p.pos < len(p.b) && is_ws(p.b[p.pos]) {
		p.pos += 1
	}
}

@(private)
at_end_token :: proc(p: ^Parser, pos: int) -> bool {
	return pos >= len(p.b) || is_ws(p.b[pos]) || is_delim(p.b[pos])
}

@(private)
starts :: proc(p: ^Parser, s: string) -> bool {
	if p.pos + len(s) > len(p.b) {
		return false
	}
	for k in 0 ..< len(s) {
		if p.b[p.pos + k] != s[k] {
			return false
		}
	}
	return true
}

@(private)
tick :: proc(p: ^Parser) -> bool {
	if !spend(&p.budget.tokens, 1, MAX_TOKENS) {
		return refuse(p, limited(.Tokens))
	}
	return true
}

@(private)
add_node :: proc(p: ^Parser, n: Node) -> (u32, bool) {
	if _, err := append(&p.nodes, n); err != nil {
		refuse(p, Failure{status = .No_Memory})
		return 0, false
	}
	return u32(len(p.nodes) - 1), true
}

@(private)
pool_add :: proc(p: ^Parser, c: u8) -> bool {
	if _, err := append(&p.pool, c); err != nil {
		return refuse(p, Failure{status = .No_Memory})
	}
	return true
}

@(private)
pool_bytes :: proc(p: ^Parser, n: Node) -> []u8 {
	return p.pool[n.i:n.i + n.j]
}

// Reads digits only. Returns the value and the digit count.
@(private)
read_uint :: proc(p: ^Parser, max_digits: int) -> (v: i64, ok: bool) {
	start := p.pos
	for p.pos < len(p.b) && is_digit(p.b[p.pos]) {
		if p.pos - start >= max_digits {
			return 0, false
		}
		v = v * 10 + i64(p.b[p.pos] - '0')
		p.pos += 1
	}
	return v, p.pos > start
}

@(private)
parse_name :: proc(p: ^Parser) -> (idx: u32, ok: bool) {
	p.pos += 1 // the slash
	start := len(p.pool)
	for p.pos < len(p.b) && !is_ws(p.b[p.pos]) && !is_delim(p.b[p.pos]) {
		c := p.b[p.pos]
		if c < 0x21 || c > 0x7E {
			return 0, refuse(p, damaged(.Syntax))
		}
		if c == '#' {
			if p.pos + 2 >= len(p.b) {
				return 0, refuse(p, damaged(.Syntax))
			}
			hi, lo := hex_val(p.b[p.pos + 1]), hex_val(p.b[p.pos + 2])
			if hi < 0 || lo < 0 || (hi == 0 && lo == 0) {
				return 0, refuse(p, damaged(.Syntax))
			}
			c = u8(hi << 4 | lo)
			p.pos += 2
		}
		pool_add(p, c) or_return
		p.pos += 1
		if len(p.pool) - start > 255 {
			return 0, refuse(p, damaged(.Syntax))
		}
	}
	if len(p.pool) == start {
		return 0, refuse(p, damaged(.Syntax))
	}
	return add_node(p, Node{kind = .Name, i = i64(start), j = i64(len(p.pool) - start)})
}

@(private)
parse_literal :: proc(p: ^Parser) -> (idx: u32, ok: bool) {
	p.pos += 1 // the opening parenthesis
	start := len(p.pool)
	nest := 0
	for {
		if p.pos >= len(p.b) {
			return 0, refuse(p, damaged(.Syntax))
		}
		c := p.b[p.pos]
		p.pos += 1
		switch c {
		case '(':
			nest += 1
			if nest > MAX_DEPTH {
				return 0, refuse(p, limited(.Depth))
			}
			pool_add(p, c) or_return
		case ')':
			if nest == 0 {
				return add_node(p, Node{kind = .Str, i = i64(start), j = i64(len(p.pool) - start)})
			}
			nest -= 1
			pool_add(p, c) or_return
		case '\\':
			if p.pos >= len(p.b) {
				return 0, refuse(p, damaged(.Syntax))
			}
			e := p.b[p.pos]
			p.pos += 1
			switch e {
			case 'n': pool_add(p, '\n') or_return
			case 'r': pool_add(p, '\r') or_return
			case 't': pool_add(p, '\t') or_return
			case 'b': pool_add(p, 8) or_return
			case 'f': pool_add(p, 12) or_return
			case '(', ')', '\\': pool_add(p, e) or_return
			case '\n':
			case '\r':
				if p.pos < len(p.b) && p.b[p.pos] == '\n' {
					p.pos += 1
				}
			case '0' ..= '7':
				v := int(e - '0')
				for _ in 0 ..< 2 {
					if p.pos < len(p.b) && p.b[p.pos] >= '0' && p.b[p.pos] <= '7' {
						v = v * 8 + int(p.b[p.pos] - '0')
						p.pos += 1
					}
				}
				pool_add(p, u8(v & 0xFF)) or_return
			case:
				return 0, refuse(p, damaged(.Syntax))
			}
		case:
			pool_add(p, c) or_return
		}
	}
}

@(private)
parse_hex :: proc(p: ^Parser) -> (idx: u32, ok: bool) {
	p.pos += 1 // the less-than sign
	start := len(p.pool)
	hi := -1
	for {
		if p.pos >= len(p.b) {
			return 0, refuse(p, damaged(.Syntax))
		}
		c := p.b[p.pos]
		p.pos += 1
		if c == '>' {
			break
		}
		if is_ws(c) {
			continue
		}
		v := hex_val(c)
		if v < 0 {
			return 0, refuse(p, damaged(.Syntax))
		}
		if hi < 0 {
			hi = v
		} else {
			pool_add(p, u8(hi << 4 | v)) or_return
			hi = -1
		}
	}
	if hi >= 0 {
		pool_add(p, u8(hi << 4)) or_return
	}
	return add_node(p, Node{kind = .Str, i = i64(start), j = i64(len(p.pool) - start)})
}

// A number, or an indirect reference when two integers and R follow.
@(private)
parse_number :: proc(p: ^Parser) -> (idx: u32, ok: bool) {
	start := p.pos
	neg := false
	if p.b[p.pos] == '+' || p.b[p.pos] == '-' {
		neg = p.b[p.pos] == '-'
		p.pos += 1
	}
	whole, has := read_uint(p, 15)
	frac_digits := 0
	frac: i64 = 0
	is_real := false
	if p.pos < len(p.b) && p.b[p.pos] == '.' {
		is_real = true
		p.pos += 1
		seen := 0
		for p.pos < len(p.b) && is_digit(p.b[p.pos]) {
			if frac_digits < 3 {
				frac = frac * 10 + i64(p.b[p.pos] - '0')
				frac_digits += 1
			}
			seen += 1
			p.pos += 1
		}
		if !has && seen == 0 {
			return 0, refuse(p, damaged(.Syntax))
		}
	} else if !has {
		return 0, refuse(p, damaged(.Syntax))
	}
	if !at_end_token(p, p.pos) {
		return 0, refuse(p, damaged(.Syntax))
	}
	if is_real {
		for frac_digits < 3 {
			frac *= 10
			frac_digits += 1
		}
		milli := whole * 1000 + frac
		if neg {
			milli = -milli
		}
		return add_node(p, Node{kind = .Real, i = milli})
	}
	if !neg && p.b[start] != '+' {
		save := p.pos
		skip_ws(p)
		if p.pos > save {
			gen, gok := read_uint(p, 5)
			if gok && gen <= 65535 && p.pos < len(p.b) && is_ws(p.b[p.pos]) {
				skip_ws(p)
				if p.pos < len(p.b) && p.b[p.pos] == 'R' && at_end_token(p, p.pos + 1) {
					p.pos += 1
					return add_node(p, Node{kind = .Ref, i = whole, j = gen})
				}
			}
		}
		p.pos = save
	}
	v := whole
	if neg {
		v = -v
	}
	return add_node(p, Node{kind = .Int, i = v})
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> (idx: u32, ok: bool) {
	if depth > MAX_DEPTH {
		return 0, refuse(p, limited(.Depth))
	}
	skip_ws(p)
	if p.pos >= len(p.b) {
		return 0, refuse(p, damaged(.Syntax))
	}
	tick(p) or_return
	c := p.b[p.pos]
	switch c {
	case '<':
		if p.pos + 1 < len(p.b) && p.b[p.pos + 1] == '<' {
			return parse_dict(p, depth)
		}
		return parse_hex(p)
	case '[':
		return parse_array(p, depth)
	case '(':
		return parse_literal(p)
	case '/':
		return parse_name(p)
	case '+', '-', '.', '0' ..= '9':
		return parse_number(p)
	}
	if starts(p, "true") && at_end_token(p, p.pos + 4) {
		p.pos += 4
		return add_node(p, Node{kind = .Bool, i = 1})
	}
	if starts(p, "false") && at_end_token(p, p.pos + 5) {
		p.pos += 5
		return add_node(p, Node{kind = .Bool, i = 0})
	}
	if starts(p, "null") && at_end_token(p, p.pos + 4) {
		p.pos += 4
		return add_node(p, Node{kind = .Null})
	}
	return 0, refuse(p, damaged(.Syntax))
}

@(private)
name_equal :: proc(p: ^Parser, a, b: u32) -> bool {
	x, y := pool_bytes(p, p.nodes[a]), pool_bytes(p, p.nodes[b])
	if len(x) != len(y) {
		return false
	}
	for k in 0 ..< len(x) {
		if x[k] != y[k] {
			return false
		}
	}
	return true
}

@(private)
parse_dict :: proc(p: ^Parser, depth: int) -> (idx: u32, ok: bool) {
	p.pos += 2
	start := len(p.scratch)
	pairs := 0
	for {
		skip_ws(p)
		if starts(p, ">>") {
			p.pos += 2
			break
		}
		if p.pos >= len(p.b) || p.b[p.pos] != '/' {
			return 0, refuse(p, damaged(.Syntax))
		}
		tick(p) or_return
		key := parse_name(p) or_return
		val := parse_value(p, depth + 1) or_return
		for k := start; k < len(p.scratch); k += 2 {
			if name_equal(p, p.scratch[k], key) {
				return 0, refuse(p, damaged(.Duplicate_Key))
			}
		}
		pairs += 1
		if pairs > MAX_DICT {
			return 0, refuse(p, unsupported(.Unsupported_Shape))
		}
		if _, err := append(&p.scratch, key, val); err != nil {
			return 0, refuse(p, Failure{status = .No_Memory})
		}
	}
	first := len(p.items)
	for k in start ..< len(p.scratch) {
		if _, err := append(&p.items, p.scratch[k]); err != nil {
			return 0, refuse(p, Failure{status = .No_Memory})
		}
	}
	_ = resize(&p.scratch, start) // shrinking never allocates
	return add_node(p, Node{kind = .Dict, i = i64(first), j = i64(pairs)})
}

@(private)
parse_array :: proc(p: ^Parser, depth: int) -> (idx: u32, ok: bool) {
	p.pos += 1
	start := len(p.scratch)
	count := 0
	for {
		skip_ws(p)
		if p.pos < len(p.b) && p.b[p.pos] == ']' {
			p.pos += 1
			break
		}
		val := parse_value(p, depth + 1) or_return
		count += 1
		if count > MAX_ARRAY {
			return 0, refuse(p, unsupported(.Unsupported_Shape))
		}
		if _, err := append(&p.scratch, val); err != nil {
			return 0, refuse(p, Failure{status = .No_Memory})
		}
	}
	first := len(p.items)
	for k in start ..< len(p.scratch) {
		if _, err := append(&p.items, p.scratch[k]); err != nil {
			return 0, refuse(p, Failure{status = .No_Memory})
		}
	}
	_ = resize(&p.scratch, start) // shrinking never allocates
	return add_node(p, Node{kind = .Array, i = i64(first), j = i64(count)})
}

// --- node accessors -------------------------------------------------------------

@(private)
dict_find :: proc(p: ^Parser, d: u32, key: string) -> (val: u32, found: bool) {
	n := p.nodes[d]
	if n.kind != .Dict {
		return 0, false
	}
	for k in 0 ..< int(n.j) {
		kn := p.nodes[p.items[int(n.i) + 2 * k]]
		kb := pool_bytes(p, kn)
		if string(kb) == key {
			return p.items[int(n.i) + 2 * k + 1], true
		}
	}
	return 0, false
}

// Every key of the dictionary must appear in `allowed`.
@(private)
dict_only :: proc(p: ^Parser, d: u32, allowed: []string) -> bool {
	n := p.nodes[d]
	for k in 0 ..< int(n.j) {
		kb := pool_bytes(p, p.nodes[p.items[int(n.i) + 2 * k]])
		found := false
		for a in allowed {
			if string(kb) == a {
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	return true
}

@(private)
node_is_name :: proc(p: ^Parser, idx: u32, s: string) -> bool {
	n := p.nodes[idx]
	return n.kind == .Name && string(pool_bytes(p, n)) == s
}

@(private)
node_int :: proc(p: ^Parser, idx: u32) -> (v: i64, ok: bool) {
	n := p.nodes[idx]
	return n.i, n.kind == .Int
}

@(private)
array_items :: proc(p: ^Parser, idx: u32) -> []u32 {
	n := p.nodes[idx]
	return p.items[int(n.i):int(n.i) + int(n.j)]
}

// --- indirect objects -------------------------------------------------------------

// Parses `num gen obj ... endobj` at off. Records the stream range without
// reading the payload.
@(private)
parse_indirect :: proc(p: ^Parser, off: int, num: int, gen: u16) -> bool {
	p.pos = off
	n, ok := read_uint(p, 10)
	if !ok || int(n) != num || p.pos >= len(p.b) || !is_ws(p.b[p.pos]) {
		return refuse(p, damaged(.Object_Header))
	}
	skip_ws(p)
	g: i64
	g, ok = read_uint(p, 5)
	if !ok || g != i64(gen) || p.pos >= len(p.b) || !is_ws(p.b[p.pos]) {
		return refuse(p, damaged(.Object_Header))
	}
	skip_ws(p)
	if !starts(p, "obj") || !at_end_token(p, p.pos + 3) {
		return refuse(p, damaged(.Object_Header))
	}
	p.pos += 3
	root := parse_value(p, 0) or_return
	o := &p.objs[num]
	o.root = root
	skip_ws(p)
	if starts(p, "stream") && at_end_token(p, p.pos + 6) {
		if p.nodes[root].kind != .Dict {
			return refuse(p, damaged(.Stream_Delimiter))
		}
		lv, has := dict_find(p, root, "Length")
		if !has {
			return refuse(p, damaged(.Stream_Length))
		}
		length, lok := node_int(p, lv)
		if !lok || length < 0 {
			return refuse(p, damaged(.Stream_Length))
		}
		if length > MAX_STREAM {
			return refuse(p, limited(.Stream))
		}
		p.pos += 6
		if p.pos < len(p.b) && p.b[p.pos] == '\n' {
			p.pos += 1
		} else if p.pos + 1 < len(p.b) && p.b[p.pos] == '\r' && p.b[p.pos + 1] == '\n' {
			p.pos += 2
		} else {
			return refuse(p, damaged(.Stream_Delimiter))
		}
		data := p.pos
		end := data + int(length)
		if end + 1 + 9 > len(p.b) {
			return refuse(p, damaged(.Stream_Length))
		}
		p.pos = end
		if p.b[end] != '\n' {
			return refuse(p, damaged(.Stream_Length))
		}
		p.pos = end + 1
		if !starts(p, "endstream") || !at_end_token(p, p.pos + 9) {
			return refuse(p, damaged(.Stream_Length))
		}
		p.pos += 9
		o.stream = true
		o.s_off = u32(data)
		o.s_len = u32(length)
		skip_ws(p)
	}
	if !starts(p, "endobj") || !at_end_token(p, p.pos + 6) {
		return refuse(p, damaged(.Object_Header))
	}
	p.pos += 6
	o.end = u32(p.pos)
	return true
}

// A reference must name a live object with the same generation.
@(private)
ref_live :: proc(p: ^Parser, n: Node) -> bool {
	return n.i >= 1 && n.i < i64(len(p.objs)) && p.objs[n.i].live && i64(p.objs[n.i].gen) == n.j
}

// The object a reference names. Each visit is charged to the token budget.
@(private)
resolve :: proc(p: ^Parser, idx: u32) -> (num: u32, ok: bool) {
	n := p.nodes[idx]
	if n.kind != .Ref {
		return 0, refuse(p, damaged(.Missing_Reference))
	}
	tick(p) or_return
	if !ref_live(p, n) {
		return 0, refuse(p, damaged(.Missing_Reference))
	}
	return u32(n.i), true
}
