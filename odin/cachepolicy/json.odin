// Strict JSON with the compact sorted encoding used for stored payloads and
// revision hashing. Numbers keep the integer and float distinction.
package cachepolicy

import "core:c/libc"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

PARSE_DEPTH :: 127

Kind :: enum u8 {
	Null,
	Bool,
	Int,
	Float,
	String,
	Array,
	Object,
}

Value :: struct {
	kind:    Kind,
	boolean: bool,
	text:    string, // string contents or integer digits
	float:   f64,
	items:   []Value,
	members: []Member, // source order, duplicates kept
}

Member :: struct {
	key:   string,
	value: Value,
}

@(private)
Parser :: struct {
	data: string,
	at:   int,
}

// Parse one document. Allocations belong to the given arena-like allocator.
parse :: proc(data: string, allocator := context.allocator) -> (Value, bool) {
	context.allocator = allocator
	if !utf8.valid_string(data) {
		return {}, false
	}
	p := Parser{data = data}
	v, ok := parse_value(&p, 0)
	if !ok {
		return {}, false
	}
	skip_space(&p)
	return v, p.at == len(p.data)
}

@(private)
skip_space :: proc(p: ^Parser) {
	for p.at < len(p.data) {
		switch p.data[p.at] {
		case ' ', '\t', '\n', '\r':
			p.at += 1
		case:
			return
		}
	}
}

