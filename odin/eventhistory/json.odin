package eventhistory

import "base:runtime"
import "core:strconv"
import "core:unicode/utf8"

// Strict RFC 8259 parsing of one record into reusable scratch, and canonical
// rendering in the serde_json spelling with recursively sorted object keys.

@(private)
Json_Kind :: enum u8 {
	Null,
	False,
	True,
	Number,
	String,
	Array,
	Object,
}

@(private)
Node :: struct {
	kind:             Json_Kind,
	// Decoded bytes in text for a string, source bytes in src for a number.
	start, end:       int,
	key_start, key_end: int,
	first, next:      i32,
}

@(private)
Doc :: struct {
	src:   []u8,
	pos:   int,
	nodes: [dynamic]Node,
	text:  [dynamic]u8,
	order: [dynamic]i32, // sort scratch, used as a stack
	err:   Error,
}

@(private)
doc_init :: proc(d: ^Doc, allocator := context.allocator) -> bool {
	e1, e2, e3: runtime.Allocator_Error
	d.nodes, e1 = make([dynamic]Node, 0, 64, allocator)
	d.text, e2 = make([dynamic]u8, 0, 256, allocator)
	d.order, e3 = make([dynamic]i32, 0, 64, allocator)
	return e1 == nil && e2 == nil && e3 == nil
}

@(private)
doc_destroy :: proc(d: ^Doc) {
	delete(d.nodes)
	delete(d.text)
	delete(d.order)
}

@(private)
doc_fail :: proc(d: ^Doc, err: Error) -> bool {
	if d.err == .None {
		d.err = err
	}
	return false
}

@(private)
put :: proc(out: ^[dynamic]u8, s: string) -> bool {
	n := len(out^)
	if _, e := append(out, s); e != nil {
		return false
	}
	return len(out^) == n + len(s)
}

@(private)
skip_space :: proc(d: ^Doc) {
	for d.pos < len(d.src) {
		switch d.src[d.pos] {
		case ' ', '\t', '\n', '\r':
			d.pos += 1
		case:
			return
		}
	}
}

// Parse exactly one value covering the whole record. The root is node 0.
@(private)
doc_parse :: proc(d: ^Doc, src: []u8) -> Error {
	d.src, d.pos, d.err = src, 0, .None
	clear(&d.nodes)
	clear(&d.text)
	clear(&d.order)
	if !utf8.valid_string(string(src)) {
		return .Invalid_Record
	}
	if _, ok := parse_value(d, 0); !ok {
		return d.err
	}
	skip_space(d)
	if d.pos != len(d.src) {
		return .Invalid_Record
	}
	return .None
}

@(private)
new_node :: proc(d: ^Doc, kind: Json_Kind) -> (i32, bool) {
	if len(d.nodes) >= MAX_RECORD_NODES {
		return -1, doc_fail(d, .Resource)
	}
	n := len(d.nodes)
	if _, e := append(&d.nodes, Node{kind = kind, first = -1, next = -1}); e != nil || len(d.nodes) != n + 1 {
		return -1, doc_fail(d, .Resource)
	}
	return i32(n), true
}

@(private)
literal :: proc(d: ^Doc, word: string, kind: Json_Kind) -> (i32, bool) {
	if len(d.src) - d.pos < len(word) || string(d.src[d.pos:d.pos + len(word)]) != word {
		return -1, doc_fail(d, .Invalid_Record)
	}
	d.pos += len(word)
	return new_node(d, kind)
}

@(private)
parse_value :: proc(d: ^Doc, depth: int) -> (i32, bool) {
	skip_space(d)
	if d.pos >= len(d.src) {
		return -1, doc_fail(d, .Invalid_Record)
	}
	c := d.src[d.pos]
	switch {
	case c == '{', c == '[':
		if depth >= MAX_DEPTH {
			return -1, doc_fail(d, .Invalid_Record)
		}
		return parse_container(d, depth + 1, c == '{')
	case c == '"':
		start, end, ok := parse_string(d)
		if !ok {
			return -1, false
		}
		n, nok := new_node(d, .String)
		if !nok {
			return -1, false
		}
		d.nodes[n].start, d.nodes[n].end = start, end
		return n, true
	case c == 't':
		return literal(d, "true", .True)
	case c == 'f':
		return literal(d, "false", .False)
	case c == 'n':
		return literal(d, "null", .Null)
	case c == '-', c >= '0' && c <= '9':
		return parse_number(d)
	}
	return -1, doc_fail(d, .Invalid_Record)
}

