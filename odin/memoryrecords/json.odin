// One strict canonical JSON codec. Parsing fills fixed caller-allocated
// buffers, so there is no unbounded growth. Canonical text is compact UTF-8,
// object keys sort by decoded bytes at every depth, arrays keep their order and
// only signed 64 bit integers are numbers. Canonical text is never longer than
// its source.
package memoryrecords

import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

MAX_JSON_BYTES :: 1_000_000
MAX_JSON_DEPTH :: 64
MAX_JSON_VALUES :: 100_000

Json_Error :: enum u8 {
	None,
	Invalid,
	Resource,
}

Json_Kind :: enum u8 {
	Null,
	Boolean,
	Integer,
	String,
	Array,
	Object,
}

// key and text are ranges of Doc.strs. text holds the decoded bytes of a
// string and the canonical token of null, a boolean or an integer. Children
// form a list through next. Index zero is the root and never a child.
Json_Node :: struct {
	kind:    Json_Kind,
	key_lo:  i32,
	key_hi:  i32,
	text_lo: i32,
	text_hi: i32,
	first:   i32,
	next:    i32,
}

Doc :: struct {
	nodes:     []Json_Node,
	count:     int,
	strs:      []u8,
	used:      int,
	allocator: mem.Allocator,
}

@(private)
Parser :: struct {
	src:       string,
	pos:       int,
	doc:       ^Doc,
	max_depth: int,
}

destroy_doc :: proc(doc: ^Doc) {
	delete(doc.nodes, doc.allocator)
	delete(doc.strs, doc.allocator)
	doc^ = {}
}

// Parse exactly one value and nothing after it.
parse_json :: proc(src: string, allocator := context.allocator) -> (doc: Doc, err: Json_Error) {
	return parse_bounded(src, MAX_JSON_BYTES, MAX_JSON_DEPTH, MAX_JSON_VALUES, allocator)
}

// A stored envelope wraps one payload, so it has its own ceilings.
@(private)
parse_bounded :: proc(src: string, max_bytes, max_depth, max_values: int, allocator: mem.Allocator) -> (doc: Doc, err: Json_Error) {
	if len(src) < 1 || len(src) > max_bytes || !utf8.valid_string(src) {
		return {}, .Invalid
	}
	doc.allocator = allocator
	nodes, nerr := make([]Json_Node, min(len(src), max_values), allocator)
	if nerr != nil {
		return {}, .Resource
	}
	doc.nodes = nodes
	strs, serr := make([]u8, 2 * len(src), allocator)
	if serr != nil {
		destroy_doc(&doc)
		return {}, .Resource
	}
	doc.strs = strs
	p := Parser{src = src, doc = &doc, max_depth = max_depth}
	_, ok := parse_value(&p, 1)
	skip_space(&p)
	if !ok || p.pos != len(src) {
		destroy_doc(&doc)
		return {}, .Invalid
	}
	return doc, .None
}

doc_key :: proc(doc: ^Doc, i: i32) -> string {
	n := doc.nodes[i]
	return string(doc.strs[n.key_lo:n.key_hi])
}

