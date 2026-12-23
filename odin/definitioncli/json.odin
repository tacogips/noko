// Strict JSON with sorted object keys. Numbers keep their source spelling.
// Every value lives in the caller arena and is released with it.
package definitioncli

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

MAX_JSON_BYTES :: 8 * 1024 * 1024
// The serde default nesting limit of the historical reader.
MAX_JSON_DEPTH :: 128

Kind :: enum u8 {
	Null,
	Bool,
	Number,
	String,
	Array,
	Object,
}

// text is the number spelling or the decoded string. An object holds its keys
// in ascending byte order, parallel to items.
Value :: struct {
	kind:    Kind,
	boolean: bool,
	text:    string,
	keys:    [dynamic]string,
	items:   [dynamic]Value,
}

@(private)
Reader :: struct {
	data:      string,
	at:        int,
	allocator: mem.Allocator,
}

decode :: proc(data: string, a: mem.Allocator) -> (value: Value, ok: bool) {
	if len(data) > MAX_JSON_BYTES || !utf8.valid_string(data) {
		return {}, false
	}
	r := Reader{data, 0, a}
	value = read_value(&r, 0) or_return
	skip_space(&r)
	return value, r.at == len(r.data)
}

@(private)
skip_space :: proc(r: ^Reader) {
	for r.at < len(r.data) {
		switch r.data[r.at] {
		case ' ', '\t', '\r', '\n':
			r.at += 1
		case:
			return
		}
	}
}

@(private)
take :: proc(r: ^Reader, c: u8) -> bool {
	skip_space(r)
	if r.at < len(r.data) && r.data[r.at] == c {
		r.at += 1
		return true
	}
	return false
}

@(private)
read_value :: proc(r: ^Reader, depth: int) -> (value: Value, ok: bool) {
	if depth >= MAX_JSON_DEPTH {
		return {}, false
	}
	skip_space(r)
	if r.at >= len(r.data) {
		return {}, false
	}
	switch r.data[r.at] {
	case '{':
		r.at += 1
		value = object_value(r.allocator)
		if take(r, '}') {
			return value, true
		}
		for {
			skip_space(r)
			key := read_string(r) or_return
			take(r, ':') or_return
			item := read_value(r, depth + 1) or_return
			// The last repeated key wins.
			set(&value, key, item)
			if take(r, ',') {
				continue
			}
			return value, take(r, '}')
		}
	case '[':
		r.at += 1
		value = Value{kind = .Array, items = make([dynamic]Value, r.allocator)}
		if take(r, ']') {
			return value, true
		}
		for {
			item := read_value(r, depth + 1) or_return
			append(&value.items, item)
			if take(r, ',') {
				continue
			}
			return value, take(r, ']')
		}
	case '"':
		s := read_string(r) or_return
		return {kind = .String, text = s}, true
	case 't', 'f', 'n':
		words := [3]string{"true", "false", "null"}
		for word, i in words {
			if strings.has_prefix(r.data[r.at:], word) {
				r.at += len(word)
				if i == 2 {
					return {kind = .Null}, true
				}
				return {kind = .Bool, boolean = i == 0}, true
			}
		}
		return {}, false
	}
	return read_number(r)
}

@(private)
digits :: proc(r: ^Reader) -> bool {
	start := r.at
	for r.at < len(r.data) && r.data[r.at] >= '0' && r.data[r.at] <= '9' {
		r.at += 1
	}
	return r.at > start
}

@(private)
read_number :: proc(r: ^Reader) -> (value: Value, ok: bool) {
	start := r.at
	if r.at < len(r.data) && r.data[r.at] == '-' {
		r.at += 1
	}
	if r.at < len(r.data) && r.data[r.at] == '0' {
		r.at += 1
	} else {
		digits(r) or_return
	}
	if r.at < len(r.data) && r.data[r.at] == '.' {
		r.at += 1
		digits(r) or_return
	}
	if r.at < len(r.data) && (r.data[r.at] == 'e' || r.data[r.at] == 'E') {
		r.at += 1
		if r.at < len(r.data) && (r.data[r.at] == '+' || r.data[r.at] == '-') {
			r.at += 1
		}
		digits(r) or_return
	}
	return {kind = .Number, text = r.data[start:r.at]}, true
}

@(private)
hex4 :: proc(r: ^Reader) -> (code: rune, ok: bool) {
	if r.at + 4 > len(r.data) {
		return 0, false
	}
	for _ in 0 ..< 4 {
		c := r.data[r.at]
		r.at += 1
		switch c {
		case '0' ..= '9':
			code = code * 16 + rune(c - '0')
		case 'a' ..= 'f':
			code = code * 16 + rune(c - 'a' + 10)
		case 'A' ..= 'F':
			code = code * 16 + rune(c - 'A' + 10)
		case:
			return 0, false
		}
	}
	return code, true
}