@(private)
parse_container :: proc(d: ^Doc, depth: int, object: bool) -> (i32, bool) {
	self, ok := new_node(d, object ? .Object : .Array)
	if !ok {
		return -1, false
	}
	close: u8 = object ? '}' : ']'
	d.pos += 1
	skip_space(d)
	if d.pos < len(d.src) && d.src[d.pos] == close {
		d.pos += 1
		return self, true
	}
	last: i32 = -1
	for {
		ks, ke: int
		if object {
			skip_space(d)
			if d.pos >= len(d.src) || d.src[d.pos] != '"' {
				return -1, doc_fail(d, .Invalid_Record)
			}
			kok: bool
			ks, ke, kok = parse_string(d)
			if !kok {
				return -1, false
			}
			skip_space(d)
			if d.pos >= len(d.src) || d.src[d.pos] != ':' {
				return -1, doc_fail(d, .Invalid_Record)
			}
			d.pos += 1
		}
		child, cok := parse_value(d, depth)
		if !cok {
			return -1, false
		}
		d.nodes[child].key_start, d.nodes[child].key_end = ks, ke
		if last < 0 {
			d.nodes[self].first = child
		} else {
			d.nodes[last].next = child
		}
		last = child
		skip_space(d)
		if d.pos >= len(d.src) {
			return -1, doc_fail(d, .Invalid_Record)
		}
		if d.src[d.pos] == close {
			d.pos += 1
			return self, true
		}
		if d.src[d.pos] != ',' {
			return -1, doc_fail(d, .Invalid_Record)
		}
		d.pos += 1
	}
}

@(private)
hex4 :: proc(d: ^Doc) -> (value: u32, ok: bool) {
	if len(d.src) - d.pos < 4 {
		return 0, false
	}
	for _ in 0 ..< 4 {
		c := d.src[d.pos]
		switch {
		case c >= '0' && c <= '9': value = value * 16 + u32(c - '0')
		case c >= 'a' && c <= 'f': value = value * 16 + u32(c - 'a') + 10
		case c >= 'A' && c <= 'F': value = value * 16 + u32(c - 'A') + 10
		case: return 0, false
		}
		d.pos += 1
	}
	return value, true
}

@(private)
parse_string :: proc(d: ^Doc) -> (start, end: int, ok: bool) {
	d.pos += 1
	start = len(d.text)
	for {
		if d.pos >= len(d.src) {
			return 0, 0, doc_fail(d, .Invalid_Record)
		}
		run := d.pos
		for d.pos < len(d.src) && d.src[d.pos] != '"' && d.src[d.pos] != '\\' && d.src[d.pos] >= 0x20 {
			d.pos += 1
		}
		if d.pos > run && !put(&d.text, string(d.src[run:d.pos])) {
			return 0, 0, doc_fail(d, .Resource)
		}
		if d.pos >= len(d.src) || d.src[d.pos] < 0x20 {
			return 0, 0, doc_fail(d, .Invalid_Record)
		}
		if d.src[d.pos] == '"' {
			d.pos += 1
			return start, len(d.text), true
		}
		d.pos += 1
		if d.pos >= len(d.src) {
			return 0, 0, doc_fail(d, .Invalid_Record)
		}
		e := d.src[d.pos]
		d.pos += 1
		one: [1]u8
		switch e {
		case '"', '\\', '/': one[0] = e
		case 'b': one[0] = 0x08
		case 'f': one[0] = 0x0c
		case 'n': one[0] = '\n'
		case 'r': one[0] = '\r'
		case 't': one[0] = '\t'
		case 'u':
			code, hok := hex4(d)
			if !hok || (code >= 0xdc00 && code <= 0xdfff) {
				return 0, 0, doc_fail(d, .Invalid_Record)
			}
			if code >= 0xd800 && code <= 0xdbff {
				if len(d.src) - d.pos < 2 || d.src[d.pos] != '\\' || d.src[d.pos + 1] != 'u' {
					return 0, 0, doc_fail(d, .Invalid_Record)
				}
				d.pos += 2
				low, lok := hex4(d)
				if !lok || low < 0xdc00 || low > 0xdfff {
					return 0, 0, doc_fail(d, .Invalid_Record)
				}
				code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00)
			}
			bytes, n := utf8.encode_rune(rune(code))
			if !put(&d.text, string(bytes[:n])) {
				return 0, 0, doc_fail(d, .Resource)
			}
			continue
		case:
			return 0, 0, doc_fail(d, .Invalid_Record)
		}
		if !put(&d.text, string(one[:])) {
			return 0, 0, doc_fail(d, .Resource)
		}
	}
}

