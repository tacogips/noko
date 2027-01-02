package noderun

// Strict JSON reader and canonical writer. Duplicate keys, malformed escapes,
// trailing data and depth over MAX_DEPTH are refused. Numbers keep their source
// spelling, so no conversion can lose precision. Object members are kept in
// byte order of their decoded keys.

import "core:mem"
import "core:slice"
import "core:unicode/utf8"

MAX_DEPTH :: 64

@(private)
Kind :: enum u8 {Null, False, True, Number, Text, Array, Object}

@(private)
Node :: struct {
	kind:    Kind,
	key:     string, // decoded, borrows the document pool
	text:    string, // decoded string or number spelling
	child:   int,    // -1 when none
	sibling: int,    // -1 when none
}

@(private)
Doc :: struct {
	nodes: [dynamic]Node,
	pool:  []u8,
	used:  int,
	a:     mem.Allocator,
}

@(private)
Json_Error :: enum u8 {None, Invalid, Limit, Out_Of_Memory}

@(private)
Member :: struct {
	key:  string,
	node: int,
}

@(private)
Reader :: struct {
	src: []u8,
	at:  int,
	doc: ^Doc,
	max_depth: int,
}

@(private)
json_destroy :: proc(doc: ^Doc) {
	if doc.pool != nil {
		mem.zero_explicit(raw_data(doc.pool), len(doc.pool))
		delete(doc.pool, doc.a)
	}
	if doc.nodes != nil {
		delete(doc.nodes)
	}
	doc^ = {}
}

// Node 0 is the root. On any error the document is released.
@(private)
json_parse :: proc(doc: ^Doc, src: []u8, a: mem.Allocator, max_depth := MAX_DEPTH) -> Json_Error {
	doc^ = {a = a}
	if len(src) == 0 || !utf8.valid_string(string(src)) {
		return .Invalid
	}
	pool, perr := make([]u8, len(src), a)
	if perr != nil {
		return .Out_Of_Memory
	}
	doc.pool = pool
	nodes, nerr := make([dynamic]Node, 0, 16, a)
	if nerr != nil {
		json_destroy(doc)
		return .Out_Of_Memory
	}
	doc.nodes = nodes
	r := Reader{src = src, doc = doc, max_depth = max_depth}
	_, err := read_value(&r, 0)
	if err == .None {
		skip_space(&r)
		if r.at != len(r.src) {
			err = .Invalid
		}
	}
	if err != .None {
		json_destroy(doc)
	}
	return err
}

@(private)
skip_space :: proc(r: ^Reader) {
	for r.at < len(r.src) {
		c := r.src[r.at]
		if c != ' ' && c != '\t' && c != '\n' && c != '\r' {
			return
		}
		r.at += 1
	}
}

@(private)
eat :: proc(r: ^Reader, c: u8) -> bool {
	if r.at < len(r.src) && r.src[r.at] == c {
		r.at += 1
		return true
	}
	return false
}

@(private)
add_node :: proc(r: ^Reader, kind: Kind) -> (int, Json_Error) {
	index := len(r.doc.nodes)
	_, err := append(&r.doc.nodes, Node{kind = kind, child = -1, sibling = -1})
	if err != nil {
		return 0, .Out_Of_Memory
	}
	return index, .None
}

@(private)
read_word :: proc(r: ^Reader, word: string) -> bool {
	if len(r.src) - r.at < len(word) || string(r.src[r.at:r.at + len(word)]) != word {
		return false
	}
	r.at += len(word)
	return true
}

