// Bounded JSON for command stdout schemas and captured child output.
package stdoutprojection

import "core:math"
import "core:strconv"
import "core:unicode/utf8"

MAX_SCHEMA_BYTES :: 65536
MAX_CAPTURE_BYTES :: 4097
MAX_RESULT_BYTES :: 4096
MAX_SOURCE_BYTES :: 1048576

Result :: enum u8 {Invalid, Resource, Success, Too_Large}

@(private)
Kind :: enum u8 {Missing, Object, Array, String, Number, Null, False, True, Key}

@(private)
Index :: distinct u16

// Object children are key nodes whose child is the value. Array children
// are values. Index zero is reserved for a missing member.
@(private)
Node :: struct {
	start, text: u32,
	size: u32,
	child, next: Index,
	kind: Kind,
}

@(private)
Tree :: struct {
	nodes: []Node,
	text: []u8,
	source: string,
	count: int,
	used: int,
	work: ^Budget,
}

@(private)
Budget :: struct {remaining: int, exhausted: bool}

@(private)
charge :: proc(b: ^Budget, cost: int) -> bool {
	if b.exhausted || cost > b.remaining {
		b.exhausted = true
		return false
	}
	b.remaining -= cost
	return true
}

@(private)
text_of :: proc(t: ^Tree, i: Index) -> string {
	n := t.nodes[i]
	if n.kind == .Number {return t.source[n.text:n.text+n.size]}
	return string(t.text[n.text:n.text+n.size])
}

@(private)
member :: proc(t: ^Tree, i: Index, name: string) -> Index {
	for k := t.nodes[i].child; k != 0; k = t.nodes[k].next {
		if t.nodes[k].kind != .Key {return 0}
		key := text_of(t, k)
		if !charge(t.work, 1 + min(len(name), len(key))) {return 0}
		if key == name {return t.nodes[k].child}
		if key > name {break}
	}
	return 0
}

@(private)
Reader :: struct {
	tree: ^Tree,
	at, compact, limit, depth_limit: int,
	schema: bool,
	status: Result,
}

@(private)
peek :: proc(p: ^Reader) -> u8 {
	s := p.tree.source
	return s[p.at] if p.at < len(s) else 0
}

@(private)
space :: proc(p: ^Reader) {
	for {
		switch peek(p) {
		case ' ', '\r', '\n', '\t': p.at += 1
		case: return
		}
	}
}

@(private)
consume :: proc(p: ^Reader, n: int) -> bool {
	return consume_encoded(p, n, n)
}

@(private)
consume_encoded :: proc(p: ^Reader, raw, encoded: int) -> bool {
	p.compact += encoded
	if p.compact > p.limit {
		p.status = .Too_Large
		return false
	}
	p.at += raw
	return true
}

@(private)
take :: proc(p: ^Reader, c: u8) -> bool {
	return peek(p) == c && consume(p, 1)
}

@(private)
hex4 :: proc(s: string) -> (v: rune, ok: bool) {
	if len(s) < 4 {return 0, false}
	for c in transmute([]u8)s[:4] {
		v <<= 4
		switch c {
		case '0' ..= '9': v += rune(c - '0')
		case 'a' ..= 'f': v += rune(c - 'a') + 10
		case 'A' ..= 'F': v += rune(c - 'A') + 10
		case: return 0, false
		}
	}
	return v, true
}

@(private)
escaped :: proc(s: string, at: ^int) -> (rune, bool) {
	if at^ >= len(s) {return 0, false}
	c := s[at^]
	at^ += 1
	switch c {
	case '"', '\\', '/': return rune(c), true
	case 'b': return '\b', true
	case 'f': return '\f', true
	case 'n': return '\n', true
	case 'r': return '\r', true
	case 't': return '\t', true
	case 'u':
		x, ok := hex4(s[at^:])
		if !ok || x >= 0xdc00 && x <= 0xdfff {return 0, false}
		at^ += 4
		if x < 0xd800 || x > 0xdbff {return x, true}
		if len(s)-at^ < 6 || s[at^:at^+2] != `\u` {return 0, false}
		y, low := hex4(s[at^+2:])
		if !low || y < 0xdc00 || y > 0xdfff {return 0, false}
		at^ += 6
		return 0x10000 + ((x-0xd800)<<10) + y-0xdc00, true
	}
	return 0, false
}

