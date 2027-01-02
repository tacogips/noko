package loopops

// A strict bounded JSON decoder for caller-supplied workflow bytes. Duplicate
// keys, trailing data, invalid UTF-8 and excess depth or size are refused.
// Every slice lives in the caller's allocator, which should be an arena.

import "core:mem"
import "core:strings"

MAX_JSON_NODES :: 1 << 15
MAX_JSON_DEPTH :: 64
MAX_OBJECT_KEYS :: 256

Decode_Error :: enum u8 {
	None,
	Invalid_Json,
	Invalid_Type,
	Limit,
	Out_Of_Memory,
	No_Loop_Metadata,
	No_Gates,
	Empty_Field,
	Duplicate_Gate,
}

@(private)
Json_Kind :: enum u8 {Null, Bool, Number, String, Array, Object}

// keys is parallel to items for an Object and unused otherwise.
@(private)
Json :: struct {
	kind:    Json_Kind,
	boolean: bool,
	text:    string,
	items:   []Json,
	keys:    []string,
}

@(private)
Entry :: struct {
	key:   string,
	value: Json,
}

@(private)
Reader :: struct {
	data:      []u8,
	pos:       int,
	stack:     []Entry,
	top:       int,
	nodes:     int,
	allocator: mem.Allocator,
}

@(private)
skip_space :: proc(r: ^Reader) {
	for r.pos < len(r.data) {
		switch r.data[r.pos] {
		case ' ', '\t', '\r', '\n': r.pos += 1
		case: return
		}
	}
}

@(private)
peek :: proc(r: ^Reader) -> u8 {
	return r.data[r.pos] if r.pos < len(r.data) else 0
}

@(private)
valid_utf8 :: proc(text: string) -> bool {
	for code, i in text {
		// U+FFFD is valid only when the input spells it.
		if code == 0xFFFD && !strings.has_prefix(text[i:], "\uFFFD") { return false }
	}
	return true
}

@(private)
hex4 :: proc(r: ^Reader) -> (value: rune, ok: bool) {
	if r.pos + 4 > len(r.data) { return 0, false }
	for _ in 0 ..< 4 {
		c := r.data[r.pos]
		r.pos += 1
		digit: rune
		switch c {
		case '0' ..= '9': digit = rune(c - '0')
		case 'a' ..= 'f': digit = rune(c - 'a' + 10)
		case 'A' ..= 'F': digit = rune(c - 'A' + 10)
		case: return 0, false
		}
		value = value << 4 | digit
	}
	return value, true
}

@(private)
escape :: proc(r: ^Reader, out: ^strings.Builder) -> bool {
	c := peek(r)
	r.pos += 1
	switch c {
	case '"', '\\', '/': strings.write_byte(out, c)
	case 'b': strings.write_byte(out, '\b')
	case 'f': strings.write_byte(out, '\f')
	case 'n': strings.write_byte(out, '\n')
	case 'r': strings.write_byte(out, '\r')
	case 't': strings.write_byte(out, '\t')
	case 'u':
		code, ok := hex4(r)
		if !ok { return false }
		if code >= 0xDC00 && code <= 0xDFFF { return false }
		if code >= 0xD800 && code <= 0xDBFF {
			if !strings.has_prefix(string(r.data[r.pos:]), "\\u") { return false }
			r.pos += 2
			low, low_ok := hex4(r)
			if !low_ok || low < 0xDC00 || low > 0xDFFF { return false }
			code = 0x10000 + (code - 0xD800) << 10 + (low - 0xDC00)
		}
		_, _ = strings.write_rune(out, code)
	case:
		return false
	}
	return true
}

@(private)
read_string :: proc(r: ^Reader) -> (string, Decode_Error) {
	if peek(r) != '"' { return "", .Invalid_Json }
	r.pos += 1
	end := r.pos
	for end < len(r.data) && r.data[end] != '"' {
		if r.data[end] < 0x20 { return "", .Invalid_Json }
		end += 2 if r.data[end] == '\\' else 1
	}
	if end >= len(r.data) { return "", .Invalid_Json }
	// Unescaping never grows the text.
	buf, err := make([]u8, end - r.pos, r.allocator)
	if err != nil { return "", .Out_Of_Memory }
	out := strings.builder_from_bytes(buf)
	for r.pos < end {
		c := r.data[r.pos]
		r.pos += 1
		if c != '\\' {
			strings.write_byte(&out, c)
		} else if !escape(r, &out) {
			return "", .Invalid_Json
		}
	}
	if r.pos != end { return "", .Invalid_Json }
	r.pos += 1
	text := strings.to_string(out)
	if !valid_utf8(text) { return "", .Invalid_Json }
	return text, .None
}