@(private)
read_value :: proc(r: ^Reader, depth: int) -> (index: int, err: Json_Error) {
	skip_space(r)
	if r.at >= len(r.src) {
		return 0, .Invalid
	}
	switch r.src[r.at] {
	case '{':
		return read_container(r, depth + 1, .Object)
	case '[':
		return read_container(r, depth + 1, .Array)
	case '"':
		text := read_string(r) or_return
		index = add_node(r, .Text) or_return
		r.doc.nodes[index].text = text
		return index, .None
	case 'n':
		if !read_word(r, "null") {return 0, .Invalid}
		return add_node(r, .Null)
	case 't':
		if !read_word(r, "true") {return 0, .Invalid}
		return add_node(r, .True)
	case 'f':
		if !read_word(r, "false") {return 0, .Invalid}
		return add_node(r, .False)
	}
	text := read_number(r) or_return
	index = add_node(r, .Number) or_return
	r.doc.nodes[index].text = text
	return index, .None
}

@(private)
digits :: proc(r: ^Reader) -> int {
	n := 0
	for r.at < len(r.src) && r.src[r.at] >= '0' && r.src[r.at] <= '9' {
		r.at += 1
		n += 1
	}
	return n
}

@(private)
keep :: proc(r: ^Reader, data: []u8) -> string {
	// The pool is as long as the source, and decoding never grows bytes.
	start := r.doc.used
	r.doc.used += copy(r.doc.pool[start:], data)
	return string(r.doc.pool[start:r.doc.used])
}

@(private)
read_number :: proc(r: ^Reader) -> (string, Json_Error) {
	start := r.at
	_ = eat(r, '-')
	if !eat(r, '0') && digits(r) == 0 {
		return "", .Invalid
	}
	if eat(r, '.') && digits(r) == 0 {
		return "", .Invalid
	}
	if eat(r, 'e') || eat(r, 'E') {
		if !eat(r, '+') {
			_ = eat(r, '-')
		}
		if digits(r) == 0 {
			return "", .Invalid
		}
	}
	return keep(r, r.src[start:r.at]), .None
}

@(private)
hex4 :: proc(r: ^Reader) -> (rune, bool) {
	if len(r.src) - r.at < 4 {
		return 0, false
	}
	v: rune
	for _ in 0 ..< 4 {
		c := r.src[r.at]
		d: rune
		switch c {
		case '0' ..= '9': d = rune(c - '0')
		case 'a' ..= 'f': d = rune(c - 'a') + 10
		case 'A' ..= 'F': d = rune(c - 'A') + 10
		case: return 0, false
		}
		v = v * 16 + d
		r.at += 1
	}
	return v, true
}

@(private)
read_string :: proc(r: ^Reader) -> (string, Json_Error) {
	r.at += 1
	start := r.doc.used
	for r.at < len(r.src) {
		c := r.src[r.at]
		if c == '"' {
			r.at += 1
			return string(r.doc.pool[start:r.doc.used]), .None
		}
		if c < 0x20 {
			return "", .Invalid
		}
		if c != '\\' {
			r.doc.pool[r.doc.used] = c
			r.doc.used += 1
			r.at += 1
			continue
		}
		r.at += 1
		if r.at >= len(r.src) {
			return "", .Invalid
		}
		e := r.src[r.at]
		r.at += 1
		out: u8
		switch e {
		case '"', '\\', '/': out = e
		case 'b': out = '\b'
		case 'f': out = '\f'
		case 'n': out = '\n'
		case 'r': out = '\r'
		case 't': out = '\t'
		case 'u':
			code, ok := hex4(r)
			if !ok {
				return "", .Invalid
			}
			if code >= 0xDC00 && code <= 0xDFFF {
				return "", .Invalid
			}
			if code >= 0xD800 && code <= 0xDBFF {
				if !eat(r, '\\') || !eat(r, 'u') {
					return "", .Invalid
				}
				low, lok := hex4(r)
				if !lok || low < 0xDC00 || low > 0xDFFF {
					return "", .Invalid
				}
				code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
			}
			bytes, n := utf8.encode_rune(code)
			r.doc.used += copy(r.doc.pool[r.doc.used:], bytes[:n])
			continue
		case:
			return "", .Invalid
		}
		r.doc.pool[r.doc.used] = out
		r.doc.used += 1
	}
	return "", .Invalid
}