@(private)
quoted :: proc(p: ^Reader, i: Index) -> bool {
	t := p.tree
	start, base := p.at, t.used
	encoded := 2
	at := start + 1
	s := t.source
	for at < len(s) {
		c := s[at]
		if c == '"' {
			if !consume_encoded(p, at+1-start, encoded if p.schema else at+1-start) {return false}
			t.nodes[i].text, t.nodes[i].size = u32(base), u32(t.used-base)
			return true
		}
		if c < 32 {break}
		r, width := utf8.decode_rune_in_string(s[at:])
		if width == 1 && r == utf8.RUNE_ERROR {break}
		at += width
		if c == '\\' {
			ok: bool
			r, ok = escaped(s, &at)
			if !ok {break}
		}
		data, size := utf8.encode_rune(r)
		switch r {
		case '"', '\\', '\b', '\t', '\n', '\f', '\r': encoded += 2
		case: encoded += 6 if r < 32 else size
		}
		if size > len(t.text)-t.used {
			p.status = .Too_Large
			return false
		}
		t.used += copy(t.text[t.used:], data[:size])
	}
	p.at = at
	return false
}

@(private)
digits :: proc(s: string, at: ^int) -> bool {
	start := at^
	for at^ < len(s) && s[at^] >= '0' && s[at^] <= '9' {at^ += 1}
	return at^ != start
}

@(private)
number_end :: proc(s: string, start: int) -> (int, bool) {
	at := start
	if at < len(s) && s[at] == '-' {at += 1}
	if at < len(s) && s[at] == '0' {at += 1}
	else if !digits(s, &at) {return at, false}
	if at < len(s) && s[at] == '.' {
		at += 1
		if !digits(s, &at) {return at, false}
	}
	if at < len(s) && (s[at] == 'e' || s[at] == 'E') {
		at += 1
		if at < len(s) && (s[at] == '+' || s[at] == '-') {at += 1}
		if !digits(s, &at) {return at, false}
	}
	return at, true
}

@(private)
number_float :: proc(s: string) -> (f64, bool) {
	v, ok := strconv.parse_f64(s)
	return v, ok && !math.is_inf(v, 0) && !math.is_nan(v)
}

@(private)
add_node :: proc(p: ^Reader, kind: Kind) -> Index {
	t := p.tree
	if t.count == len(t.nodes) {
		p.status = .Too_Large
		return 0
	}
	i := Index(t.count)
	t.count += 1
	t.nodes[i] = {start = u32(p.at), kind = kind}
	return i
}

// Stable merge sort by decoded key. Original order among duplicate keys is
// retained so the last child value wins, including escaped spellings.
@(private)
sort_keys :: proc(t: ^Tree, head: Index, count: int) -> Index {
	if count < 2 {return head}
	mid := head
	for _ in 1 ..< count/2 {mid = t.nodes[mid].next}
	right := t.nodes[mid].next
	t.nodes[mid].next = 0
	left := sort_keys(t, head, count/2)
	right = sort_keys(t, right, count-count/2)
	first: Index
	tail := &first
	for left != 0 && right != 0 {
		a, b := text_of(t, left), text_of(t, right)
		if !charge(t.work, 1 + min(len(a), len(b))) {return 0}
		if a <= b {
			tail^ = left
			left = t.nodes[left].next
		} else {
			tail^ = right
			right = t.nodes[right].next
		}
		tail = &t.nodes[tail^].next
	}
	tail^ = left if left != 0 else right
	return first
}