@(private)
literal :: proc(p: ^Parser, word: string) -> bool {
	if !strings.has_prefix(p.data[p.at:], word) {
		return false
	}
	p.at += len(word)
	return true
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> (v: Value, ok: bool) {
	skip_space(p)
	if p.at >= len(p.data) {
		return
	}
	switch p.data[p.at] {
	case 'n':
		return Value{kind = .Null}, literal(p, "null")
	case 't':
		return Value{kind = .Bool, boolean = true}, literal(p, "true")
	case 'f':
		return Value{kind = .Bool}, literal(p, "false")
	case '"':
		s := parse_string(p) or_return
		return Value{kind = .String, text = s}, true
	case '[':
		if depth >= PARSE_DEPTH {
			return
		}
		p.at += 1
		items: [dynamic]Value
		skip_space(p)
		if literal(p, "]") {
			return Value{kind = .Array}, true
		}
		for {
			item := parse_value(p, depth + 1) or_return
			append(&items, item)
			skip_space(p)
			if literal(p, "]") {
				return Value{kind = .Array, items = items[:]}, true
			}
			if !literal(p, ",") {
				return
			}
		}
	case '{':
		if depth >= PARSE_DEPTH {
			return
		}
		p.at += 1
		members: [dynamic]Member
		skip_space(p)
		if literal(p, "}") {
			return Value{kind = .Object}, true
		}
		for {
			skip_space(p)
			if p.at >= len(p.data) || p.data[p.at] != '"' {
				return
			}
			key := parse_string(p) or_return
			skip_space(p)
			if !literal(p, ":") {
				return
			}
			item := parse_value(p, depth + 1) or_return
			append(&members, Member{key, item})
			skip_space(p)
			if literal(p, "}") {
				return Value{kind = .Object, members = members[:]}, true
			}
			if !literal(p, ",") {
				return
			}
		}
	}
	return parse_number(p)
}

@(private)
digits :: proc(p: ^Parser) -> int {
	start := p.at
	for p.at < len(p.data) && p.data[p.at] >= '0' && p.data[p.at] <= '9' {
		p.at += 1
	}
	return p.at - start
}

@(private)
parse_number :: proc(p: ^Parser) -> (v: Value, ok: bool) {
	start := p.at
	negative := literal(p, "-")
	whole := p.at
	n := digits(p)
	if n == 0 || (n > 1 && p.data[whole] == '0') {
		return
	}
	integral := true
	if literal(p, ".") {
		integral = false
		if digits(p) == 0 {
			return
		}
	}
	if p.at < len(p.data) && (p.data[p.at] == 'e' || p.data[p.at] == 'E') {
		integral = false
		p.at += 1
		if p.at < len(p.data) && (p.data[p.at] == '+' || p.data[p.at] == '-') {
			p.at += 1
		}
		if digits(p) == 0 {
			return
		}
	}
	text := p.data[start:p.at]
	if integral && !(negative && text == "-0") && integer_fits(p.data[whole:p.at], negative) {
		return Value{kind = .Int, text = strings.clone(text)}, true
	}
	cloned := strings.clone_to_cstring(text)
	// strtod of a failed copy would read address zero.
	if cloned == nil {
		return
	}
	f := libc.strtod(cloned, nil)
	// Overflow to infinity is out of range.
	if f - f != 0 {
		return
	}
	return Value{kind = .Float, float = f}, true
}

@(private)
integer_fits :: proc(magnitude: string, negative: bool) -> bool {
	limit := "9223372036854775808" if negative else "18446744073709551615"
	if len(magnitude) != len(limit) {
		return len(magnitude) < len(limit)
	}
	return magnitude <= limit
}

@(private)
hex_value :: proc(s: string) -> (rune, bool) {
	if len(s) < 4 {
		return 0, false
	}
	v: rune
	for i in 0 ..< 4 {
		c := s[i]
		switch c {
		case '0' ..= '9':
			v = v * 16 + rune(c - '0')
		case 'a' ..= 'f':
			v = v * 16 + rune(c - 'a' + 10)
		case 'A' ..= 'F':
			v = v * 16 + rune(c - 'A' + 10)
		case:
			return 0, false
		}
	}
	return v, true
}

@(private)
parse_string :: proc(p: ^Parser) -> (s: string, ok: bool) {
	p.at += 1
	b := strings.builder_make()
	for p.at < len(p.data) {
		c := p.data[p.at]
		if c == '"' {
			p.at += 1
			return strings.to_string(b), true
		}
		if c < 0x20 {
			return
		}
		if c != '\\' {
			strings.write_byte(&b, c)
			p.at += 1
			continue
		}
		if p.at + 1 >= len(p.data) {
			return
		}
		e := p.data[p.at + 1]
		p.at += 2
		switch e {
		case '"', '\\', '/':
			strings.write_byte(&b, e)
		case 'b':
			strings.write_byte(&b, 8)
		case 'f':
			strings.write_byte(&b, 12)
		case 'n':
			strings.write_byte(&b, '\n')
		case 'r':
			strings.write_byte(&b, '\r')
		case 't':
			strings.write_byte(&b, '\t')
		case 'u':
			r := hex_value(p.data[p.at:]) or_return
			p.at += 4
			if r >= 0xdc00 && r <= 0xdfff {
				return
			}
			if r >= 0xd800 && r <= 0xdbff {
				if !literal(p, "\\u") {
					return
				}
				low := hex_value(p.data[p.at:]) or_return
				p.at += 4
				if low < 0xdc00 || low > 0xdfff {
					return
				}
				r = 0x10000 + (r - 0xd800) * 0x400 + (low - 0xdc00)
			}
			strings.write_rune(&b, r)
		case:
			return
		}
	}
	return
}

write_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"':
			strings.write_string(b, "\\\"")
		case '\\':
			strings.write_string(b, "\\\\")
		case 8:
			strings.write_string(b, "\\b")
		case 12:
			strings.write_string(b, "\\f")
		case '\n':
			strings.write_string(b, "\\n")
		case '\r':
			strings.write_string(b, "\\r")
		case '\t':
			strings.write_string(b, "\\t")
		case:
			if c < 0x20 {
				strings.write_string(b, "\\u00")
				strings.write_byte(b, hex_digit(c >> 4))
				strings.write_byte(b, hex_digit(c & 15))
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

write_int :: proc(b: ^strings.Builder, v: i64) {
	buf: [32]u8
	strings.write_string(b, strconv.write_int(buf[:], v, 10))
}

// Shortest round-trip digits. Magnitudes outside 0.0001 to 2^53 use a signed
// two digit exponent, all others use plain decimal.
write_float :: proc(b: ^strings.Builder, f: f64) {
	raw: [48]u8
	for precision in 0 ..= 16 {
		_ = libc.snprintf(raw_data(raw[:]), len(raw), "%.*e", i32(precision), f)
		if libc.strtod(cstring(&raw[0]), nil) == f {
			break
		}
	}
	text := string(cstring(&raw[0]))
	if text[0] == '-' {
		strings.write_byte(b, '-')
		text = text[1:]
	}
	mark := strings.index_byte(text, 'e')
	exponent, _ := strconv.parse_int(strings.trim_prefix(text[mark + 1:], "+"), 10)
	digit: [24]u8
	n := 0
	for i in 0 ..< mark {
		if text[i] != '.' {
			digit[n] = text[i]
			n += 1
		}
	}
	for n > 1 && digit[n - 1] == '0' {
		n -= 1
	}
	magnitude := f if f >= 0 else -f
	if magnitude != 0 && (magnitude < 0.0001 || magnitude > 9_007_199_254_740_992.0) {
		strings.write_byte(b, digit[0])
		if n > 1 {
			strings.write_byte(b, '.')
			strings.write_string(b, string(digit[1:n]))
		}
		strings.write_byte(b, 'e')
		strings.write_byte(b, '-' if exponent < 0 else '+')
		abs := exponent if exponent >= 0 else -exponent
		if abs < 10 {
			strings.write_byte(b, '0')
		}
		write_int(b, i64(abs))
		return
	}
	if magnitude == 0 {
		strings.write_byte(b, '0')
		return
	}
	if exponent < 0 {
		strings.write_string(b, "0.")
		for _ in 0 ..< -exponent - 1 {
			strings.write_byte(b, '0')
		}
		strings.write_string(b, string(digit[:n]))
		return
	}
	for i in 0 ..= exponent {
		strings.write_byte(b, digit[i] if i < n else '0')
	}
	if n > exponent + 1 {
		strings.write_byte(b, '.')
		strings.write_string(b, string(digit[exponent + 1:n]))
	}
}

// Members ordered by key bytes. The last duplicate wins.
sorted_members :: proc(members: []Member, allocator := context.allocator) -> []Member {
	sorted := slice.clone(members, allocator)
	slice.stable_sort_by(sorted, proc(a, b: Member) -> bool {return a.key < b.key})
	n := 0
	for m, i in sorted {
		if i + 1 < len(sorted) && sorted[i + 1].key == m.key {
			continue
		}
		sorted[n] = m
		n += 1
	}
	return sorted[:n]
}

write_canonical :: proc(b: ^strings.Builder, v: Value) {
	switch v.kind {
	case .Null:
		strings.write_string(b, "null")
	case .Bool:
		strings.write_string(b, "true" if v.boolean else "false")
	case .Int:
		strings.write_string(b, v.text)
	case .Float:
		write_float(b, v.float)
	case .String:
		write_string(b, v.text)
	case .Array:
		strings.write_byte(b, '[')
		for item, i in v.items {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			write_canonical(b, item)
		}
		strings.write_byte(b, ']')
	case .Object:
		strings.write_byte(b, '{')
		for m, i in sorted_members(v.members) {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			write_string(b, m.key)
			strings.write_byte(b, ':')
			write_canonical(b, m.value)
		}
		strings.write_byte(b, '}')
	}
}

canonical :: proc(v: Value, allocator := context.allocator) -> string {
	context.allocator = allocator
	b := strings.builder_make()
	write_canonical(&b, v)
	return strings.to_string(b)
}

// The last member with this key.
member :: proc(v: Value, key: string) -> (Value, bool) {
	if v.kind != .Object {
		return {}, false
	}
	#reverse for m in v.members {
		if m.key == key {
			return m.value, true
		}
	}
	return {}, false
}

integer :: proc(v: Value) -> (i64, bool) {
	if v.kind != .Int {
		return 0, false
	}
	if len(v.text) > 19 {
		limit := "-9223372036854775808" if v.text[0] == '-' else "9223372036854775807"
		if len(v.text) > len(limit) || (len(v.text) == len(limit) && v.text > limit) {
			return 0, false
		}
	} else if len(v.text) == 19 && v.text[0] != '-' && v.text > "9223372036854775807" {
		return 0, false
	}
	return strconv.parse_i64(v.text, 10)
}