@(private)
read_container :: proc(r: ^Reader, depth: int, kind: Kind) -> (index: int, err: Json_Error) {
	if depth > r.max_depth {
		return 0, .Limit
	}
	r.at += 1
	index = add_node(r, kind) or_return
	closing: u8 = '}' if kind == .Object else ']'
	members, merr := make([dynamic]Member, 0, 4, r.doc.a)
	if merr != nil {
		return 0, .Out_Of_Memory
	}
	defer delete(members)
	skip_space(r)
	if eat(r, closing) {
		return index, .None
	}
	for {
		key := ""
		if kind == .Object {
			skip_space(r)
			if r.at >= len(r.src) || r.src[r.at] != '"' {
				return 0, .Invalid
			}
			key = read_string(r) or_return
			skip_space(r)
			if !eat(r, ':') {
				return 0, .Invalid
			}
		}
		child := read_value(r, depth) or_return
		r.doc.nodes[child].key = key
		if _, aerr := append(&members, Member{key, child}); aerr != nil {
			return 0, .Out_Of_Memory
		}
		skip_space(r)
		if eat(r, closing) {
			break
		}
		if !eat(r, ',') {
			return 0, .Invalid
		}
	}
	if kind == .Object {
		slice.sort_by(members[:], proc(x, y: Member) -> bool {return x.key < y.key})
		for k in 1 ..< len(members) {
			if members[k].key == members[k - 1].key {
				return 0, .Invalid
			}
		}
	}
	for k := len(members) - 1; k >= 0; k -= 1 {
		r.doc.nodes[members[k].node].sibling = r.doc.nodes[index].child
		r.doc.nodes[index].child = members[k].node
	}
	return index, .None
}

// A bounded writer. `ok` turns false instead of truncating silently.
@(private)
Out :: struct {
	buf: []u8,
	n:   int,
	ok:  bool,
}

@(private)
put_text :: proc(o: ^Out, s: string) {
	if !o.ok || len(s) > len(o.buf) - o.n {
		o.ok = false
		return
	}
	o.n += copy(o.buf[o.n:], s)
}

@(private)
put_string :: proc(o: ^Out, s: string) {
	HEX := "0123456789abcdef"
	put_text(o, "\"")
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 0x20 && c != '"' && c != '\\' {
			continue
		}
		put_text(o, s[start:i])
		start = i + 1
		switch c {
		case '"': put_text(o, "\\\"")
		case '\\': put_text(o, "\\\\")
		case '\b': put_text(o, "\\b")
		case '\f': put_text(o, "\\f")
		case '\n': put_text(o, "\\n")
		case '\r': put_text(o, "\\r")
		case '\t': put_text(o, "\\t")
		case:
			esc := [6]u8{'\\', 'u', '0', '0', HEX[c >> 4], HEX[c & 15]}
			put_text(o, string(esc[:]))
		}
	}
	put_text(o, s[start:])
	put_text(o, "\"")
}

@(private)
put_value :: proc(o: ^Out, doc: ^Doc, index: int) {
	if !o.ok {
		return
	}
	n := doc.nodes[index]
	switch n.kind {
	case .Null: put_text(o, "null")
	case .False: put_text(o, "false")
	case .True: put_text(o, "true")
	case .Number: put_text(o, n.text)
	case .Text: put_string(o, n.text)
	case .Array, .Object:
		put_text(o, "[" if n.kind == .Array else "{")
		for c := n.child; c >= 0; c = doc.nodes[c].sibling {
			if c != n.child {
				put_text(o, ",")
			}
			if n.kind == .Object {
				put_string(o, doc.nodes[c].key)
				put_text(o, ":")
			}
			put_value(o, doc, c)
		}
		put_text(o, "]" if n.kind == .Array else "}")
	}
}
