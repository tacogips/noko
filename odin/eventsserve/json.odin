package eventsserve

// A strict bounded JSON reader and a canonical writer with sorted keys.
// Number tokens are kept as text, so a payload is never rounded.

import "base:runtime"
import "core:slice"
import "core:unicode/utf8"

MAX_DEPTH :: 32
// events.json nests rule templates one level below the document.
MAX_CONFIG_DEPTH :: 64
MAX_NODES :: 1 << 16
MAX_MEMBERS :: 4096

Kind :: enum u8 {
	Null,
	False,
	True,
	Number,
	String,
	Array,
	Object,
}

// Node 0 is the root, so a zero index means no child and no sibling.
Node :: struct {
	kind:    Kind,
	key:     string, // decoded member name
	text:    string, // decoded string, or the number token
	first:   int,
	sibling: int,
	count:   int,
}

// Strings borrow from the source bytes or from text, so the source must
// outlive the document.
Doc :: struct {
	nodes:     [dynamic]Node,
	text:      []u8,
	written:   int,
	src:       []u8,
	at:        int,
	max_depth: int,
	max_nodes: int,
	allocator: runtime.Allocator,
}

destroy :: proc(d: ^Doc) {
	delete(d.nodes)
	delete(d.text, d.allocator)
	d^ = {}
}

@(private)
skip_space :: proc(d: ^Doc) {
	for d.at < len(d.src) {
		switch d.src[d.at] {
		case ' ', '\t', '\n', '\r':
			d.at += 1
		case:
			return
		}
	}
}

@(private)
peek :: proc(d: ^Doc) -> u8 {
	return d.src[d.at] if d.at < len(d.src) else 0
}

@(private)
hex4 :: proc(d: ^Doc) -> (value: rune, ok: bool) {
	if d.at + 4 > len(d.src) {
		return 0, false
	}
	for _ in 0 ..< 4 {
		c := d.src[d.at]
		d.at += 1
		switch c {
		case '0' ..= '9':
			value = value * 16 + rune(c - '0')
		case 'a' ..= 'f':
			value = value * 16 + rune(c - 'a') + 10
		case 'A' ..= 'F':
			value = value * 16 + rune(c - 'A') + 10
		case:
			return 0, false
		}
	}
	return value, true
}

@(private)
store_byte :: proc(d: ^Doc, b: u8) {
	d.text[d.written] = b
	d.written += 1
}

@(private)
parse_escape :: proc(d: ^Doc) -> bool {
	e := peek(d)
	d.at += 1
	switch e {
	case '"', '\\', '/':
		store_byte(d, e)
	case 'b':
		store_byte(d, '\b')
	case 'f':
		store_byte(d, '\f')
	case 'n':
		store_byte(d, '\n')
	case 'r':
		store_byte(d, '\r')
	case 't':
		store_byte(d, '\t')
	case 'u':
		r := hex4(d) or_return
		if r >= 0xD800 && r <= 0xDFFF {
			if r >= 0xDC00 || d.at + 2 > len(d.src) || d.src[d.at] != '\\' || d.src[d.at + 1] != 'u' {
				return false
			}
			d.at += 2
			low := hex4(d) or_return
			if low < 0xDC00 || low > 0xDFFF {
				return false
			}
			r = 0x10000 + (r - 0xD800) << 10 + (low - 0xDC00)
		}
		bytes, width := utf8.encode_rune(r)
		d.written += copy(d.text[d.written:], bytes[:width])
	case:
		return false
	}
	return true
}

@(private)
parse_string :: proc(d: ^Doc) -> (out: string, ok: bool) {
	if peek(d) != '"' {
		return "", false
	}
	d.at += 1
	start := d.written
	for d.at < len(d.src) {
		c := d.src[d.at]
		d.at += 1
		switch {
		case c == '"':
			return string(d.text[start:d.written]), true
		case c < 0x20:
			return "", false
		case c == '\\':
			parse_escape(d) or_return
		case:
			store_byte(d, c)
		}
	}
	return "", false
}

