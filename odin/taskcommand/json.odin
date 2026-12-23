// Package taskcommand holds the pure parts of the five local task commands
// (docs/migration/noko-task-command-parity.md). It has no host or storage import.
package taskcommand

import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

MAX_JSON_DEPTH :: 128

Json_Kind :: enum u8 {
	Null,
	Bool,
	Number,
	String,
	Array,
	Object,
}

// text is the decoded string, or the number literal exactly as written.
// keys and items are parallel for objects and keep the stored order.
Json :: struct {
	kind:    Json_Kind,
	boolean: bool,
	text:    string,
	keys:    []string,
	items:   []Json,
}

@(private = "file")
Parser :: struct {
	data:      string,
	at:        int,
	allocator: mem.Allocator,
}

// Strict JSON. Duplicate object keys are refused. allocator should be an arena.
json_parse :: proc(data: string, allocator := context.allocator) -> (value: Json, ok: bool) {
	if !utf8.valid_string(data) {return}
	p := Parser{data = data, allocator = allocator}
	value = parse_value(&p, 0) or_return
	skip_space(&p)
	return value, p.at == len(p.data)
}

@(private = "file")
skip_space :: proc(p: ^Parser) {
	for p.at < len(p.data) {
		switch p.data[p.at] {
		case ' ', '\t', '\n', '\r': p.at += 1
		case: return
		}
	}
}

@(private = "file")
take :: proc(p: ^Parser, c: u8) -> bool {
	skip_space(p)
	if p.at >= len(p.data) || p.data[p.at] != c {return false}
	p.at += 1
	return true
}

@(private = "file")
parse_value :: proc(p: ^Parser, depth: int) -> (value: Json, ok: bool) {
	if depth > MAX_JSON_DEPTH {return}
	skip_space(p)
	if p.at >= len(p.data) {return}
	switch p.data[p.at] {
	case '{':
		p.at += 1
		keys := make([dynamic]string, p.allocator)
		items := make([dynamic]Json, p.allocator)
		seen := make(map[string]bool, 8, p.allocator)
		if !take(p, '}') {
			for {
				skip_space(p)
				key := parse_string(p) or_return
				if key in seen {return}
				seen[key] = true
				take(p, ':') or_return
				item := parse_value(p, depth + 1) or_return
				append(&keys, key)
				append(&items, item)
				if take(p, ',') {continue}
				take(p, '}') or_return
				break
			}
		}
		return {kind = .Object, keys = keys[:], items = items[:]}, true
	case '[':
		p.at += 1
		items := make([dynamic]Json, p.allocator)
		if !take(p, ']') {
			for {
				item := parse_value(p, depth + 1) or_return
				append(&items, item)
				if take(p, ',') {continue}
				take(p, ']') or_return
				break
			}
		}
		return {kind = .Array, items = items[:]}, true
	case '"':
		text := parse_string(p) or_return
		return {kind = .String, text = text}, true
	}
	rest := p.data[p.at:]
	if strings.has_prefix(rest, "true") {
		p.at += 4
		return {kind = .Bool, boolean = true}, true
	}
	if strings.has_prefix(rest, "false") {
		p.at += 5
		return {kind = .Bool}, true
	}
	if strings.has_prefix(rest, "null") {
		p.at += 4
		return {kind = .Null}, true
	}
	return parse_number(p)
}

@(private = "file")
digits :: proc(p: ^Parser) -> int {
	start := p.at
	for p.at < len(p.data) && p.data[p.at] >= '0' && p.data[p.at] <= '9' {p.at += 1}
	return p.at - start
}

@(private = "file")
parse_number :: proc(p: ^Parser) -> (value: Json, ok: bool) {
	start := p.at
	if p.at < len(p.data) && p.data[p.at] == '-' {p.at += 1}
	first := p.at
	n := digits(p)
	if n == 0 || (n > 1 && p.data[first] == '0') {return}
	if p.at < len(p.data) && p.data[p.at] == '.' {
		p.at += 1
		if digits(p) == 0 {return}
	}
	if p.at < len(p.data) && (p.data[p.at] == 'e' || p.data[p.at] == 'E') {
		p.at += 1
		if p.at < len(p.data) && (p.data[p.at] == '+' || p.data[p.at] == '-') {p.at += 1}
		if digits(p) == 0 {return}
	}
	return {kind = .Number, text = p.data[start:p.at]}, true
}

