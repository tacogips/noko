package containerops

// A strict bounded JSON reader for engine replies and Docker context files.
// Canonical output keeps number spellings, sorts object keys by bytes and keeps
// the last of repeated keys. Parse trees live in the temporary allocator.

import "core:slice"
import "core:strings"
import "core:unicode/utf8"

JSON_DEPTH_MAX :: 128

@(private)
Json_Kind :: enum u8 {
	Literal,
	String,
	Array,
	Object,
}

@(private)
Json_Member :: struct {
	key:   string,
	value: Json_Node,
}

@(private)
Json_Node :: struct {
	kind:    Json_Kind,
	// The spelling of a literal or number, or the decoded string.
	text:    string,
	items:   [dynamic]Json_Node,
	members: [dynamic]Json_Member,
}

@(private)
Json_Reader :: struct {
	s:   string,
	pos: int,
}

write_json_string :: proc(b: ^strings.Builder, value: string) {
	hex := "0123456789abcdef"
	strings.write_byte(b, '"')
	for r in value {
		switch r {
		case '"': strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\b': strings.write_string(b, `\b`)
		case '\f': strings.write_string(b, `\f`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if r < 0x20 {
				strings.write_string(b, `\u00`)
				strings.write_byte(b, hex[int(r) >> 4])
				strings.write_byte(b, hex[int(r) & 15])
			} else {
				strings.write_rune(b, r)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private)
json_peek :: proc(r: ^Json_Reader) -> u8 {
	return r.s[r.pos] if r.pos < len(r.s) else 0
}

@(private)
json_space :: proc(r: ^Json_Reader) {
	for {
		switch json_peek(r) {
		case ' ', '\t', '\r', '\n': r.pos += 1
		case: return
		}
	}
}

@(private)
json_eat :: proc(r: ^Json_Reader, c: u8) -> bool {
	if r.pos >= len(r.s) || r.s[r.pos] != c {return false}
	r.pos += 1
	return true
}

@(private)
json_hex4 :: proc(r: ^Json_Reader) -> (value: u32, ok: bool) {
	if r.pos + 4 > len(r.s) {return 0, false}
	for _ in 0 ..< 4 {
		switch d := r.s[r.pos]; d {
		case '0' ..= '9': value = value << 4 | u32(d - '0')
		case 'a' ..= 'f': value = value << 4 | u32(d - 'a' + 10)
		case 'A' ..= 'F': value = value << 4 | u32(d - 'A' + 10)
		case: return 0, false
		}
		r.pos += 1
	}
	return value, true
}

@(private)
json_text :: proc(r: ^Json_Reader) -> (text: string, ok: bool) {
	json_eat(r, '"') or_return
	b := strings.builder_make(context.temp_allocator)
	for r.pos < len(r.s) {
		c := r.s[r.pos]
		r.pos += 1
		if c == '"' {return strings.to_string(b), true}
		if c < 0x20 {return "", false}
		if c != '\\' {
			strings.write_byte(&b, c)
			continue
		}
		escape := json_peek(r)
		r.pos += 1
		switch escape {
		case '"', '\\', '/': strings.write_byte(&b, escape)
		case 'b': strings.write_byte(&b, '\b')
		case 'f': strings.write_byte(&b, '\f')
		case 'n': strings.write_byte(&b, '\n')
		case 'r': strings.write_byte(&b, '\r')
		case 't': strings.write_byte(&b, '\t')
		case 'u':
			value := json_hex4(r) or_return
			if value >= 0xD800 && value <= 0xDBFF {
				json_eat(r, '\\') or_return
				json_eat(r, 'u') or_return
				low := json_hex4(r) or_return
				if low < 0xDC00 || low > 0xDFFF {return "", false}
				value = 0x10000 + (value - 0xD800) << 10 + (low - 0xDC00)
			} else if value >= 0xDC00 && value <= 0xDFFF {
				return "", false
			}
			strings.write_rune(&b, rune(value))
		case:
			return "", false
		}
	}
	return "", false
}

@(private)
json_digits :: proc(r: ^Json_Reader) -> bool {
	start := r.pos
	for json_peek(r) >= '0' && json_peek(r) <= '9' {r.pos += 1}
	return r.pos > start
}

@(private)
json_scalar :: proc(r: ^Json_Reader) -> (text: string, ok: bool) {
	start := r.pos
	for word in ([?]string{"true", "false", "null"}) {
		if strings.has_prefix(r.s[r.pos:], word) {
			r.pos += len(word)
			return word, true
		}
	}
	_ = json_eat(r, '-')
	if !json_eat(r, '0') {json_digits(r) or_return}
	if json_eat(r, '.') {json_digits(r) or_return}
	if json_eat(r, 'e') || json_eat(r, 'E') {
		if !json_eat(r, '+') {_ = json_eat(r, '-')}
		json_digits(r) or_return
	}
	return r.s[start:r.pos], true
}

@(private)
json_value :: proc(r: ^Json_Reader, depth: int) -> (node: Json_Node, ok: bool) {
	if depth > JSON_DEPTH_MAX {return {}, false}
	json_space(r)
	switch json_peek(r) {
	case '"':
		node.kind = .String
		node.text = json_text(r) or_return
	case '[':
		node.kind = .Array
		node.items = make([dynamic]Json_Node, context.temp_allocator)
		r.pos += 1
		json_space(r)
		if json_eat(r, ']') {break}
		for {
			item := json_value(r, depth + 1) or_return
			append(&node.items, item)
			json_space(r)
			if json_eat(r, ']') {break}
			json_eat(r, ',') or_return
		}
	case '{':
		node.kind = .Object
		node.members = make([dynamic]Json_Member, context.temp_allocator)
		r.pos += 1
		json_space(r)
		if json_eat(r, '}') {break}
		for {
			json_space(r)
			key := json_text(r) or_return
			json_space(r)
			json_eat(r, ':') or_return
			value := json_value(r, depth + 1) or_return
			append(&node.members, Json_Member{key, value})
			json_space(r)
			if json_eat(r, '}') {break}
			json_eat(r, ',') or_return
		}
		slice.stable_sort_by(node.members[:], proc(a, b: Json_Member) -> bool {return a.key < b.key})
	case:
		node.text = json_scalar(r) or_return
	}
	return node, true
}

@(private)
json_document :: proc(text: string) -> (node: Json_Node, ok: bool) {
	if !utf8.valid_string(text) {return {}, false}
	r := Json_Reader{s = text}
	node = json_value(&r, 0) or_return
	json_space(&r)
	return node, r.pos == len(text)
}

@(private)
json_write :: proc(b: ^strings.Builder, node: Json_Node) {
	switch node.kind {
	case .Literal:
		strings.write_string(b, node.text)
	case .String:
		write_json_string(b, node.text)
	case .Array:
		strings.write_byte(b, '[')
		for item, i in node.items {
			if i > 0 {strings.write_byte(b, ',')}
			json_write(b, item)
		}
		strings.write_byte(b, ']')
	case .Object:
		strings.write_byte(b, '{')
		written := false
		for member, i in node.members {
			// The stable sort keeps repeated keys in order, so the last one wins.
			if i + 1 < len(node.members) && node.members[i + 1].key == member.key {continue}
			if written {strings.write_byte(b, ',')}
			written = true
			write_json_string(b, member.key)
			strings.write_byte(b, ':')
			json_write(b, member.value)
		}
		strings.write_byte(b, '}')
	}
}

// The canonical compact spelling of one document. The caller owns the result.
canonical_json :: proc(text: string, allocator := context.allocator) -> (out: string, ok: bool) {
	node := json_document(text) or_return
	b := strings.builder_make(allocator)
	json_write(&b, node)
	return strings.to_string(b), true
}

// The string at a path of object keys. valid reports a well formed document.
// The value is temporary.
json_string_at :: proc(text: string, path: ..string) -> (value: string, valid: bool, found: bool) {
	node, parsed := json_document(text)
	if !parsed {return "", false, false}
	for key in path {
		if node.kind != .Object {return "", true, false}
		next: Json_Node
		present := false
		for member in node.members {
			if member.key == key {next, present = member.value, true}
		}
		if !present {return "", true, false}
		node = next
	}
	if node.kind != .String {return "", true, false}
	return node.text, true, true
}
