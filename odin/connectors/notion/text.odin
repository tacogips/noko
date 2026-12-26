// Pure text: compacting Notion's JSON without reading its numbers, finding a
// member, escaping, ids and percent encoding. No IO.
package connector_notion

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

// An append-only text. failed is set when an append kept fewer bytes than given;
// every owner checks it once at the end.
Sink :: struct {
	b:      strings.Builder,
	failed: bool,
}

put :: proc(s: ^Sink, parts: ..string) {
	for p in parts {
		if s.failed {return}
		if strings.write_string(&s.b, p) != len(p) {s.failed = true}
	}
}

// Borrowed until the next put.
@(private)
sink_text :: proc(s: ^Sink) -> string {
	return strings.to_string(s.b)
}

@(private)
sink_destroy :: proc(s: ^Sink) {
	strings.builder_destroy(&s.b)
	s^ = {}
}

// For a text that may hold a secret. Blocks left behind by growth are not
// covered: reserve first where that matters.
@(private)
sink_wipe :: proc(s: ^Sink) {
	mem.zero_explicit(raw_data(s.b.buf), cap(s.b.buf))
	sink_destroy(s)
}

// Room left after a compacted answer for what a caller writes behind it, as the
// command's envelope does.
@(private)
ENVELOPE_ROOM :: 1024

// A capacity that holds `held` bytes, compact's output for body and
// ENVELOPE_ROOM. compact writes only a byte of 0x7f or above longer than it is,
// by at most 5. False if the sum does not fit an int.
@(private)
compact_capacity :: proc "contextless" (held: int, body: []u8) -> (int, bool) {
	widened := 0
	for c in body {
		if c >= 0x7f {widened += 1}
	}
	if held > max(int) - ENVELOPE_ROOM || len(body) > max(int) - ENVELOPE_ROOM - held {return 0, false}
	need := held + ENVELOPE_ROOM + len(body)
	if widened > (max(int) - need) / 5 {return 0, false}
	return need + 5 * widened, true
}

@(private)
HEX_LOWER := "0123456789abcdef"
@(private)
HEX_UPPER := "0123456789ABCDEF"

// Characters that a terminal would act on. Control characters below 0x20 are
// never raw in a checked JSON string.
@(private)
hidden_rune :: proc "contextless" (r: rune) -> bool {
	return(
		(r >= 0x7f && r <= 0x9f) ||
		r == 0x200e || r == 0x200f ||
		(r >= 0x2028 && r <= 0x202e) ||
		(r >= 0x2066 && r <= 0x2069) ||
		(r >= 0xe0000 && r <= 0xe007f) \
	)
}

@(private)
put_unit :: proc(s: ^Sink, unit: u32) {
	text := [6]u8{'\\', 'u', HEX_LOWER[(unit >> 12) & 15], HEX_LOWER[(unit >> 8) & 15], HEX_LOWER[(unit >> 4) & 15], HEX_LOWER[unit & 15]}
	put(s, string(text[:]))
}

// r is at most U+10FFFF; above U+FFFF it becomes a surrogate pair.
@(private)
put_escape :: proc(s: ^Sink, r: rune) {
	v := u32(r)
	if v < 0x10000 {
		put_unit(s, v)
		return
	}
	v -= 0x10000
	put_unit(s, 0xd800 + (v >> 10))
	put_unit(s, 0xdc00 + (v & 0x3ff))
}

@(private)
hex_value :: proc "contextless" (c: u8) -> (int, bool) {
	switch {
	case c >= '0' && c <= '9': return int(c - '0'), true
	case c >= 'a' && c <= 'f': return int(c - 'a') + 10, true
	case c >= 'A' && c <= 'F': return int(c - 'A') + 10, true
	}
	return 0, false
}

