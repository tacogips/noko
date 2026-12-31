package resend_model

import "core:encoding/json"
import "core:crypto/hash"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Document :: struct {
	bytes: []byte,
	arena: mem.Arena,
}

// The parsed tree borrows storage from doc until close. Close after any call,
// including on failure. The caller retains the original wire bytes.
open :: proc(doc: ^Document, text: string, limit: int) -> (json.Value, bool) {
	if len(text) == 0 || len(text) > limit || !utf8.valid_string(text) || !valid_tokens(text) {return nil, false}
	MAX_ARENA :: 128 * 1024 * 1024
	size := max(4096, 32 * min(len(text), MAX_ARENA / 32))
	for {
		bytes, err := make([]byte, size)
		if err != nil {return nil, false}
		doc.bytes = bytes
		mem.arena_init(&doc.arena, bytes)
		value, parsed := json.parse(text, .JSON, true, mem.arena_allocator(&doc.arena))
		if parsed == nil {return value, true}
		close(doc)
		// A compact nested object can use more than 32 bytes of arena per
		// input byte. Retry only arena exhaustion and keep the same ceiling.
		if parsed != .Out_Of_Memory || size == MAX_ARENA {return nil, false}
		size = min(2 * size, MAX_ARENA)
	}
}

close :: proc(doc: ^Document) {
	if doc.bytes != nil {mem.zero_explicit(raw_data(doc.bytes), len(doc.bytes))}
	delete(doc.bytes)
	doc^ = {}
}

@(private)
valid_tokens :: proc(text: string) -> bool {
	// The tokenizer also treats a raw NUL as EOF. JSON permits it only escaped.
	if strings.has_prefix(text, "\ufeff") || strings.index_byte(text, 0) >= 0 {return false}
	tokenizer := json.make_tokenizer(text, .JSON, true)
	depth := 0
	for {
		token, err := json.get_token(&tokenizer)
		// The tokenizer reports ordinary end of input in both return values.
		if token.kind == .EOF {return err == .EOF && depth == 0}
		if err != nil {return false}
		#partial switch token.kind {
		case .Open_Brace, .Open_Bracket:
			depth += 1
			if depth > 32 {return false}
		case .Close_Brace, .Close_Bracket:
			depth -= 1
			if depth < 0 {return false}
		case .Integer:
			if _, ok := strconv.parse_i64(token.text, 10); !ok {return false}
		case .Float:
			n, ok := strconv.parse_f64(token.text)
			if !ok || math.is_inf(n) || math.is_nan(n) {return false}
		}
	}
}

text :: proc(obj: json.Object, key: string) -> string {
	value, _ := obj[key].(json.String)
	return value
}

integer :: proc(obj: json.Object, key: string) -> (i64, bool) {
	return obj[key].(json.Integer)
}

closed :: proc(obj: json.Object, keys: []string) -> bool {
	for key, _ in obj {
		match := false
		for allowed in keys {
			if key == allowed {match = true; break}
		}
		if !match {return false}
	}
	return true
}

hex_digit :: proc "contextless" (c: u8) -> (u8, bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	case c >= 'A' && c <= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

hex_write :: proc "contextless" (out, data: []u8) -> string {
	if len(data) > len(out) / 2 {return ""}
	digits := "0123456789abcdef"
	for c, i in data {
		out[2*i], out[2*i+1] = digits[c >> 4], digits[c & 15]
	}
	return string(out[:2*len(data)])
}

hex_read :: proc "contextless" (out: []u8, text: string) -> bool {
	if len(text) % 2 != 0 || len(text) / 2 != len(out) {return false}
	for i in 0..<len(out) {
		a, aok := hex_digit(text[2*i])
		b, bok := hex_digit(text[2*i+1])
		if !aok || !bok {return false}
		out[i] = a * 16 + b
	}
	return true
}

digest_string :: proc(s: string) -> [32]u8 {
	d: [32]u8
	hash.hash_string_to_buffer(.SHA256, s, d[:])
	return d
}

page_suffix :: proc(buffer: []u8, pages: int) -> string {
	number: [24]u8
	n := copy(buffer, `],"has_more":false,"pages":`)
	n += copy(buffer[n:], strconv.write_int(number[:], i64(pages), 10))
	n += copy(buffer[n:], "}")
	return string(buffer[:n])
}

// The builder is the owner of its capacity. Copy the final bytes exactly
// before returning an independently owned slice.
marshal :: proc(value: any) -> ([]u8, bool) {
	builder, alloc_error := strings.builder_make()
	if alloc_error != nil {return nil, false}
	defer strings.builder_destroy(&builder)
	if json.marshal_to_builder(&builder, value, {sort_maps_by_key = true}) != nil {return nil, false}
	text := strings.to_string(builder)
	out, err := make([]u8, len(text))
	if err != nil {return nil, false}
	copy(out, text)
	return out, true
}
