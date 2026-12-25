// A bounded JSON reader that keeps raw scalar tokens, so numbers survive
// reformatting exactly, and a writer that sorts object keys by bytes.
package workflowcli

import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

@(private)
MAX_DEPTH :: 128

Kind :: enum u8 {
	Scalar,
	String,
	Array,
	Object,
}

// key is the decoded member name. text is the raw scalar token, or the decoded
// string value.
Node :: struct {
	kind:     Kind,
	key:      string,
	text:     string,
	children: [dynamic]Node,
}

@(private)
Reader :: struct {
	text: string,
	at:   int,
	a:    mem.Allocator,
}

@(private)
skip_space :: proc(r: ^Reader) {
	for r.at < len(r.text) {
		switch r.text[r.at] {
		case ' ', '\t', '\r', '\n':
			r.at += 1
		case:
			return
		}
	}
}

@(private)
hex_value :: proc(text: string) -> (rune, bool) {
	value: rune
	for i in 0 ..< len(text) {
		c := text[i]
		digit: rune
		switch c {
		case '0' ..= '9':
			digit = rune(c - '0')
		case 'a' ..= 'f':
			digit = rune(c - 'a') + 10
		case 'A' ..= 'F':
			digit = rune(c - 'A') + 10
		case:
			return 0, false
		}
		value = value * 16 + digit
	}
	return value, true
}

// r.at is on the opening quote.
@(private)
read_string :: proc(r: ^Reader) -> (result: string, ok: bool) {
	r.at += 1
	out := strings.builder_make(r.a)
	for r.at < len(r.text) {
		c := r.text[r.at]
		if c == '"' {
			r.at += 1
			return strings.to_string(out), true
		}
		if c < 0x20 {
			return "", false
		}
		if c != '\\' {
			strings.write_byte(&out, c)
			r.at += 1
			continue
		}
		if r.at + 1 >= len(r.text) {
			return "", false
		}
		escape := r.text[r.at + 1]
		r.at += 2
		switch escape {
		case '"', '\\', '/':
			strings.write_byte(&out, escape)
		case 'b':
			strings.write_byte(&out, '\b')
		case 'f':
			strings.write_byte(&out, '\f')
		case 'n':
			strings.write_byte(&out, '\n')
		case 'r':
			strings.write_byte(&out, '\r')
		case 't':
			strings.write_byte(&out, '\t')
		case 'u':
			if r.at + 4 > len(r.text) {
				return "", false
			}
			code := hex_value(r.text[r.at:r.at + 4]) or_return
			r.at += 4
			if code >= 0xd800 && code <= 0xdbff {
				if r.at + 6 > len(r.text) || r.text[r.at:r.at + 2] != "\\u" {
					return "", false
				}
				low := hex_value(r.text[r.at + 2:r.at + 6]) or_return
				if low < 0xdc00 || low > 0xdfff {
					return "", false
				}
				r.at += 6
				code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00)
			} else if code >= 0xdc00 && code <= 0xdfff {
				return "", false
			}
			strings.write_rune(&out, code)
		case:
			return "", false
		}
	}
	return "", false
}

@(private)
digits :: proc(r: ^Reader) -> int {
	start := r.at
	for r.at < len(r.text) && r.text[r.at] >= '0' && r.text[r.at] <= '9' {
		r.at += 1
	}
	return r.at - start
}

@(private)
read_number :: proc(r: ^Reader) -> bool {
	if r.at < len(r.text) && r.text[r.at] == '-' {
		r.at += 1
	}
	leading := r.at
	n := digits(r)
	if n == 0 || (n > 1 && r.text[leading] == '0') {
		return false
	}
	if r.at < len(r.text) && r.text[r.at] == '.' {
		r.at += 1
		if digits(r) == 0 {
			return false
		}
	}
	if r.at < len(r.text) && (r.text[r.at] == 'e' || r.text[r.at] == 'E') {
		r.at += 1
		if r.at < len(r.text) && (r.text[r.at] == '+' || r.text[r.at] == '-') {
			r.at += 1
		}
		if digits(r) == 0 {
			return false
		}
	}
	return true
}

