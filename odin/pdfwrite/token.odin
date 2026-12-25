package pdfwrite

// The object grammar. A parsed value is a node that points at its exact bytes
// in the input or in a decoded object stream, so numbers and strings can be
// copied without rewriting them. Parsing recurses on syntactic nesting only,
// bounded by MAX_DEPTH. No reference is followed here.

import "core:mem"

Kind :: enum u8 {
	Raw, // number, name, string, hex string, true, false, null
	Ref, // first = object number, count = generation
	Array, // first/count index `kids`
	Dict, // like Array, keys and values alternating
}

Node :: struct {
	kind:  Kind,
	src:   []u8, // Raw only; lifetime: the input or a decoded buffer of the source
	first: u32,
	count: u32,
}

// Marks a reference made by the reader itself to an inherited direct
// dictionary. A parsed generation is at most 65535.
VIRTUAL_GEN :: max(u32)

// Node 0 is always `null`, so a missing value and `null` read the same.
NULL_NODE :: u32(0)

// lifetime: owned by one Source, freed by source_close.
Pool :: struct {
	nodes:   [dynamic]Node,
	kids:    [dynamic]u32,
	pending: [dynamic]u32, // children of the containers being parsed
	budget:  ^Budget,
}

@(private)
pool_init :: proc(p: ^Pool, b: ^Budget, a: mem.Allocator) -> Failure {
	err: mem.Allocator_Error
	p.budget = b
	p.nodes, err = make([dynamic]Node, 0, 64, a)
	if err != nil {
		return no_memory()
	}
	p.kids, err = make([dynamic]u32, 0, 64, a)
	if err != nil {
		return no_memory()
	}
	p.pending, err = make([dynamic]u32, 0, 64, a)
	if err != nil {
		return no_memory()
	}
	_, f := add_node(p, Node{kind = .Raw, src = transmute([]u8)string("null")})
	return f
}

@(private)
pool_destroy :: proc(p: ^Pool) {
	delete(p.nodes)
	delete(p.kids)
	delete(p.pending)
	p^ = {}
}

@(private)
add_node :: proc(p: ^Pool, n: Node) -> (u32, Failure) {
	if !charge(&p.budget.nodes, 1, MAX_NODES) {
		return 0, limited("nodes")
	}
	if !push(&p.nodes, n) {
		return 0, no_memory()
	}
	return u32(len(p.nodes) - 1), nil
}

@(private)
is_space :: proc "contextless" (c: u8) -> bool {
	return c == 0 || c == 9 || c == 10 || c == 12 || c == 13 || c == 32
}

@(private)
is_delimiter :: proc "contextless" (c: u8) -> bool {
	switch c {
	case '(', ')', '<', '>', '[', ']', '{', '}', '/', '%':
		return true
	}
	return false
}

@(private)
is_regular :: proc "contextless" (c: u8) -> bool {
	return !is_space(c) && !is_delimiter(c)
}

@(private)
is_digit :: proc "contextless" (c: u8) -> bool {
	return c >= '0' && c <= '9'
}

// Skips white space and comments.
@(private)
skip_space :: proc "contextless" (buf: []u8, pos: ^int) {
	for pos^ < len(buf) {
		c := buf[pos^]
		if is_space(c) {
			pos^ += 1
		} else if c == '%' {
			for pos^ < len(buf) && buf[pos^] != '\n' && buf[pos^] != '\r' {
				pos^ += 1
			}
		} else {
			return
		}
	}
}

// An unsigned integer of at most 15 digits.
@(private)
read_uint :: proc "contextless" (buf: []u8, pos: ^int) -> (v: u64, ok: bool) {
	start := pos^
	for pos^ < len(buf) && is_digit(buf[pos^]) {
		if pos^ - start >= 15 {
			return 0, false
		}
		v = v * 10 + u64(buf[pos^] - '0')
		pos^ += 1
	}
	return v, pos^ > start
}

// The keyword at pos, followed by a delimiter, white space or the end.
@(private)
take_word :: proc "contextless" (buf: []u8, pos: ^int, word: string) -> bool {
	end := pos^ + len(word)
	if end > len(buf) || string(buf[pos^:end]) != word {
		return false
	}
	if end < len(buf) && is_regular(buf[end]) {
		return false
	}
	pos^ = end
	return true
}

@(private)
valid_number :: proc "contextless" (s: []u8) -> bool {
	digits := false
	for c, i in s {
		switch {
		case is_digit(c):
			digits = true
		case c == '+' || c == '-':
			if i != 0 {
				return false
			}
		case c == '.':
		case:
			return false
		}
	}
	dots := 0
	for c in s {
		if c == '.' {
			dots += 1
		}
	}
	return digits && dots <= 1
}