@(private)
container :: proc(p: ^Reader, i: Index, depth: int) -> bool {
	t := p.tree
	if depth >= p.depth_limit || !consume(p, 1) {return false}
	object := t.nodes[i].kind == .Object
	close: u8 = '}' if object else ']'
	space(p)
	if take(p, close) {return true}
	tail := &t.nodes[i].child
	count := 0
	for {
		entry: Index
		if object {
			if peek(p) != '"' {return false}
			entry = add_node(p, .Key)
			if entry == 0 || !quoted(p, entry) {return false}
			space(p)
			if !take(p, ':') {return false}
			t.nodes[entry].child = value(p, depth+1)
			if t.nodes[entry].child == 0 {return false}
		} else {
			entry = value(p, depth+1)
			if entry == 0 {return false}
		}
		tail^ = entry
		tail = &t.nodes[entry].next
		count += 1
		space(p)
		if take(p, close) {break}
		if !take(p, ',') {return false}
		space(p)
	}
	if !object {return true}
	t.nodes[i].child = sort_keys(t, t.nodes[i].child, count)
	if t.work.exhausted {return false}
	for key := t.nodes[i].child; key != 0; key = t.nodes[key].next {
		for next := t.nodes[key].next; next != 0; next = t.nodes[key].next {
			a, b := text_of(t, key), text_of(t, next)
			if !charge(t.work, 1 + min(len(a), len(b))) {return false}
			if a != b {break}
			if p.schema {
				p.at = int(t.nodes[next].start)
				return false
			}
			t.nodes[key].child = t.nodes[next].child
			t.nodes[key].next = t.nodes[next].next
		}
	}
	return true
}

@(private)
value :: proc(p: ^Reader, depth: int) -> Index {
	space(p)
	t := p.tree
	kind: Kind
	word: string
	switch peek(p) {
	case '{': kind = .Object
	case '[': kind = .Array
	case '"': kind = .String
	case 't': kind, word = .True, "true"
	case 'f': kind, word = .False, "false"
	case 'n': kind, word = .Null, "null"
	case: kind = .Number
	}
	i := add_node(p, kind)
	if i == 0 {return 0}
	#partial switch kind {
	case .Object, .Array: if !container(p, i, depth) {return 0}
	case .String: if !quoted(p, i) {return 0}
	case .True, .False, .Null:
		if len(word) > len(t.source)-p.at || t.source[p.at:p.at+len(word)] != word ||
			!consume(p, len(word)) {return 0}
	case .Number:
		start := p.at
		end, ok := number_end(t.source, start)
		if !ok || !charge(t.work, end-start) {return 0}
		spelling := t.source[start:end]
		if _, finite := number_float(spelling); !finite {return 0}
		encoded := end-start
		if p.schema {
			buf: [32]u8
			w := Writer{dst = buf[:], ok = true}
			put_number(&w, spelling)
			if !w.ok {p.status = .Resource; return 0}
			encoded = w.n
		}
		if !consume_encoded(p, end-start, encoded) {return 0}
		t.nodes[i].text, t.nodes[i].size = u32(start), u32(end-start)
	case: return 0
	}
	return i
}

@(private)
read :: proc(t: ^Tree, schema: bool) -> (Index, Result, int) {
	t.used, t.count = 0, 1
	// serde_json permits 127 nested containers. Plan input has its own
	// shallower tape bound, also enforced before this reader runs.
	p := Reader{tree = t, schema = schema, limit = MAX_CAPTURE_BYTES, depth_limit = 127}
	if schema {p.limit, p.depth_limit = MAX_SCHEMA_BYTES, 129}
	root := value(&p, 0)
	if t.work.exhausted {return 0, .Resource, p.at}
	space(&p)
	if root == 0 || p.at != len(t.source) {return 0, p.status, p.at}
	return root, .Success, 0
}