@(private)
digits :: proc(d: ^Doc) -> int {
	n := 0
	for d.pos < len(d.src) && d.src[d.pos] >= '0' && d.src[d.pos] <= '9' {
		d.pos += 1
		n += 1
	}
	return n
}

// An integer token that serde_json keeps as u64 or i64.
@(private)
exact_integer :: proc(token: string) -> bool {
	negative := len(token) > 0 && token[0] == '-'
	body := negative ? token[1:] : token
	if len(body) == 0 || len(body) > 20 {
		return false
	}
	limit: u64 = negative ? u64(1) << 63 : max(u64)
	value: u64
	for i in 0 ..< len(body) {
		c := body[i]
		if c < '0' || c > '9' {
			return false
		}
		digit := u64(c - '0')
		if value > (limit - digit) / 10 {
			return false
		}
		value = value * 10 + digit
	}
	// "-0" is a float in serde_json.
	return !(negative && value == 0)
}

@(private)
parse_number :: proc(d: ^Doc) -> (i32, bool) {
	start := d.pos
	if d.src[d.pos] == '-' {
		d.pos += 1
	}
	if d.pos < len(d.src) && d.src[d.pos] == '0' {
		d.pos += 1
	} else if digits(d) == 0 {
		return -1, doc_fail(d, .Invalid_Record)
	}
	if d.pos < len(d.src) && d.src[d.pos] == '.' {
		d.pos += 1
		if digits(d) == 0 {
			return -1, doc_fail(d, .Invalid_Record)
		}
	}
	if d.pos < len(d.src) && (d.src[d.pos] == 'e' || d.src[d.pos] == 'E') {
		d.pos += 1
		if d.pos < len(d.src) && (d.src[d.pos] == '+' || d.src[d.pos] == '-') {
			d.pos += 1
		}
		if digits(d) == 0 {
			return -1, doc_fail(d, .Invalid_Record)
		}
	}
	token := string(d.src[start:d.pos])
	if !exact_integer(token) {
		value, ok := strconv.parse_f64(token)
		// Infinity and NaN fail this test.
		if !ok || value - value != 0 {
			return -1, doc_fail(d, .Invalid_Record)
		}
	}
	n, nok := new_node(d, .Number)
	if !nok {
		return -1, false
	}
	d.nodes[n].start, d.nodes[n].end = start, d.pos
	return n, true
}

// The member of an object named key, with the number of times it appears.
@(private)
member :: proc(d: ^Doc, object: i32, key: string) -> (node: i32, count: int) {
	node = -1
	for c := d.nodes[object].first; c >= 0; c = d.nodes[c].next {
		if string(d.text[d.nodes[c].key_start:d.nodes[c].key_end]) == key {
			node = c
			count += 1
		}
	}
	return
}

@(private)
node_string :: proc(d: ^Doc, n: i32) -> string {
	return string(d.text[d.nodes[n].start:d.nodes[n].end])
}

@(private)
render_string :: proc(out: ^[dynamic]u8, s: string) -> bool {
	hex := "0123456789abcdef"
	if !put(out, "\"") {
		return false
	}
	run := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 0x20 && c != '"' && c != '\\' {
			continue
		}
		if !put(out, s[run:i]) {
			return false
		}
		run = i + 1
		ok: bool
		switch c {
		case '"': ok = put(out, "\\\"")
		case '\\': ok = put(out, "\\\\")
		case 0x08: ok = put(out, "\\b")
		case 0x0c: ok = put(out, "\\f")
		case '\n': ok = put(out, "\\n")
		case '\r': ok = put(out, "\\r")
		case '\t': ok = put(out, "\\t")
		case:
			esc := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}
			ok = put(out, string(esc[:]))
		}
		if !ok {
			return false
		}
	}
	return put(out, s[run:]) && put(out, "\"")
}

@(private)
render_int :: proc(out: ^[dynamic]u8, value: i64) -> bool {
	buf: [24]u8
	n := len(buf)
	magnitude := value < 0 ? u64(-(value + 1)) + 1 : u64(value)
	for {
		n -= 1
		buf[n] = u8('0' + magnitude % 10)
		magnitude /= 10
		if magnitude == 0 {
			break
		}
	}
	if value < 0 {
		n -= 1
		buf[n] = '-'
	}
	return put(out, string(buf[n:]))
}