@(private)
digits :: proc(d: ^Doc) -> int {
	n := 0
	for peek(d) >= '0' && peek(d) <= '9' {
		d.at += 1
		n += 1
	}
	return n
}

@(private)
parse_number :: proc(d: ^Doc) -> bool {
	if peek(d) == '-' {
		d.at += 1
	}
	if peek(d) == '0' {
		d.at += 1
	} else if digits(d) == 0 {
		return false
	}
	if peek(d) == '.' {
		d.at += 1
		if digits(d) == 0 {
			return false
		}
	}
	if peek(d) == 'e' || peek(d) == 'E' {
		d.at += 1
		if peek(d) == '+' || peek(d) == '-' {
			d.at += 1
		}
		if digits(d) == 0 {
			return false
		}
	}
	return true
}

@(private)
literal :: proc(d: ^Doc, word: string) -> bool {
	if d.at + len(word) > len(d.src) || string(d.src[d.at:d.at + len(word)]) != word {
		return false
	}
	d.at += len(word)
	return true
}

@(private)
parse_value :: proc(d: ^Doc, depth: int) -> (index: int, ok: bool) {
	skip_space(d)
	if len(d.nodes) >= d.max_nodes {
		return 0, false
	}
	index = len(d.nodes)
	if _, err := append(&d.nodes, Node{}); err != nil {
		return 0, false
	}
	switch peek(d) {
	case '"':
		text := parse_string(d) or_return
		d.nodes[index].kind = .String
		d.nodes[index].text = text
	case '{', '[':
		if depth >= d.max_depth {
			return 0, false
		}
		object := peek(d) == '{'
		d.nodes[index].kind = .Object if object else .Array
		close: u8 = '}' if object else ']'
		d.at += 1
		skip_space(d)
		last := 0
		for peek(d) != close {
			if last != 0 {
				if peek(d) != ',' {
					return 0, false
				}
				d.at += 1
				skip_space(d)
			}
			key := ""
			if object {
				key = parse_string(d) or_return
				skip_space(d)
				if peek(d) != ':' || d.nodes[index].count >= MAX_MEMBERS {
					return 0, false
				}
				d.at += 1
				if _, repeated := member(d, index, key); repeated {
					return 0, false
				}
			}
			child := parse_value(d, depth + 1) or_return
			d.nodes[child].key = key
			if last == 0 {
				d.nodes[index].first = child
			} else {
				d.nodes[last].sibling = child
			}
			last = child
			d.nodes[index].count += 1
			skip_space(d)
		}
		d.at += 1
	case 't':
		literal(d, "true") or_return
		d.nodes[index].kind = .True
	case 'f':
		literal(d, "false") or_return
		d.nodes[index].kind = .False
	case 'n':
		literal(d, "null") or_return
	case:
		start := d.at
		parse_number(d) or_return
		d.nodes[index].kind = .Number
		d.nodes[index].text = string(d.src[start:d.at])
	}
	return index, true
}

// The caller releases a successful document with destroy. A failed parse
// releases everything itself. Every document from outside takes MAX_NODES; only
// the receipt log reader, whose lines wrap an admitted payload, raises it.
parse :: proc(data: []u8, allocator: runtime.Allocator, max_depth := MAX_DEPTH, max_nodes := MAX_NODES) -> (d: Doc, ok: bool) {
	if !utf8.valid_string(string(data)) {
		return {}, false
	}
	d.src, d.max_depth, d.max_nodes, d.allocator = data, max_depth, max_nodes, allocator
	nodes, nodes_err := make([dynamic]Node, 0, 32, allocator)
	d.nodes = nodes
	text, text_err := make([]u8, len(data), allocator)
	d.text = text
	if nodes_err != nil || text_err != nil {
		destroy(&d)
		return {}, false
	}
	_, ok = parse_value(&d, 0)
	skip_space(&d)
	if !ok || d.at != len(data) {
		destroy(&d)
		return {}, false
	}
	return d, true
}