// Appends the one JSON document in text without white space, each string
// character in one spelling and terminal characters escaped. Numbers keep their
// digits. False, with nothing appended, when text is not one JSON document of at
// most 128 levels.
compact :: proc(out: ^Sink, text: string) -> bool {
	// The core reader skips a byte order mark and accepts zero bytes at the end.
	if len(text) == 0 || strings.has_prefix(text, "\uFEFF") || strings.index_byte(text, 0) >= 0 {return false}
	if !utf8.valid_string(text) {return false}
	if !json.is_valid(mem.byte_slice(raw_data(text), len(text)), .JSON, true) {return false}
	// The text is valid from here on: every escape is complete.
	in_string := false
	start, i := 0, 0 // text[start:i] is waiting to be copied
	for i < len(text) {
		c := text[i]
		if !in_string {
			switch c {
			case ' ', '\t', '\r', '\n':
				put(out, text[start:i])
				i += 1
				start = i
			case '"':
				in_string = true
				i += 1
			case:
				i += 1
			}
			continue
		}
		switch {
		case c == '"':
			in_string = false
			i += 1
		case c == '\\':
			switch text[i + 1] {
			case '/':
				put(out, text[start:i], "/")
				i += 2
				start = i
			case 'u':
				v := 0
				for k in i + 2 ..< i + 6 {
					d, _ := hex_value(text[k])
					v = v * 16 + d
				}
				if v >= 0x20 && v <= 0x7e {
					one := [2]u8{'\\', u8(v)}
					put(out, text[start:i], v == '"' || v == '\\' ? string(one[:]) : string(one[1:]))
					start = i + 6
				}
				i += 6
			case:
				i += 2
			}
		case c >= 0x7f:
			r, w := utf8.decode_rune_in_string(text[i:])
			if hidden_rune(r) {
				put(out, text[start:i])
				put_escape(out, r)
				start = i + w
			}
			i += w
		case:
			i += 1
		}
	}
	put(out, text[start:])
	return true
}

// Appends text as a JSON string with the escapes of compact.
quote :: proc(out: ^Sink, text: string) {
	put(out, `"`)
	start, i := 0, 0
	for i < len(text) {
		r, w := utf8.decode_rune_in_string(text[i:])
		escape := r == '"' || r == '\\' || r < 0x20 || hidden_rune(r) || (r == utf8.RUNE_ERROR && w == 1)
		if escape {
			put(out, text[start:i])
			switch r {
			case '"':  put(out, `\"`)
			case '\\': put(out, `\\`)
			case '\n': put(out, `\n`)
			case '\r': put(out, `\r`)
			case '\t': put(out, `\t`)
			case:      put_escape(out, r)
			}
			start = i + w
		}
		i += w
	}
	put(out, text[start:], `"`)
}

// The index after the string that starts at s[at].
@(private)
string_end :: proc "contextless" (s: string, at: int) -> int {
	i := at + 1
	for i < len(s) {
		if s[i] == '\\' {
			i += 2
			continue
		}
		if s[i] == '"' {return i + 1}
		i += 1
	}
	return len(s)
}

// The index after the value that starts at s[at], inside a compact object.
@(private)
value_end :: proc "contextless" (s: string, at: int) -> int {
	depth, i := 0, at
	for i < len(s) {
		switch s[i] {
		case '"':
			i = string_end(s, i)
			continue
		case '{', '[':
			depth += 1
		case '}', ']':
			if depth == 0 {return i}
			depth -= 1
		case ',':
			if depth == 0 {return i}
		}
		i += 1
	}
	return len(s)
}

// The member of a compact object that starts at at^ (begin with 1). name is
// the text between the quotes. Both are borrowed from object.
members_next :: proc(object: string, at: ^int) -> (name, value: string, ok: bool) {
	i := at^
	if i < 0 || i >= len(object) || object[i] != '"' {return "", "", false}
	end := string_end(object, i)
	if end >= len(object) || object[end] != ':' {return "", "", false}
	after := value_end(object, end + 1)
	at^ = after < len(object) && object[after] == ',' ? after + 1 : len(object)
	return object[i + 1:end - 1], object[end + 1:after], true
}

