package documentocr_operands

import "core:mem"
import "core:slice"
import "core:strings"
import strict "../../../authusers/strictjson"
import "../spec"

Node :: strict.Node
member :: strict.member
only :: strict.only
text :: strict.text_member

parse :: proc(data: string, allocator: mem.Allocator) -> (Node, bool) {
	if len(data) == 0 || len(data) > spec.MAX_JSON {return {}, false}
	root, parsed := strict.parse(data, allocator)
	if !parsed || !unique(root, allocator) {return {}, false}
	return root, true
}

// A failed allocation for the underlying tree's duplicate-key index cannot
// turn a duplicate into a valid response. Recheck the resulting key lists.
@(private)
unique :: proc(node: Node, allocator: mem.Allocator) -> bool {
	if len(node.keys) >= 2 {
		small: [32]string
		keys: []string
		if len(node.keys) <= len(small) {
			copy(small[:], node.keys)
			keys = small[:len(node.keys)]
		} else {
			copied, err := slice.clone(node.keys, allocator)
			if err != nil {return false}
			keys = copied
		}
		slice.sort(keys)
		for i in 1..<len(keys) {if keys[i] == keys[i-1] {return false}}
	}
	for child in node.items {if !unique(child, allocator) {return false}}
	return true
}

natural :: proc(node: Node, field: string, quoted := false) -> (u64, bool) {
	value, found := member(node, field)
	if !found || (value.kind != .String if quoted else value.kind != .Number) {return 0, false}
	return spec.decimal(value.text)
}

cursor :: proc(node: Node) -> (string, bool) {
	value, found := member(node, "nextPageToken")
	if !found || value.kind == .Null {return "", true}
	return value.text, value.kind == .String && spec.cursor_valid(value.text)
}

Buffer :: struct {
	builder: strings.Builder,
	limit: int,
	failed: bool,
}

open :: proc(limit: int, allocator: mem.Allocator) -> Buffer {
	b := Buffer{limit = limit}
	b.builder.buf.allocator = allocator
	return b
}

value :: proc(b: ^Buffer) -> (string, bool) {
	if b.failed {return "", false}
	return strings.to_string(b.builder), true
}

write :: proc(b: ^Buffer, parts: ..string) {
	for part in parts {
		if b.failed {return}
		if len(part) > b.limit - len(b.builder.buf) {b.failed = true; return}
		_, err := append(&b.builder.buf, ..transmute([]u8)part)
		if err != nil {b.failed = true; return}
	}
}

quote :: proc(b: ^Buffer, s: string) {
	write(b, "\"")
	start := 0
	for c, i in transmute([]u8)s {
		if c >= 0x20 && c != '"' && c != '\\' {continue}
		write(b, s[start:i])
		if c == '"' {write(b, "\\\"")}
		else if c == '\\' {write(b, "\\\\")}
		else {
			hex := "0123456789abcdef"
			escape := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}
			write(b, string(escape[:]))
		}
		start = i + 1
	}
	write(b, s[start:], "\"")
}

// Serializes sorted object keys. Arrays retain their original order.
emit :: proc(b: ^Buffer, node: Node, allocator: mem.Allocator) {
	if b.failed {return}
	switch node.kind {
	case .Null: write(b, "null")
	case .Bool: write(b, "true" if node.flag else "false")
	case .String: quote(b, node.text)
	case .Number: write(b, node.text)
	case .Array:
		write(b, "[")
		for item, i in node.items {
			if i != 0 {write(b, ",")}
			emit(b, item, allocator)
		}
		write(b, "]")
	case .Object:
		keys, err := slice.clone(node.keys, allocator)
		if err != nil {b.failed = true; return}
		slice.sort(keys)
		write(b, "{")
		for key, i in keys {
			if i != 0 {write(b, ",")}
			quote(b, key)
			write(b, ":")
			item, found := member(node, key)
			if !found {b.failed = true; return}
			emit(b, item, allocator)
		}
		write(b, "}")
	}
}

encoded :: proc(b: ^Buffer, s: string) {
	start := 0
	hex := "0123456789ABCDEF"
	for c, i in transmute([]u8)s {
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' ||
		   c == '-' || c == '_' || c == '.' || c == '~' {continue}
		write(b, s[start:i])
		escape := [3]u8{'%', hex[c >> 4], hex[c & 15]}
		write(b, string(escape[:]))
		start = i+1
	}
	write(b, s[start:])
}
