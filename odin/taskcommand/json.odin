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

// text holds a decoded string or a number literal. When requested by the
// workflow parser, object text holds its exact borrowed source span.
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
	object_spans: bool,
}

// Strict JSON. Duplicate object keys are refused. allocator should be an arena.
json_parse :: proc(data: string, allocator := context.allocator) -> (Json, bool) {
	return json_parse_internal(data, allocator, false)
}

@(private)
json_parse_internal :: proc(data: string, allocator: mem.Allocator, object_spans: bool) -> (result: Json, ok: bool) {
	if !utf8.valid_string(data) {return {}, false}
	p := Parser{data = data, allocator = allocator, object_spans = object_spans}
	value := parse_value(&p, 0) or_return
	skip_space(&p)
	if p.at != len(p.data) {return {}, false}
	return value, true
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
		start := p.at
		p.at += 1
		keys, keys_err := make([dynamic]string, p.allocator)
		items, items_err := make([dynamic]Json, p.allocator)
		seen, seen_err := make(map[string]bool, 8, p.allocator)
		if keys_err != nil || items_err != nil || seen_err != nil {return}
		if !take(p, '}') {
			for {
				skip_space(p)
				key := parse_string(p) or_return
				if key in seen {return}
				if _, err := map_insert(&seen, key, true); err != nil {return}
				take(p, ':') or_return
				item := parse_value(p, depth + 1) or_return
				if n, err := append(&keys, key); n != 1 || err != nil {return}
				if n, err := append(&items, item); n != 1 || err != nil {return}
				if take(p, ',') {continue}
				take(p, '}') or_return
				break
			}
		}
		span := p.data[start:p.at] if p.object_spans else ""
		return {kind = .Object, text = span, keys = keys[:], items = items[:]}, true
	case '[':
		p.at += 1
		items, make_err := make([dynamic]Json, p.allocator)
		if make_err != nil {return}
		if !take(p, ']') {
			for {
				item := parse_value(p, depth + 1) or_return
				if n, err := append(&items, item); n != 1 || err != nil {return}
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
	b, make_err := strings.builder_make(p.allocator)
	if make_err != nil {return}
	for p.at < len(p.data) {
		c := p.data[p.at]
		p.at += 1
		if c == '"' {return strings.to_string(b), true}
		if c < 0x20 {return}
		if c != '\\' {
			if n, err := strings.write_byte(&b, c); n != 1 || err != nil {return}
			continue
		}
		if p.at >= len(p.data) {return}
		escape := p.data[p.at]
		p.at += 1
		switch escape {
		case '"', '\\', '/': c = escape
		case 'b': c = '\b'
		case 'f': c = '\f'
		case 'n': c = '\n'
		case 'r': c = '\r'
		case 't': c = '\t'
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
			encoded, width := utf8.encode_rune(r)
			if n, err := strings.write_bytes(&b, encoded[:width]); n != width || err != nil {return}
			continue
		case:
			return
		}
		if n, err := strings.write_byte(&b, c); n != 1 || err != nil {return}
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
json_write :: proc(b: ^strings.Builder, value: Json, sorted: bool, allocator := context.allocator) -> bool {
	switch value.kind {
	case .Null: return json_write_part(b, "null")
	case .Bool: return json_write_part(b, "true" if value.boolean else "false")
	case .Number: return json_write_part(b, value.text)
	case .String: return json_write_string(b, value.text)
	case .Array:
		json_write_part(b, "[") or_return
		for item, i in value.items {
			if i > 0 {json_write_part(b, ",") or_return}
			json_write(b, item, sorted, allocator) or_return
		}
		return json_write_part(b, "]")
	case .Object:
		if len(value.keys) != len(value.items) {return false}
		order, allocation := make([]int, len(value.keys), allocator)
		if allocation != nil {return false}
		for i in 0 ..< len(order) {order[i] = i}
		if sorted {
			keys := value.keys
			slice.sort_by_with_data(order, proc(i, j: int, data: rawptr) -> bool {
				names := (cast(^[]string)data)^
				return names[i] < names[j]
			}, &keys)
		}
		json_write_part(b, "{") or_return
		for index, i in order {
			if i > 0 {json_write_part(b, ",") or_return}
			json_write_string(b, value.keys[index]) or_return
			json_write_part(b, ":") or_return
			json_write(b, value.items[index], sorted, allocator) or_return
		}
		return json_write_part(b, "}")
	}
	return false
}

json_write_string :: proc(b: ^strings.Builder, text: string) -> bool {
	hex := "0123456789abcdef"
	json_write_part(b, `"`) or_return
	start := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c >= 32 && c != '"' && c != '\\' {continue}
		json_write_part(b, text[start:i]) or_return
		start = i + 1
		switch c {
		case '"': json_write_part(b, `\"`) or_return
		case '\\': json_write_part(b, `\\`) or_return
		case '\b': json_write_part(b, `\b`) or_return
		case '\f': json_write_part(b, `\f`) or_return
		case '\n': json_write_part(b, `\n`) or_return
		case '\r': json_write_part(b, `\r`) or_return
		case '\t': json_write_part(b, `\t`) or_return
		case:
			escape := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}
			json_write_part(b, string(escape[:])) or_return
		}
	}
	return json_write_part(b, text[start:]) && json_write_part(b, `"`)
}

json_write_part :: proc(b: ^strings.Builder, text: string) -> bool {
	n, err := strings.write_string(b, text)
	return n == len(text) && err == nil
}

json_text :: proc(value: Json, sorted: bool, allocator := context.allocator) -> string {
	b, allocation := strings.builder_make(allocator)
	if allocation != nil || !json_write(&b, value, sorted, allocator) {return ""}
	return strings.to_string(b)
}