// Parses one value at pos and returns its node.
@(private)
parse_value :: proc(p: ^Pool, buf: []u8, pos: ^int, depth: int) -> (u32, Failure) {
	if depth > MAX_DEPTH {
		return 0, limited("nesting")
	}
	skip_space(buf, pos)
	if pos^ >= len(buf) {
		return 0, damaged("syntax")
	}
	start := pos^
	c := buf[pos^]
	switch c {
	case '/':
		pos^ += 1
		for pos^ < len(buf) && is_regular(buf[pos^]) {
			pos^ += 1
		}
		return add_node(p, Node{kind = .Raw, src = buf[start:pos^]})
	case '(':
		open := 0
		for pos^ < len(buf) {
			d := buf[pos^]
			pos^ += 1
			if d == '\\' {
				pos^ += 1
			} else if d == '(' {
				open += 1
			} else if d == ')' {
				open -= 1
				if open == 0 {
					return add_node(p, Node{kind = .Raw, src = buf[start:pos^]})
				}
			}
		}
		return 0, damaged("string")
	case '<':
		if pos^ + 1 < len(buf) && buf[pos^ + 1] == '<' {
			pos^ += 2
			return parse_container(p, buf, pos, depth, .Dict)
		}
		pos^ += 1
		for pos^ < len(buf) {
			d := buf[pos^]
			pos^ += 1
			if d == '>' {
				return add_node(p, Node{kind = .Raw, src = buf[start:pos^]})
			}
			if !is_space(d) && hex_value(d) < 0 {
				break
			}
		}
		return 0, damaged("string")
	case '[':
		pos^ += 1
		return parse_container(p, buf, pos, depth, .Array)
	}
	if !is_regular(c) {
		return 0, damaged("syntax")
	}
	for pos^ < len(buf) && is_regular(buf[pos^]) {
		pos^ += 1
	}
	word := string(buf[start:pos^])
	if word == "true" || word == "false" || word == "null" {
		return add_node(p, Node{kind = .Raw, src = buf[start:pos^]})
	}
	if !valid_number(buf[start:pos^]) {
		return 0, damaged("syntax")
	}
	// "N G R" is a reference.
	if is_digit(buf[start]) {
		q := start
		num, ok1 := read_uint(buf, &q)
		if ok1 && q == pos^ {
			skip_space(buf, &q)
			gen, ok2 := read_uint(buf, &q)
			if ok2 {
				skip_space(buf, &q)
				if take_word(buf, &q, "R") {
					if num > u64(max(u32)) || gen > 65535 {
						return 0, damaged("reference")
					}
					pos^ = q
					return add_node(p, Node{kind = .Ref, first = u32(num), count = u32(gen)})
				}
			}
		}
	}
	return add_node(p, Node{kind = .Raw, src = buf[start:pos^]})
}

@(private)
parse_container :: proc(p: ^Pool, buf: []u8, pos: ^int, depth: int, kind: Kind) -> (u32, Failure) {
	mark := len(p.pending)
	for {
		skip_space(buf, pos)
		if pos^ >= len(buf) {
			return 0, damaged("syntax")
		}
		if kind == .Array && buf[pos^] == ']' {
			pos^ += 1
			break
		}
		if kind == .Dict && buf[pos^] == '>' {
			if pos^ + 1 >= len(buf) || buf[pos^ + 1] != '>' {
				return 0, damaged("syntax")
			}
			pos^ += 2
			break
		}
		if kind == .Dict && (len(p.pending) - mark) % 2 == 0 && buf[pos^] != '/' {
			return 0, damaged("dictionary-key")
		}
		child, f := parse_value(p, buf, pos, depth + 1)
		if f != nil {
			return 0, f
		}
		if !push(&p.pending, child) {
			return 0, no_memory()
		}
	}
	count := len(p.pending) - mark
	if kind == .Dict && count % 2 != 0 {
		return 0, damaged("dictionary-key")
	}
	first := len(p.kids)
	if count > 0 {
		if err := reserve(&p.kids, first + count); err != nil {
			return 0, no_memory()
		}
		if _, err := append(&p.kids, ..p.pending[mark:]); err != nil {
			return 0, no_memory()
		}
	}
	resize(&p.pending, mark)
	return add_node(p, Node{kind = kind, first = u32(first), count = u32(count)})
}

@(private)
hex_value :: proc "contextless" (c: u8) -> int {
	switch c {
	case '0' ..= '9':
		return int(c - '0')
	case 'a' ..= 'f':
		return int(c - 'a') + 10
	case 'A' ..= 'F':
		return int(c - 'A') + 10
	}
	return -1
}