@(private = "file")
hex4 :: proc(p: ^Parser) -> (value: rune, ok: bool) {
	if p.at + 4 > len(p.data) {return}
	for i in 0 ..< 4 {
		c := p.data[p.at + i]
		switch c {
		case '0' ..= '9': value = value * 16 + rune(c - '0')
		case 'a' ..= 'f': value = value * 16 + rune(c - 'a' + 10)
		case 'A' ..= 'F': value = value * 16 + rune(c - 'A' + 10)
		case: return 0, false
		}
	}
	p.at += 4
	return value, true
}

@(private = "file")
parse_string :: proc(p: ^Parser) -> (out: string, ok: bool) {
	if p.at >= len(p.data) || p.data[p.at] != '"' {return}
	p.at += 1
	b := strings.builder_make(p.allocator)
	for p.at < len(p.data) {
		c := p.data[p.at]
		p.at += 1
		if c == '"' {return strings.to_string(b), true}
		if c < 0x20 {return}
		if c != '\\' {
			strings.write_byte(&b, c)
			continue
		}
		if p.at >= len(p.data) {return}
		escape := p.data[p.at]
		p.at += 1
		switch escape {
		case '"', '\\', '/': strings.write_byte(&b, escape)
		case 'b': strings.write_byte(&b, '\b')
		case 'f': strings.write_byte(&b, '\f')
		case 'n': strings.write_byte(&b, '\n')
		case 'r': strings.write_byte(&b, '\r')
		case 't': strings.write_byte(&b, '\t')
		case 'u':
			r := hex4(p) or_return
			if r >= 0xD800 && r <= 0xDBFF {
				if p.at + 2 > len(p.data) || p.data[p.at] != '\\' || p.data[p.at + 1] != 'u' {return}
				p.at += 2
				low := hex4(p) or_return
				if low < 0xDC00 || low > 0xDFFF {return}
				r = 0x10000 + (r - 0xD800) * 0x400 + (low - 0xDC00)
			} else if r >= 0xDC00 && r <= 0xDFFF {
				return
			}
			strings.write_rune(&b, r)
		case:
			return
		}
	}
	return
}

json_get :: proc(value: Json, key: string) -> (Json, bool) {
	if value.kind != .Object {return {}, false}
	for name, i in value.keys {
		if name == key {return value.items[i], true}
	}
	return {}, false
}

json_string :: proc(value: Json, key: string) -> (string, bool) {
	item, found := json_get(value, key)
	if !found || item.kind != .String {return "", false}
	return item.text, true
}

// Compact output. sorted orders the keys of every object by their bytes.
json_write :: proc(b: ^strings.Builder, value: Json, sorted: bool, allocator := context.allocator) {
	switch value.kind {
	case .Null: strings.write_string(b, "null")
	case .Bool: strings.write_string(b, "true" if value.boolean else "false")
	case .Number: strings.write_string(b, value.text)
	case .String: json_write_string(b, value.text)
	case .Array:
		strings.write_byte(b, '[')
		for item, i in value.items {
			if i > 0 {strings.write_byte(b, ',')}
			json_write(b, item, sorted, allocator)
		}
		strings.write_byte(b, ']')
	case .Object:
		order := make([]int, len(value.keys), allocator)
		for i in 0 ..< len(order) {order[i] = i}
		if sorted {
			keys := value.keys
			slice.sort_by_with_data(order, proc(i, j: int, data: rawptr) -> bool {
				names := (cast(^[]string)data)^
				return names[i] < names[j]
			}, &keys)
		}
		strings.write_byte(b, '{')
		for index, i in order {
			if i > 0 {strings.write_byte(b, ',')}
			json_write_string(b, value.keys[index])
			strings.write_byte(b, ':')
			json_write(b, value.items[index], sorted, allocator)
		}
		strings.write_byte(b, '}')
	}
}

json_write_string :: proc(b: ^strings.Builder, text: string) {
	hex := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"': strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\b': strings.write_string(b, `\b`)
		case '\f': strings.write_string(b, `\f`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if c < 0x20 {
				strings.write_string(b, `\u00`)
				strings.write_byte(b, hex[c >> 4])
				strings.write_byte(b, hex[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

json_text :: proc(value: Json, sorted: bool, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	json_write(&b, value, sorted, allocator)
	return strings.to_string(b)
}