// Shortest round-trip digits laid out the way serde_json prints an f64.
@(private)
render_float :: proc(out: ^[dynamic]u8, token: string) -> bool {
	value, ok := strconv.parse_f64(token)
	if !ok || value - value != 0 {
		return false
	}
	buf: [64]u8
	text := strconv.write_float(buf[:], value, 'e', -1, 64)
	mantissa: [32]u8
	n, exponent, i := 0, 0, 0
	for i < len(text) && text[i] != 'e' {
		if text[i] >= '0' && text[i] <= '9' && n < len(mantissa) {
			mantissa[n] = text[i]
			n += 1
		}
		i += 1
	}
	sign := 1
	for i < len(text) {
		defer i += 1
		switch {
		case text[i] == '-': sign = -1
		case text[i] >= '0' && text[i] <= '9': exponent = exponent * 10 + int(text[i] - '0')
		}
	}
	exponent *= sign
	for n > 1 && mantissa[n - 1] == '0' {
		n -= 1
	}
	if n == 0 {
		return false
	}
	// The sign of zero comes from the source token.
	if len(token) > 0 && token[0] == '-' && !put(out, "-") {
		return false
	}
	digits_text := string(mantissa[:n])
	if value == 0 {
		return put(out, "0.0")
	}
	point := exponent + 1 // digits before the decimal point
	zeros := "0000000000000000"
	switch {
	case point >= n && point <= 16:
		return put(out, digits_text) && put(out, zeros[:point - n]) && put(out, ".0")
	case point > 0 && point <= 16:
		return put(out, digits_text[:point]) && put(out, ".") && put(out, digits_text[point:])
	case point > -5 && point <= 0:
		return put(out, "0.") && put(out, zeros[:-point]) && put(out, digits_text)
	}
	if !put(out, digits_text[:1]) {
		return false
	}
	if n > 1 && (!put(out, ".") || !put(out, digits_text[1:])) {
		return false
	}
	return put(out, "e") && render_int(out, i64(point - 1))
}

@(private)
key_of_node :: proc(d: ^Doc, n: i32) -> string {
	return string(d.text[d.nodes[n].key_start:d.nodes[n].key_end])
}

// Stable bottom-up merge sort of order[base:base+count] by member key.
@(private)
sort_members :: proc(d: ^Doc, base, count: int) -> bool {
	top := len(d.order)
	if resize(&d.order, top + count) != nil {
		return false
	}
	a := d.order[base:base + count]
	b := d.order[top:top + count]
	for width := 1; width < count; width *= 2 {
		for lo := 0; lo < count; lo += 2 * width {
			mid := min(lo + width, count)
			hi := min(lo + 2 * width, count)
			i, j := lo, mid
			for k in lo ..< hi {
				if i < mid && (j >= hi || key_of_node(d, a[i]) <= key_of_node(d, a[j])) {
					b[k] = a[i]
					i += 1
				} else {
					b[k] = a[j]
					j += 1
				}
			}
		}
		copy(a, b)
	}
	return resize(&d.order, top) == nil
}

@(private)
render_node :: proc(d: ^Doc, n: i32, out: ^[dynamic]u8) -> bool {
	if len(out^) > MAX_RETAINED_BYTES {
		return false
	}
	node := d.nodes[n]
	switch node.kind {
	case .Null: return put(out, "null")
	case .False: return put(out, "false")
	case .True: return put(out, "true")
	case .String: return render_string(out, node_string(d, n))
	case .Number:
		token := string(d.src[node.start:node.end])
		if exact_integer(token) {
			return put(out, token)
		}
		return render_float(out, token)
	case .Array:
		if !put(out, "[") {
			return false
		}
		for c := node.first; c >= 0; c = d.nodes[c].next {
			if c != node.first && !put(out, ",") {
				return false
			}
			if !render_node(d, c, out) {
				return false
			}
		}
		return put(out, "]")
	case .Object:
		base := len(d.order)
		for c := node.first; c >= 0; c = d.nodes[c].next {
			if _, e := append(&d.order, c); e != nil {
				return false
			}
		}
		count := len(d.order) - base
		if !sort_members(d, base, count) || !put(out, "{") {
			return false
		}
		written := false
		for i in 0 ..< count {
			c := d.order[base + i]
			// A repeated payload key keeps its last value, as serde_json does.
			if i + 1 < count && key_of_node(d, c) == key_of_node(d, d.order[base + i + 1]) {
				continue
			}
			if written && !put(out, ",") {
				return false
			}
			written = true
			if !render_string(out, key_of_node(d, c)) || !put(out, ":") || !render_node(d, c, out) {
				return false
			}
		}
		return put(out, "}") && resize(&d.order, base) == nil
	}
	return false
}