// The next decoded byte of a name token without its slash.
@(private)
name_byte :: proc "contextless" (s: []u8, pos: ^int) -> u8 {
	c := s[pos^]
	if c == '#' && pos^ + 2 < len(s) {
		h, l := hex_value(s[pos^ + 1]), hex_value(s[pos^ + 2])
		if h >= 0 && l >= 0 {
			pos^ += 3
			return u8(h * 16 + l)
		}
	}
	pos^ += 1
	return c
}

// Whether `src` is the name `want` (written without the slash).
@(private)
name_is :: proc "contextless" (src: []u8, want: string) -> bool {
	if len(src) == 0 || src[0] != '/' {
		return false
	}
	pos := 1
	for i in 0 ..< len(want) {
		if pos >= len(src) || name_byte(src, &pos) != want[i] {
			return false
		}
	}
	return pos == len(src)
}

// Whether two name tokens spell the same name.
@(private)
names_equal :: proc "contextless" (a, b: []u8) -> bool {
	i, j := 1, 1
	for i < len(a) && j < len(b) {
		if name_byte(a, &i) != name_byte(b, &j) {
			return false
		}
	}
	return i >= len(a) && j >= len(b)
}

@(private)
is_name :: proc "contextless" (p: ^Pool, n: u32) -> bool {
	node := p.nodes[n]
	return node.kind == .Raw && len(node.src) > 0 && node.src[0] == '/'
}

@(private)
is_string :: proc "contextless" (p: ^Pool, n: u32) -> bool {
	node := p.nodes[n]
	if node.kind != .Raw || len(node.src) == 0 {
		return false
	}
	return node.src[0] == '(' || node.src[0] == '<'
}

@(private)
is_null :: proc "contextless" (p: ^Pool, n: u32) -> bool {
	node := p.nodes[n]
	return node.kind == .Raw && string(node.src) == "null"
}

// The value of a dictionary entry, NULL_NODE when absent. The last wins.
@(private)
dict_find :: proc "contextless" (p: ^Pool, dict: u32, key: string) -> u32 {
	d := p.nodes[dict]
	if d.kind != .Dict {
		return NULL_NODE
	}
	for i := int(d.count) - 2; i >= 0; i -= 2 {
		if name_is(p.nodes[p.kids[int(d.first) + i]].src, key) {
			return p.kids[int(d.first) + i + 1]
		}
	}
	return NULL_NODE
}

// An integer token of at most 15 digits.
@(private)
node_int :: proc "contextless" (p: ^Pool, n: u32) -> (v: i64, ok: bool) {
	node := p.nodes[n]
	if node.kind != .Raw || len(node.src) == 0 {
		return 0, false
	}
	pos := 0
	neg := node.src[0] == '-'
	if neg || node.src[0] == '+' {
		pos = 1
	}
	u, good := read_uint(node.src, &pos)
	if !good || pos != len(node.src) {
		return 0, false
	}
	return -i64(u) if neg else i64(u), true
}

// Appends the bytes a literal or hex string denotes.
@(private)
decode_string :: proc(src: []u8, out: ^[dynamic]u8) -> bool {
	if len(src) < 2 {
		return true
	}
	body := src[1:len(src) - 1]
	// The result is never longer than the token body.
	if err := reserve(out, len(out) + len(body) + 1); err != nil {
		return false
	}
	if src[0] == '<' {
		have := -1
		for c in body {
			v := hex_value(c)
			if v < 0 {
				continue
			}
			if have < 0 {
				have = v
			} else {
				append(out, u8(have * 16 + v))
				have = -1
			}
		}
		if have >= 0 {
			append(out, u8(have * 16))
		}
		return true
	}
	i := 0
	for i < len(body) {
		c := body[i]
		i += 1
		if c == '\r' {
			// An unescaped end of line reads as one line feed.
			if i < len(body) && body[i] == '\n' {
				i += 1
			}
			append(out, u8('\n'))
			continue
		}
		if c != '\\' {
			append(out, c)
			continue
		}
		if i >= len(body) {
			break
		}
		e := body[i]
		i += 1
		switch e {
		case 'n':
			append(out, u8('\n'))
		case 'r':
			append(out, u8('\r'))
		case 't':
			append(out, u8('\t'))
		case 'b':
			append(out, u8(8))
		case 'f':
			append(out, u8(12))
		case '\r':
			if i < len(body) && body[i] == '\n' {
				i += 1
			}
		case '\n':
		case '0' ..= '7':
			v := int(e - '0')
			for _ in 0 ..< 2 {
				if i >= len(body) || body[i] < '0' || body[i] > '7' {
					break
				}
				v = v * 8 + int(body[i] - '0')
				i += 1
			}
			append(out, u8(v & 0xFF))
		case:
			append(out, e)
		}
	}
	return true
}