@(private)
digits :: proc(r: ^Reader) -> int {
	start := r.pos
	for peek(r) >= '0' && peek(r) <= '9' { r.pos += 1 }
	return r.pos - start
}

@(private)
read_number :: proc(r: ^Reader) -> bool {
	if peek(r) == '-' { r.pos += 1 }
	if peek(r) == '0' {
		r.pos += 1
	} else if digits(r) == 0 {
		return false
	}
	if peek(r) == '.' {
		r.pos += 1
		if digits(r) == 0 { return false }
	}
	if peek(r) == 'e' || peek(r) == 'E' {
		r.pos += 1
		if peek(r) == '+' || peek(r) == '-' { r.pos += 1 }
		if digits(r) == 0 { return false }
	}
	return true
}

@(private)
literal :: proc(r: ^Reader, word: string) -> bool {
	if !strings.has_prefix(string(r.data[r.pos:]), word) { return false }
	r.pos += len(word)
	return true
}

@(private)
read_value :: proc(r: ^Reader, out: ^Json, depth: int) -> Decode_Error {
	if depth > MAX_JSON_DEPTH { return .Limit }
	r.nodes += 1
	if r.nodes > MAX_JSON_NODES { return .Limit }
	skip_space(r)
	switch peek(r) {
	case '{': return read_container(r, out, depth, .Object, '}')
	case '[': return read_container(r, out, depth, .Array, ']')
	case '"':
		text, err := read_string(r)
		out^ = {kind = .String, text = text}
		return err
	case 't':
		out^ = {kind = .Bool, boolean = true}
		return .None if literal(r, "true") else .Invalid_Json
	case 'f':
		out^ = {kind = .Bool}
		return .None if literal(r, "false") else .Invalid_Json
	case 'n':
		out^ = {kind = .Null}
		return .None if literal(r, "null") else .Invalid_Json
	}
	out^ = {kind = .Number}
	return .None if read_number(r) else .Invalid_Json
}

@(private)
read_container :: proc(r: ^Reader, out: ^Json, depth: int, kind: Json_Kind, close: u8) -> Decode_Error {
	r.pos += 1
	mark := r.top
	defer r.top = mark
	skip_space(r)
	for peek(r) != close {
		entry: Entry
		if kind == .Object {
			skip_space(r)
			key, err := read_string(r)
			if err != .None { return err }
			if r.top - mark >= MAX_OBJECT_KEYS { return .Limit }
			for prior in r.stack[mark:r.top] {
				if prior.key == key { return .Invalid_Json }
			}
			entry.key = key
			skip_space(r)
			if peek(r) != ':' { return .Invalid_Json }
			r.pos += 1
		}
		if err := read_value(r, &entry.value, depth + 1); err != .None { return err }
		if r.top >= len(r.stack) { return .Limit }
		r.stack[r.top] = entry
		r.top += 1
		skip_space(r)
		if peek(r) == ',' {
			r.pos += 1
			skip_space(r)
			if peek(r) == close { return .Invalid_Json }
		} else if peek(r) != close {
			return .Invalid_Json
		}
	}
	r.pos += 1
	count := r.top - mark
	items, items_error := make([]Json, count, r.allocator)
	if items_error != nil { return .Out_Of_Memory }
	out^ = {kind = kind, items = items}
	if kind == .Object {
		keys, keys_error := make([]string, count, r.allocator)
		if keys_error != nil { return .Out_Of_Memory }
		out.keys = keys
	}
	for entry, i in r.stack[mark:r.top] {
		items[i] = entry.value
		if kind == .Object { out.keys[i] = entry.key }
	}
	return .None
}

@(private)
parse_json :: proc(data: []u8, allocator: mem.Allocator) -> (root: Json, err: Decode_Error) {
	stack, stack_error := make([]Entry, MAX_JSON_NODES, allocator)
	if stack_error != nil { return {}, .Out_Of_Memory }
	r := Reader{data = data, stack = stack, allocator = allocator}
	if err = read_value(&r, &root, 0); err != .None { return {}, err }
	skip_space(&r)
	if r.pos != len(r.data) { return {}, .Invalid_Json }
	return root, .None
}

// The named member of an object. A null member counts as absent.
@(private)
member :: proc(object: Json, name: string) -> (Json, bool) {
	for key, i in object.keys {
		if key == name { return object.items[i], object.items[i].kind != .Null }
	}
	return {}, false
}