// The element of a compact array that starts at at^ (begin with 1). Borrowed.
elements_next :: proc(array: string, at: ^int) -> (value: string, ok: bool) {
	i := at^
	if i < 0 || i >= len(array) || array[i] == ']' {return "", false}
	after := value_end(array, i)
	at^ = after < len(array) && array[after] == ',' ? after + 1 : len(array)
	return array[i:after], true
}

// The text of one member of a compact object (compact's output). Borrowed.
member :: proc(object, name: string) -> (value: string, ok: bool) {
	if len(object) < 2 || object[0] != '{' {return "", false}
	at := 1
	for {
		key, found, more := members_next(object, &at)
		if !more {return "", false}
		if key == name {return found, true}
	}
}

// 32 hex digits, or the same with hyphens after 8, 12, 16 and 20 of them.
uuid_ok :: proc(s: string) -> bool {
	if len(s) != 32 && len(s) != 36 {return false}
	for i in 0 ..< len(s) {
		if len(s) == 36 && (i == 8 || i == 13 || i == 18 || i == 23) {
			if s[i] != '-' {return false}
			continue
		}
		if _, ok := hex_value(s[i]); !ok {return false}
	}
	return true
}

uuid_same :: proc(a, b: string) -> bool {
	if !uuid_ok(a) || !uuid_ok(b) {return false}
	i, k := 0, 0
	for {
		for i < len(a) && a[i] == '-' {i += 1}
		for k < len(b) && b[k] == '-' {k += 1}
		if i >= len(a) || k >= len(b) {return i >= len(a) && k >= len(b)}
		x, _ := hex_value(a[i])
		y, _ := hex_value(b[k])
		if x != y {return false}
		i += 1
		k += 1
	}
}

@(private)
alphanumeric :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

@(private)
encode :: proc(out: ^Sink, s: string, marks: string) {
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if alphanumeric(c) || strings.index_byte(marks, c) >= 0 {continue}
		text := [3]u8{'%', HEX_UPPER[c >> 4], HEX_UPPER[c & 15]}
		put(out, s[start:i], string(text[:]))
		start = i + 1
	}
	put(out, s[start:])
}

// Letters and digits stay, so that no byte of a segment changes the path.
encode_segment :: proc(out: ^Sink, s: string) {
	encode(out, s, "")
}

// RFC 3986 unreserved bytes stay.
encode_query :: proc(out: ^Sink, s: string) {
	encode(out, s, "-._~")
}

// The result has exactly its length; false for a broken escape, invalid UTF-8
// or no memory.
decode_percent :: proc(s: string, allocator := context.allocator) -> (string, bool) {
	out, st := percent_decoded(s, allocator)
	return out, st == .Ok
}

// .Invalid_Argument for a broken escape or invalid UTF-8, .Memory otherwise.
@(private)
percent_decoded :: proc(s: string, allocator: mem.Allocator) -> (string, Status) {
	n := 0
	for i := 0; i < len(s); n += 1 {
		if s[i] != '%' {
			i += 1
			continue
		}
		if len(s) - i < 3 {return "", .Invalid_Argument}
		_, high := hex_value(s[i + 1])
		_, low := hex_value(s[i + 2])
		if !high || !low {return "", .Invalid_Argument}
		i += 3
	}
	out, err := make([]u8, n, allocator)
	if err != nil {return "", .Memory}
	at := 0
	for i := 0; i < len(s); at += 1 {
		if s[i] != '%' {
			out[at] = s[i]
			i += 1
			continue
		}
		high, _ := hex_value(s[i + 1])
		low, _ := hex_value(s[i + 2])
		out[at] = u8(high * 16 + low)
		i += 3
	}
	if !utf8.valid_string(string(out)) {
		delete(out, allocator)
		return "", .Invalid_Argument
	}
	return string(out), .Ok
}
