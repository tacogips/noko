package callstep

// A small bounded JSON reader for call inputs. It rejects duplicate decoded
// keys at every depth, lossy numbers, NUL, lone surrogates, trailing data and
// excess nesting. Nodes and decoded text live in caller storage.

import "core:unicode/utf8"

MAX_DEPTH :: 32
MAX_NODES :: 4096

Kind :: enum u8 {Null, Bool, Number, String, Array, Object}

// first and next are node indexes. Zero means none because node zero is unused.
Node :: struct {
	kind:        Kind,
	key, text:   string,
	first, next: u32,
}

Json_Error :: enum u8 {None, Invalid, Duplicate_Key, Depth, Count, Number}

@(private)
Reader :: struct {
	src:          []u8,
	pos:          int,
	nodes:        []Node,
	count:        int,
	pool:         []u8,
	used:         int,
	err:          Json_Error,
}

@(private)
fail :: proc(r: ^Reader, e: Json_Error) -> bool {
	if r.err == .None {r.err = e}
	return false
}

@(private)
space :: proc(r: ^Reader) {
	for r.pos < len(r.src) {
		switch r.src[r.pos] {
		case ' ', '\t', '\n', '\r': r.pos += 1
		case: return
		}
	}
}

@(private)
take :: proc(r: ^Reader, c: u8) -> bool {
	if r.pos < len(r.src) && r.src[r.pos] == c {
		r.pos += 1
		return true
	}
	return false
}

@(private)
put_bytes :: proc(r: ^Reader, b: []u8) -> bool {
	if len(b) > len(r.pool) - r.used {return fail(r, .Count)}
	copy(r.pool[r.used:], b)
	r.used += len(b)
	return true
}

@(private)
hex4 :: proc(r: ^Reader) -> (v: rune, ok: bool) {
	if r.pos > len(r.src) - 4 {return 0, false}
	for c in r.src[r.pos:r.pos + 4] {
		switch c {
		case '0' ..= '9': v = v * 16 + rune(c - '0')
		case 'a' ..= 'f': v = v * 16 + rune(c - 'a' + 10)
		case 'A' ..= 'F': v = v * 16 + rune(c - 'A' + 10)
		case: return 0, false
		}
	}
	r.pos += 4
	return v, true
}

@(private)
read_string :: proc(r: ^Reader) -> (string, bool) {
	if !take(r, '"') {return "", fail(r, .Invalid)}
	start := r.used
	for {
		if r.pos >= len(r.src) {return "", fail(r, .Invalid)}
		c := r.src[r.pos]
		r.pos += 1
		if c == '"' {return string(r.pool[start:r.used]), true}
		if c < 0x20 {return "", fail(r, .Invalid)}
		if c != '\\' {
			if !put_bytes(r, r.src[r.pos - 1:r.pos]) {return "", false}
			continue
		}
		if r.pos >= len(r.src) {return "", fail(r, .Invalid)}
		escape := r.src[r.pos]
		r.pos += 1
		out: u8
		switch escape {
		case '"', '\\', '/': out = escape
		case 'b': out = '\b'
		case 'f': out = '\f'
		case 'n': out = '\n'
		case 'r': out = '\r'
		case 't': out = '\t'
		case 'u':
			v, ok := hex4(r)
			if !ok {return "", fail(r, .Invalid)}
			if v >= 0xd800 && v <= 0xdbff {
				if !take(r, '\\') || !take(r, 'u') {return "", fail(r, .Invalid)}
				low, lok := hex4(r)
				if !lok || low < 0xdc00 || low > 0xdfff {return "", fail(r, .Invalid)}
				v = 0x10000 + (v - 0xd800) * 0x400 + (low - 0xdc00)
			} else if v >= 0xdc00 && v <= 0xdfff {
				return "", fail(r, .Invalid)
			}
			if v == 0 {return "", fail(r, .Invalid)}
			encoded, n := utf8.encode_rune(v)
			if !put_bytes(r, encoded[:n]) {return "", false}
			continue
		case: return "", fail(r, .Invalid)
		}
		one := [1]u8{out}
		if !put_bytes(r, one[:]) {return "", false}
	}
}

@(private)
digits :: proc(r: ^Reader) -> int {
	start := r.pos
	for r.pos < len(r.src) && r.src[r.pos] >= '0' && r.src[r.pos] <= '9' {r.pos += 1}
	return r.pos - start
}

// Integers stay within the exact binary64 range. Decimals keep at most fifteen
// significant digits and a small exponent, so no consumer loses precision.
@(private)
read_number :: proc(r: ^Reader) -> (string, bool) {
	start := r.pos
	_ = take(r, '-')
	whole := r.pos
	n := digits(r)
	if n == 0 || (n > 1 && r.src[whole] == '0') {return "", fail(r, .Invalid)}
	integral := true
	if take(r, '.') {
		integral = false
		if digits(r) == 0 {return "", fail(r, .Invalid)}
	}
	mantissa_end := r.pos
	exponent := 0
	if take(r, 'e') || take(r, 'E') {
		integral = false
		if !take(r, '+') {_ = take(r, '-')}
		at := r.pos
		if digits(r) == 0 {return "", fail(r, .Invalid)}
		for c in r.src[at:r.pos] {
			exponent = exponent * 10 + int(c - '0')
			if exponent > 300 {return "", fail(r, .Number)}
		}
	}
	significant := 0
	value: u64
	for c in r.src[whole:mantissa_end] {
		if c == '.' || (significant == 0 && c == '0') {continue}
		significant += 1
		if significant > 16 {return "", fail(r, .Number)}
		value = value * 10 + u64(c - '0')
	}
	if integral ? value > 9_007_199_254_740_991 : significant > 15 {return "", fail(r, .Number)}
	at := r.used
	if !put_bytes(r, r.src[start:r.pos]) {return "", false}
	return string(r.pool[at:r.used]), true
}