member :: proc(d: ^Doc, object: int, key: string) -> (int, bool) {
	if d.nodes[object].kind != .Object {
		return 0, false
	}
	for i := d.nodes[object].first; i != 0; i = d.nodes[i].sibling {
		if d.nodes[i].key == key {
			return i, true
		}
	}
	return 0, false
}

// A member that exists and has the wanted kind.
member_of_kind :: proc(d: ^Doc, object: int, key: string, kind: Kind) -> (int, bool) {
	i, found := member(d, object, key)
	return i, found && d.nodes[i].kind == kind
}

element :: proc(d: ^Doc, array, ordinal: int) -> (int, bool) {
	at := 0
	for i := d.nodes[array].first; i != 0; i = d.nodes[i].sibling {
		if at == ordinal {
			return i, true
		}
		at += 1
	}
	return 0, false
}

// An output that remembers a failed or refused growth. After the first one
// every put does nothing, so a partial text is never taken for a whole one.
Writer :: struct {
	bytes:  [dynamic]u8,
	limit:  int, // bytes accepted at most
	failed: bool,
}

// The bytes belong to allocator.
writer :: proc(allocator: runtime.Allocator, limit := max(int)) -> Writer {
	return {bytes = make([dynamic]u8, allocator), limit = limit}
}

put :: proc(out: ^Writer, text: string) {
	if out.failed {
		return
	}
	// The budget is charged before the buffer grows.
	if len(text) > out.limit - len(out.bytes) {
		out.failed = true
		return
	}
	if _, err := append(&out.bytes, text); err != nil {
		out.failed = true
	}
}

put_quoted :: proc(out: ^Writer, text: string) {
	hex := "0123456789abcdef"
	put(out, `"`)
	// The bytes between two escapes are appended together.
	start := 0
	for i in 0 ..< len(text) {
		b := text[i]
		if b >= 0x20 && b != '"' && b != '\\' {
			continue
		}
		put(out, text[start:i])
		start = i + 1
		switch b {
		case '"':
			put(out, `\"`)
		case '\\':
			put(out, `\\`)
		case '\n':
			put(out, `\n`)
		case '\r':
			put(out, `\r`)
		case '\t':
			put(out, `\t`)
		case '\b':
			put(out, `\b`)
		case '\f':
			put(out, `\f`)
		case:
			code := [2]u8{hex[b >> 4], hex[b & 15]}
			put(out, `\u00`)
			put(out, string(code[:]))
		}
	}
	put(out, text[start:])
	put(out, `"`)
}

@(private)
key_less :: proc(a, b: int, user: rawptr) -> bool {
	d := (^Doc)(user)
	return d.nodes[a].key < d.nodes[b].key
}

render :: proc(d: ^Doc, n: int, out: ^Writer) {
	if out.failed {
		return
	}
	node := d.nodes[n]
	switch node.kind {
	case .Null:
		put(out, "null")
	case .False:
		put(out, "false")
	case .True:
		put(out, "true")
	case .Number:
		put(out, node.text)
	case .String:
		put_quoted(out, node.text)
	case .Array:
		put(out, "[")
		for i := node.first; i != 0; i = d.nodes[i].sibling {
			if i != node.first {
				put(out, ",")
			}
			render(d, i, out)
		}
		put(out, "]")
	case .Object:
		// The capacity is the member count, so no append below grows.
		ids, err := make([dynamic]int, 0, node.count, d.allocator)
		if err != nil {
			out.failed = true
			return
		}
		defer delete(ids)
		for i := node.first; i != 0; i = d.nodes[i].sibling {
			append(&ids, i)
		}
		slice.sort_by_with_data(ids[:], key_less, d)
		put(out, "{")
		for i, at in ids {
			if at != 0 {
				put(out, ",")
			}
			put_quoted(out, d.nodes[i].key)
			put(out, ":")
			render(d, i, out)
		}
		put(out, "}")
	}
}