@(private)
read_value :: proc(r: ^Reader, depth: int) -> (node: Node, ok: bool) {
	skip_space(r)
	if depth > MAX_DEPTH || r.at >= len(r.text) {
		return {}, false
	}
	switch r.text[r.at] {
	case '"':
		node.kind = .String
		node.text = read_string(r) or_return
		return node, true
	case '{', '[':
		object := r.text[r.at] == '{'
		close: u8 = '}' if object else ']'
		node.kind = .Object if object else .Array
		node.children = make([dynamic]Node, r.a)
		seen := make(map[string]bool, 8, r.a)
		r.at += 1
		skip_space(r)
		if r.at < len(r.text) && r.text[r.at] == close {
			r.at += 1
			return node, true
		}
		for {
			key: string
			if object {
				skip_space(r)
				if r.at >= len(r.text) || r.text[r.at] != '"' {
					return {}, false
				}
				key = read_string(r) or_return
				if key in seen {
					return {}, false
				}
				seen[key] = true
				skip_space(r)
				if r.at >= len(r.text) || r.text[r.at] != ':' {
					return {}, false
				}
				r.at += 1
			}
			child := read_value(r, depth + 1) or_return
			child.key = key
			append(&node.children, child)
			skip_space(r)
			if r.at >= len(r.text) {
				return {}, false
			}
			if r.text[r.at] == close {
				r.at += 1
				return node, true
			}
			if r.text[r.at] != ',' {
				return {}, false
			}
			r.at += 1
		}
	}
	start := r.at
	for word in ([3]string{"true", "false", "null"}) {
		if strings.has_prefix(r.text[r.at:], word) {
			r.at += len(word)
			node.text = word
			return node, true
		}
	}
	if !read_number(r) {
		return {}, false
	}
	node.text = r.text[start:r.at]
	return node, true
}

// a should be an arena. The tree borrows text. ok is also false when a refused
// allocation left the tree, a key set or a string short.
read_document :: proc(text: string, a: mem.Allocator) -> (node: Node, ok: bool) {
	if !utf8.valid_string(text) {
		return {}, false
	}
	// lifetime: the tree's arrays keep this allocator, so the latch lives in a.
	latch, err := new(Latch, a)
	if err != nil {
		return {}, false
	}
	latch.parent = a
	r := Reader{text = text, a = latch_allocator(latch)}
	node = read_value(&r, 0) or_return
	skip_space(&r)
	if latch.failed || r.at != len(r.text) {
		return {}, false
	}
	return node, true
}

write_string :: proc(out: ^strings.Builder, text: string) {
	hex := "0123456789abcdef"
	strings.write_byte(out, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"':
			strings.write_string(out, "\\\"")
		case '\\':
			strings.write_string(out, "\\\\")
		case '\n':
			strings.write_string(out, "\\n")
		case '\r':
			strings.write_string(out, "\\r")
		case '\t':
			strings.write_string(out, "\\t")
		case '\b':
			strings.write_string(out, "\\b")
		case '\f':
			strings.write_string(out, "\\f")
		case:
			if c < 0x20 {
				strings.write_string(out, "\\u00")
				strings.write_byte(out, hex[c >> 4])
				strings.write_byte(out, hex[c & 15])
			} else {
				strings.write_byte(out, c)
			}
		}
	}
	strings.write_byte(out, '"')
}

@(private)
indent :: proc(out: ^strings.Builder, depth: int) {
	strings.write_byte(out, '\n')
	for _ in 0 ..< depth {
		strings.write_string(out, "  ")
	}
}

// It sorts object members in place. A caller that still needs author order passes a copy.
write_value :: proc(out: ^strings.Builder, node: Node, pretty: bool, depth: int) {
	switch node.kind {
	case .Scalar:
		strings.write_string(out, node.text)
	case .String:
		write_string(out, node.text)
	case .Array, .Object:
		object := node.kind == .Object
		if object {
			slice.sort_by(node.children[:], proc(a, b: Node) -> bool {return a.key < b.key})
		}
		strings.write_byte(out, '{' if object else '[')
		for child, i in node.children {
			if i > 0 {
				strings.write_byte(out, ',')
			}
			if pretty {
				indent(out, depth + 1)
			}
			if object {
				write_string(out, child.key)
				strings.write_string(out, ": " if pretty else ":")
			}
			write_value(out, child, pretty, depth + 1)
		}
		if pretty && len(node.children) > 0 {
			indent(out, depth)
		}
		strings.write_byte(out, '}' if object else ']')
	}
}

// The top-level "id" and optional top-level string "description" of a
// definition. Both are cloned into a, which should be an arena.
definition_facts :: proc(source: string, a: mem.Allocator) -> (id, description: string, has_description, ok: bool) {
	root := read_document(source, a) or_return
	if root.kind != .Object {
		return "", "", false, false
	}
	for child in root.children {
		if child.kind != .String {
			continue
		}
		switch child.key {
		case "id":
			id = child.text
		case "description":
			description, has_description = child.text, true
		}
	}
	return id, description, has_description, true
}