@(private)
word :: proc(r: ^Reader, w: string) -> bool {
	if len(w) > len(r.src) - r.pos || string(r.src[r.pos:r.pos + len(w)]) != w {return fail(r, .Invalid)}
	r.pos += len(w)
	return true
}

@(private)
read_value :: proc(r: ^Reader, depth: int) -> (u32, bool) {
	if r.count >= len(r.nodes) {return 0, fail(r, .Count)}
	index := u32(r.count)
	r.count += 1
	node := &r.nodes[index]
	node^ = {}
	space(r)
	if r.pos >= len(r.src) {return 0, fail(r, .Invalid)}
	switch r.src[r.pos] {
	case '{', '[':
		if depth >= MAX_DEPTH {return 0, fail(r, .Depth)}
		object := r.src[r.pos] == '{'
		close: u8 = '}' if object else ']'
		node.kind = .Object if object else .Array
		r.pos += 1
		space(r)
		if take(r, close) {return index, true}
		last: u32
		for {
			key := ""
			if object {
				space(r)
				k, ok := read_string(r)
				if !ok {return 0, false}
				key = k
				for at := node.first; at != 0; at = r.nodes[at].next {
					if r.nodes[at].key == key {return 0, fail(r, .Duplicate_Key)}
				}
				space(r)
				if !take(r, ':') {return 0, fail(r, .Invalid)}
			}
			child, ok := read_value(r, depth + 1)
			if !ok {return 0, false}
			r.nodes[child].key = key
			if last == 0 {node.first = child} else {r.nodes[last].next = child}
			last = child
			space(r)
			if take(r, close) {return index, true}
			if !take(r, ',') {return 0, fail(r, .Invalid)}
		}
	case '"':
		node.kind = .String
		s, ok := read_string(r)
		node.text = s
		return index, ok
	case 't':
		node.kind, node.text = .Bool, "true"
		return index, word(r, "true")
	case 'f':
		node.kind, node.text = .Bool, "false"
		return index, word(r, "false")
	case 'n':
		node.kind, node.text = .Null, "null"
		return index, word(r, "null")
	case:
		node.kind = .Number
		s, ok := read_number(r)
		node.text = s
		return index, ok
	}
}

// Read one complete document. Nodes are appended after any earlier document.
@(private)
read_document :: proc(r: ^Reader, src: []u8) -> (u32, bool) {
	if !utf8.valid_string(string(src)) {return 0, fail(r, .Invalid)}
	r.src, r.pos = src, 0
	root, ok := read_value(r, 0)
	if !ok {return 0, false}
	space(r)
	if r.pos != len(r.src) {return 0, fail(r, .Invalid)}
	return root, true
}

@(private)
Writer :: struct {
	out:  []u8,
	used: int,
}

@(private)
write :: proc(w: ^Writer, s: string) -> bool {
	if len(s) > len(w.out) - w.used {return false}
	copy(w.out[w.used:], s)
	w.used += len(s)
	return true
}

@(private)
write_string :: proc(w: ^Writer, s: string) -> bool {
	hex := "0123456789abcdef"
	write(w, `"`) or_return
	for c, i in transmute([]u8)s {
		switch c {
		case '"': write(w, `\"`) or_return
		case '\\': write(w, `\\`) or_return
		case '\b': write(w, `\b`) or_return
		case '\f': write(w, `\f`) or_return
		case '\n': write(w, `\n`) or_return
		case '\r': write(w, `\r`) or_return
		case '\t': write(w, `\t`) or_return
		case:
			if c < 0x20 {
				escaped := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}
				write(w, string(escaped[:])) or_return
			} else {
				write(w, s[i:i + 1]) or_return
			}
		}
	}
	return write(w, `"`)
}

// Compact text with object keys in byte order at every depth.
@(private)
write_value :: proc(w: ^Writer, nodes: []Node, index: u32) -> bool {
	node := nodes[index]
	switch node.kind {
	case .Null, .Bool, .Number: return write(w, node.text)
	case .String: return write_string(w, node.text)
	case .Array:
		write(w, "[") or_return
		for at := node.first; at != 0; at = nodes[at].next {
			if at != node.first {write(w, ",") or_return}
			write_value(w, nodes, at) or_return
		}
		return write(w, "]")
	case .Object:
		write(w, "{") or_return
		previous: u32
		for {
			best: u32
			for at := node.first; at != 0; at = nodes[at].next {
				if previous != 0 && nodes[at].key <= nodes[previous].key {continue}
				if best == 0 || nodes[at].key < nodes[best].key {best = at}
			}
			if best == 0 {break}
			if previous != 0 {write(w, ",") or_return}
			write_string(w, nodes[best].key) or_return
			write(w, ":") or_return
			write_value(w, nodes, best) or_return
			previous = best
		}
		return write(w, "}")
	}
	return false
}