@(private)
read_string :: proc(r: ^Reader) -> (result: string, ok: bool) {
	if r.at >= len(r.data) || r.data[r.at] != '"' {
		return "", false
	}
	r.at += 1
	b := strings.builder_make(r.allocator)
	for r.at < len(r.data) {
		c := r.data[r.at]
		r.at += 1
		switch {
		case c == '"':
			return strings.to_string(b), true
		case c < 0x20:
			return "", false
		case c != '\\':
			strings.write_byte(&b, c)
		case:
			if r.at >= len(r.data) {
				return "", false
			}
			e := r.data[r.at]
			r.at += 1
			switch e {
			case '"', '\\', '/':
				strings.write_byte(&b, e)
			case 'n':
				strings.write_byte(&b, '\n')
			case 'r':
				strings.write_byte(&b, '\r')
			case 't':
				strings.write_byte(&b, '\t')
			case 'b':
				strings.write_byte(&b, '\b')
			case 'f':
				strings.write_byte(&b, '\f')
			case 'u':
				code := hex4(r) or_return
				if code >= 0xd800 && code <= 0xdbff {
					if r.at + 2 > len(r.data) || r.data[r.at:r.at + 2] != "\\u" {
						return "", false
					}
					r.at += 2
					low := hex4(r) or_return
					if low < 0xdc00 || low > 0xdfff {
						return "", false
					}
					code = 0x10000 + (code - 0xd800) << 10 + (low - 0xdc00)
				} else if code >= 0xdc00 && code <= 0xdfff {
					return "", false
				}
				strings.write_rune(&b, code)
			case:
				return "", false
			}
		}
	}
	return "", false
}

object_value :: proc(a: mem.Allocator) -> Value {
	return {kind = .Object, keys = make([dynamic]string, a), items = make([dynamic]Value, a)}
}

string_value :: proc(text: string) -> Value {
	return {kind = .String, text = text}
}

bool_value :: proc(b: bool) -> Value {
	return {kind = .Bool, boolean = b}
}

array_value :: proc(a: mem.Allocator) -> Value {
	return {kind = .Array, items = make([dynamic]Value, a)}
}

// Position of key, or the position that keeps the keys sorted.
@(private)
key_position :: proc(object: Value, key: string) -> (int, bool) {
	low, high := 0, len(object.keys)
	for low < high {
		mid := (low + high) / 2
		if object.keys[mid] < key {
			low = mid + 1
		} else {
			high = mid
		}
	}
	return low, low < len(object.keys) && object.keys[low] == key
}

get :: proc(object: Value, key: string) -> (Value, bool) {
	if object.kind != .Object {
		return {}, false
	}
	i, found := key_position(object, key)
	if !found {
		return {}, false
	}
	return object.items[i], true
}

set :: proc(object: ^Value, key: string, item: Value) {
	i, found := key_position(object^, key)
	if found {
		object.items[i] = item
		return
	}
	inject_at(&object.keys, i, key)
	inject_at(&object.items, i, item)
}

equal :: proc(left, right: Value) -> bool {
	if left.kind != right.kind || left.boolean != right.boolean || left.text != right.text || len(left.items) != len(right.items) {
		return false
	}
	for key, i in left.keys {
		if key != right.keys[i] {
			return false
		}
	}
	for item, i in left.items {
		if !equal(item, right.items[i]) {
			return false
		}
	}
	return true
}

clone :: proc(value: Value, a: mem.Allocator) -> Value {
	out := value
	if value.kind == .Array || value.kind == .Object {
		out.keys = make([dynamic]string, a)
		out.items = make([dynamic]Value, a)
		append(&out.keys, ..value.keys[:])
		for item in value.items {
			append(&out.items, clone(item, a))
		}
	}
	return out
}

write_string :: proc(out: ^strings.Builder, text: string) {
	HEX := "0123456789abcdef"
	strings.write_byte(out, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"':
			strings.write_string(out, `\"`)
		case '\\':
			strings.write_string(out, `\\`)
		case '\n':
			strings.write_string(out, `\n`)
		case '\r':
			strings.write_string(out, `\r`)
		case '\t':
			strings.write_string(out, `\t`)
		case '\b':
			strings.write_string(out, `\b`)
		case '\f':
			strings.write_string(out, `\f`)
		case:
			if c < 0x20 {
				strings.write_string(out, `\u00`)
				strings.write_byte(out, HEX[c >> 4])
				strings.write_byte(out, HEX[c & 15])
			} else {
				strings.write_byte(out, c)
			}
		}
	}
	strings.write_byte(out, '"')
}

@(private)
newline :: proc(out: ^strings.Builder, depth: int) {
	strings.write_byte(out, '\n')
	for _ in 0 ..< depth {
		strings.write_string(out, "  ")
	}
}

// pretty uses two space indentation. Empty containers stay on one line.
encode :: proc(out: ^strings.Builder, value: Value, pretty: bool, depth := 0) {
	switch value.kind {
	case .Null:
		strings.write_string(out, "null")
	case .Bool:
		strings.write_string(out, "true" if value.boolean else "false")
	case .Number:
		strings.write_string(out, value.text)
	case .String:
		write_string(out, value.text)
	case .Array, .Object:
		object := value.kind == .Object
		strings.write_byte(out, '{' if object else '[')
		for item, i in value.items {
			if i > 0 {
				strings.write_byte(out, ',')
			}
			if pretty {
				newline(out, depth + 1)
			}
			if object {
				write_string(out, value.keys[i])
				strings.write_string(out, ": " if pretty else ":")
			}
			encode(out, item, pretty, depth + 1)
		}
		if pretty && len(value.items) > 0 {
			newline(out, depth)
		}
		strings.write_byte(out, '}' if object else ']')
	}
}

text_of :: proc(value: Value, pretty: bool, a: mem.Allocator) -> string {
	b := strings.builder_make(a)
	encode(&b, value, pretty)
	return strings.to_string(b)
}