doc_text :: proc(doc: ^Doc, i: i32) -> string {
	n := doc.nodes[i]
	return string(doc.strs[n.text_lo:n.text_hi])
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
keep :: proc(p: ^Parser, s: string) -> (lo, hi: i32, ok: bool) {
	if len(s) > len(p.doc.strs) - p.doc.used {
		return 0, 0, false
	}
	lo = i32(p.doc.used)
	p.doc.used += copy(p.doc.strs[p.doc.used:], s)
	return lo, i32(p.doc.used), true
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> (index: i32, ok: bool) {
	skip_space(p)
	if depth > p.max_depth || p.pos >= len(p.src) || p.doc.count >= len(p.doc.nodes) {
		return 0, false
	}
	index = i32(p.doc.count)
	p.doc.count += 1
	node: Json_Node
	switch p.src[p.pos] {
	case '{', '[':
		object := p.src[p.pos] == '{'
		node.kind = .Object if object else .Array
		closing: u8 = '}' if object else ']'
		p.pos += 1
		last: i32
		if !eat(p, closing) {
			for {
				key_lo, key_hi: i32
				if object {
					skip_space(p)
					key_lo, key_hi = parse_string(p) or_return
					if !eat(p, ':') {
						return 0, false
					}
				}
				child := parse_value(p, depth + 1) or_return
				p.doc.nodes[child].key_lo = key_lo
				p.doc.nodes[child].key_hi = key_hi
				if last == 0 {
					node.first = child
				} else {
					p.doc.nodes[last].next = child
				}
				last = child
				if eat(p, closing) {
					break
				}
				if !eat(p, ',') {
					return 0, false
				}
			}
		}
	case '"':
		node.kind = .String
		node.text_lo, node.text_hi = parse_string(p) or_return
	case 'n', 't', 'f':
		rest := p.src[p.pos:]
		word := ""
		if strings.has_prefix(rest, "null") {
			node.kind, word = .Null, "null"
		} else if strings.has_prefix(rest, "true") {
			node.kind, word = .Boolean, "true"
		} else if strings.has_prefix(rest, "false") {
			node.kind, word = .Boolean, "false"
		} else {
			return 0, false
		}
		p.pos += len(word)
		node.text_lo, node.text_hi = keep(p, word) or_return
	case '-', '0' ..= '9':
		node.kind = .Integer
		node.text_lo, node.text_hi = parse_integer(p) or_return
	case:
		return 0, false
	}
	p.doc.nodes[index] = node
	return index, true
}

@(private)
parse_integer :: proc(p: ^Parser) -> (lo, hi: i32, ok: bool) {
	start := p.pos
	negative := p.src[p.pos] == '-'
	if negative {
		p.pos += 1
	}
	digits := p.pos
	magnitude: u64
	limit := u64(max(i64)) + (1 if negative else 0)
	for p.pos < len(p.src) && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
		d := u64(p.src[p.pos] - '0')
		if magnitude > (limit - d) / 10 {
			return 0, 0, false
		}
		magnitude = magnitude * 10 + d
		p.pos += 1
	}
	if p.pos == digits || (p.pos - digits > 1 && p.src[digits] == '0') {
		return 0, 0, false
	}
	if p.pos < len(p.src) {
		switch p.src[p.pos] {
		case '.', 'e', 'E':
			return 0, 0, false
		}
	}
	// Minus zero and zero share one spelling.
	if magnitude == 0 {
		return keep(p, "0")
	}
	return keep(p, p.src[start:p.pos])
}

@(private)
hex4 :: proc(p: ^Parser) -> (value: rune, ok: bool) {
	if len(p.src) - p.pos < 4 {
		return 0, false
	}
	for _ in 0 ..< 4 {
		c := p.src[p.pos]
		p.pos += 1
		switch c {
		case '0' ..= '9':
			value = value * 16 + rune(c - '0')
		case 'a' ..= 'f':
			value = value * 16 + rune(c - 'a' + 10)
		case 'A' ..= 'F':
			value = value * 16 + rune(c - 'A' + 10)
		case:
			return 0, false
		}
	}
	return value, true
}

// Decode one string into Doc.strs.
@(private)
parse_string :: proc(p: ^Parser) -> (lo, hi: i32, ok: bool) {
	if p.pos >= len(p.src) || p.src[p.pos] != '"' {
		return 0, 0, false
	}
	p.pos += 1
	lo = i32(p.doc.used)
	for p.pos < len(p.src) {
		c := p.src[p.pos]
		p.pos += 1
		if c == '"' {
			return lo, i32(p.doc.used), true
		}
		if c < 0x20 {
			return 0, 0, false
		}
		if c != '\\' {
			keep(p, p.src[p.pos - 1:p.pos]) or_return
			continue
		}
		if p.pos >= len(p.src) {
			return 0, 0, false
		}
		escape := p.src[p.pos]
		p.pos += 1
		plain := ""
		switch escape {
		case '"':
			plain = "\""
		case '\\':
			plain = "\\"
		case '/':
			plain = "/"
		case 'b':
			plain = "\b"
		case 'f':
			plain = "\f"
		case 'n':
			plain = "\n"
		case 'r':
			plain = "\r"
		case 't':
			plain = "\t"
		case 'u':
			r := hex4(p) or_return
			if r >= 0xd800 && r <= 0xdbff {
				if !strings.has_prefix(p.src[p.pos:], "\\u") {
					return 0, 0, false
				}
				p.pos += 2
				low := hex4(p) or_return
				if low < 0xdc00 || low > 0xdfff {
					return 0, 0, false
				}
				r = 0x10000 + ((r - 0xd800) << 10) + (low - 0xdc00)
			} else if r >= 0xdc00 && r <= 0xdfff {
				return 0, 0, false
			}
			bytes, n := utf8.encode_rune(r)
			keep(p, string(bytes[:n])) or_return
			continue
		case:
			return 0, 0, false
		}
		keep(p, plain) or_return
	}
	return 0, 0, false
}

// The one string escaping rule used for every output.
write_string :: proc(b: ^strings.Builder, s: string) {
	HEX := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"':
			strings.write_string(b, "\\\"")
		case '\\':
			strings.write_string(b, "\\\\")
		case '\b':
			strings.write_string(b, "\\b")
		case '\f':
			strings.write_string(b, "\\f")
		case '\n':
			strings.write_string(b, "\\n")
		case '\r':
			strings.write_string(b, "\\r")
		case '\t':
			strings.write_string(b, "\\t")
		case:
			if c < 0x20 {
				strings.write_string(b, "\\u00")
				strings.write_byte(b, HEX[c >> 4])
				strings.write_byte(b, HEX[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private)
Sort_Context :: struct {
	doc: ^Doc,
}

// Emit node i. scratch is a shared stack for object member order. A repeated
// decoded key refuses the document.
@(private)
emit :: proc(doc: ^Doc, i: i32, b: ^strings.Builder, scratch: []i32, top: int) -> bool {
	node := doc.nodes[i]
	switch node.kind {
	case .Null, .Boolean, .Integer:
		strings.write_string(b, doc_text(doc, i))
	case .String:
		write_string(b, doc_text(doc, i))
	case .Array:
		strings.write_byte(b, '[')
		for child := node.first; child != 0; child = doc.nodes[child].next {
			if child != node.first {
				strings.write_byte(b, ',')
			}
			emit(doc, child, b, scratch, top) or_return
		}
		strings.write_byte(b, ']')
	case .Object:
		end := top
		for child := node.first; child != 0; child = doc.nodes[child].next {
			scratch[end] = child
			end += 1
		}
		members := scratch[top:end]
		ctx := Sort_Context{doc}
		slice.sort_by_with_data(members, proc(x, y: i32, data: rawptr) -> bool {
				d := (^Sort_Context)(data).doc
				return doc_key(d, x) < doc_key(d, y)
			}, &ctx)
		strings.write_byte(b, '{')
		for child, k in members {
			if k > 0 {
				if doc_key(doc, members[k - 1]) == doc_key(doc, child) {
					return false
				}
				strings.write_byte(b, ',')
			}
			write_string(b, doc_key(doc, child))
			strings.write_byte(b, ':')
			emit(doc, child, b, scratch, end) or_return
		}
		strings.write_byte(b, '}')
	}
	return true
}

// The canonical spelling of one value. The caller owns the result.
canonicalize :: proc(src: string, allocator := context.allocator) -> (out: string, err: Json_Error) {
	doc := parse_json(src, allocator) or_return
	defer destroy_doc(&doc)
	scratch, serr := make([]i32, doc.count, allocator)
	if serr != nil {
		return "", .Resource
	}
	defer delete(scratch, allocator)
	// Canonical text never exceeds the source, so the buffer never grows.
	buf, berr := make([]u8, len(src), allocator)
	if berr != nil {
		return "", .Resource
	}
	b := strings.builder_from_bytes(buf)
	if !emit(&doc, 0, &b, scratch, 0) {
		delete(buf, allocator)
		return "", .Invalid
	}
	n := strings.builder_len(b)
	result, rerr := strings.clone(string(buf[:n]), allocator)
	delete(buf, allocator)
	if rerr != nil {
		return "", .Resource
	}
	return result, .None
}

// Decode a stored string list. Entries borrow doc.
string_list :: proc(doc: ^Doc, allocator := context.allocator) -> (out: []string, err: Json_Error) {
	if doc.nodes[0].kind != .Array {
		return nil, .Invalid
	}
	n := 0
	for child := doc.nodes[0].first; child != 0; child = doc.nodes[child].next {
		if doc.nodes[child].kind != .String {
			return nil, .Invalid
		}
		n += 1
	}
	list, lerr := make([]string, n, allocator)
	if lerr != nil {
		return nil, .Resource
	}
	k := 0
	for child := doc.nodes[0].first; child != 0; child = doc.nodes[child].next {
		list[k] = doc_text(doc, child)
		k += 1
	}
	return list, .None
}

// Decode a stored list of positive record IDs.
id_list :: proc(doc: ^Doc, allocator := context.allocator) -> (out: []i64, err: Json_Error) {
	if doc.nodes[0].kind != .Array {
		return nil, .Invalid
	}
	n := 0
	for child := doc.nodes[0].first; child != 0; child = doc.nodes[child].next {
		if doc.nodes[child].kind != .Integer {
			return nil, .Invalid
		}
		n += 1
	}
	list, lerr := make([]i64, n, allocator)
	if lerr != nil {
		return nil, .Resource
	}
	k := 0
	for child := doc.nodes[0].first; child != 0; child = doc.nodes[child].next {
		value, ok := parse_positive(doc_text(doc, child))
		if !ok {
			delete(list, allocator)
			return nil, .Invalid
		}
		list[k] = value
		k += 1
	}
	return list, .None
}
