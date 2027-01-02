#+build darwin
// Strict JSON reader and bounded compact writer for workflow nodes.
//
// The reader accepts one complete UTF-8 document. It rejects duplicate object
// names, lone surrogates, raw control bytes, numbers outside signed 64 bits or
// finite doubles, deeper nesting than MAX_PARSE_DEPTH and trailing bytes.
// Every allocation uses the allocator given to the call.
//
// The writer counts every byte against a budget before it copies, so one
// byte over the budget fails without a partial document.
package recordworkflow

import client ".."
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:unicode/utf8"

MAX_PARSE_DEPTH :: 128
MAX_WRITE_DEPTH :: 256

Parse_Error :: enum u8 {
	None,
	Invalid,
	Resource,
}

@(private)
Parser :: struct {
	src:   string,
	at:    int,
	alloc: mem.Allocator,
}

@(private)
skip_space :: proc(p: ^Parser) {
	for p.at < len(p.src) {
		switch p.src[p.at] {
		case ' ', '\t', '\n', '\r':
			p.at += 1
		case:
			return
		}
	}
}

@(private)
peek :: proc(p: ^Parser) -> u8 {
	if p.at < len(p.src) {
		return p.src[p.at]
	}
	return 0
}

// Parse one whole document.
parse_document :: proc(text: string, allocator: mem.Allocator) -> (v: json.Value, err: Parse_Error) {
	if !utf8.valid_string(text) {
		return nil, .Invalid
	}
	p := Parser {
		src   = text,
		alloc = allocator,
	}
	v = parse_value(&p, 0) or_return
	skip_space(&p)
	if p.at != len(p.src) {
		return nil, .Invalid
	}
	return v, .None
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> (v: json.Value, err: Parse_Error) {
	skip_space(p)
	if p.at >= len(p.src) {
		return nil, .Invalid
	}
	switch p.src[p.at] {
	case '{':
		return parse_object(p, depth)
	case '[':
		return parse_array(p, depth)
	case '"':
		s := parse_string(p) or_return
		return json.String(s), .None
	case 't':
		return parse_literal(p, "true", json.Boolean(true))
	case 'f':
		return parse_literal(p, "false", json.Boolean(false))
	case 'n':
		return parse_literal(p, "null", json.Null(nil))
	}
	return parse_number(p)
}

@(private)
parse_literal :: proc(p: ^Parser, word: string, v: json.Value) -> (json.Value, Parse_Error) {
	if len(p.src) - p.at < len(word) || p.src[p.at:p.at + len(word)] != word {
		return nil, .Invalid
	}
	p.at += len(word)
	return v, .None
}

@(private)
parse_object :: proc(p: ^Parser, depth: int) -> (v: json.Value, err: Parse_Error) {
	if depth >= MAX_PARSE_DEPTH {
		return nil, .Invalid
	}
	p.at += 1
	obj, merr := make(json.Object, 0, p.alloc)
	if merr != nil {
		return nil, .Resource
	}
	skip_space(p)
	if peek(p) == '}' {
		p.at += 1
		return obj, .None
	}
	for {
		skip_space(p)
		if peek(p) != '"' {
			return nil, .Invalid
		}
		key := parse_string(p) or_return
		if key in obj {
			return nil, .Invalid
		}
		skip_space(p)
		if peek(p) != ':' {
			return nil, .Invalid
		}
		p.at += 1
		item := parse_value(p, depth + 1) or_return
		obj[key] = item
		skip_space(p)
		c := peek(p)
		p.at += 1
		if c == '}' {
			return obj, .None
		}
		if c != ',' {
			return nil, .Invalid
		}
	}
}

@(private)
parse_array :: proc(p: ^Parser, depth: int) -> (v: json.Value, err: Parse_Error) {
	if depth >= MAX_PARSE_DEPTH {
		return nil, .Invalid
	}
	p.at += 1
	items := make([dynamic]json.Value, 0, p.alloc)
	skip_space(p)
	if peek(p) == ']' {
		p.at += 1
		return json.Array(items), .None
	}
	for {
		item := parse_value(p, depth + 1) or_return
		if _, aerr := append(&items, item); aerr != nil {
			return nil, .Resource
		}
		skip_space(p)
		c := peek(p)
		p.at += 1
		if c == ']' {
			return json.Array(items), .None
		}
		if c != ',' {
			return nil, .Invalid
		}
	}
}

@(private)
hex_digit :: proc(c: u8) -> (v: u32, ok: bool) {
	switch c {
	case '0' ..= '9':
		return u32(c - '0'), true
	case 'a' ..= 'f':
		return u32(c - 'a') + 10, true
	case 'A' ..= 'F':
		return u32(c - 'A') + 10, true
	}
	return 0, false
}

@(private)
read_unit :: proc(p: ^Parser) -> (u: u32, ok: bool) {
	if len(p.src) - p.at < 4 {
		return 0, false
	}
	for i in 0 ..< 4 {
		d, dok := hex_digit(p.src[p.at + i])
		if !dok {
			return 0, false
		}
		u = u << 4 | d
	}
	p.at += 4
	return u, true
}

// One escape after the backslash. Surrogates must pair.
@(private)
parse_escape :: proc(p: ^Parser, buf: ^[dynamic]u8) -> (ok: bool) {
	if p.at >= len(p.src) {
		return false
	}
	c := p.src[p.at]
	p.at += 1
	r: rune
	switch c {
	case '"', '\\', '/':
		r = rune(c)
	case 'b':
		r = '\b'
	case 'f':
		r = '\f'
	case 'n':
		r = '\n'
	case 'r':
		r = '\r'
	case 't':
		r = '\t'
	case 'u':
		u := read_unit(p) or_return
		if u >= 0xDC00 && u <= 0xDFFF {
			return false
		}
		if u >= 0xD800 && u <= 0xDBFF {
			if len(p.src) - p.at < 2 || p.src[p.at] != '\\' || p.src[p.at + 1] != 'u' {
				return false
			}
			p.at += 2
			low := read_unit(p) or_return
			if low < 0xDC00 || low > 0xDFFF {
				return false
			}
			u = 0x10000 + (u - 0xD800) << 10 + (low - 0xDC00)
		}
		r = rune(u)
	case:
		return false
	}
	enc, n := utf8.encode_rune(r)
	_, err := append(buf, ..enc[:n])
	return err == nil
}

@(private)
parse_string :: proc(p: ^Parser) -> (s: string, err: Parse_Error) {
	p.at += 1
	buf := make([dynamic]u8, 0, 16, p.alloc)
	for {
		if p.at >= len(p.src) {
			return "", .Invalid
		}
		c := p.src[p.at]
		p.at += 1
		switch {
		case c == '"':
			return string(buf[:]), .None
		case c < 0x20:
			return "", .Invalid
		case c == '\\':
			if !parse_escape(p, &buf) {
				return "", .Invalid
			}
		case:
			if _, aerr := append(&buf, c); aerr != nil {
				return "", .Resource
			}
		}
	}
}

@(private)
digits :: proc(p: ^Parser) -> int {
	n := 0
	for p.at < len(p.src) && p.src[p.at] >= '0' && p.src[p.at] <= '9' {
		p.at += 1
		n += 1
	}
	return n
}

@(private)
parse_number :: proc(p: ^Parser) -> (v: json.Value, err: Parse_Error) {
	start := p.at
	whole := true
	if peek(p) == '-' {
		p.at += 1
	}
	if peek(p) == '0' {
		p.at += 1
	} else if digits(p) == 0 {
		return nil, .Invalid
	}
	if peek(p) == '.' {
		whole = false
		p.at += 1
		if digits(p) == 0 {
			return nil, .Invalid
		}
	}
	if peek(p) == 'e' || peek(p) == 'E' {
		whole = false
		p.at += 1
		if peek(p) == '+' || peek(p) == '-' {
			p.at += 1
		}
		if digits(p) == 0 {
			return nil, .Invalid
		}
	}
	text := p.src[start:p.at]
	if whole {
		n, ok := strconv.parse_i64(text)
		if !ok {
			return nil, .Invalid
		}
		return json.Integer(n), .None
	}
	f, ok := strconv.parse_f64(text)
	if !ok || math.is_inf(f) || math.is_nan(f) {
		return nil, .Invalid
	}
	return json.Float(f), .None
}

// A compact writer with a byte budget. In count mode nothing is stored.
Out :: struct {
	buf:   [dynamic]u8,
	left:  int,
	used:  int,
	count: bool,
	fail:  client.Status,
}

out_make :: proc(budget: int, allocator: mem.Allocator, count := false) -> Out {
	o := Out {
		left  = budget,
		count = count,
	}
	if !count {
		o.buf = make([dynamic]u8, 0, 256, allocator)
	}
	return o
}

// Charge before copying. Equality fits and one byte over fails.
put :: proc(o: ^Out, s: string) {
	if o.fail != .None {
		return
	}
	if len(s) > o.left {
		o.fail = .Too_Large
		return
	}
	o.left -= len(s)
	o.used += len(s)
	if o.count {
		return
	}
	if _, err := append_string(&o.buf, s); err != nil {
		o.fail = .Resource
	}
}

@(private)
HEX_DIGITS :: "0123456789abcdef"

put_quoted :: proc(o: ^Out, s: string) {
	put(o, `"`)
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		esc: string
		unit: [6]u8
		switch {
		case c == '"':
			esc = `\"`
		case c == '\\':
			esc = `\\`
		case c == '\n':
			esc = `\n`
		case c == '\r':
			esc = `\r`
		case c == '\t':
			esc = `\t`
		case c < 0x20:
			digits := HEX_DIGITS
			unit = {'\\', 'u', '0', '0', digits[c >> 4], digits[c & 15]}
			esc = string(unit[:])
		case:
			continue
		}
		put(o, s[start:i])
		put(o, esc)
		start = i + 1
	}
	put(o, s[start:])
	put(o, `"`)
}

put_u64 :: proc(o: ^Out, v: u64) {
	buf: [24]u8
	put(o, decimal(buf[:], v, false))
}

put_int :: proc(o: ^Out, v: int) {
	buf: [24]u8
	if v < 0 {
		// Negate in unsigned space so the most negative value is exact.
		put(o, decimal(buf[:], u64(-(i64(v) + 1)) + 1, true))
		return
	}
	put(o, decimal(buf[:], u64(v), false))
}

// Base ten text of v written at the end of buf. buf holds at least 21 bytes.
@(private)
decimal :: proc(buf: []u8, v: u64, negative: bool) -> string {
	i := len(buf)
	n := v
	for {
		i -= 1
		buf[i] = u8('0' + n % 10)
		n /= 10
		if n == 0 {
			break
		}
	}
	if negative {
		i -= 1
		buf[i] = '-'
	}
	return string(buf[i:])
}

@(private)
put_float :: proc(o: ^Out, f: f64) {
	buf: [64]u8
	text := fmt.bprintf(buf[:], "%v", f)
	put(o, text)
	whole := true
	for c in transmute([]u8)text {
		if c == '.' || c == 'e' {
			whole = false
		}
	}
	if whole {
		put(o, ".0")
	}
}

put_value :: proc(o: ^Out, v: json.Value, depth := 0) {
	if depth > MAX_WRITE_DEPTH {
		o.fail = .Invalid
		return
	}
	switch x in v {
	case json.Null:
		put(o, "null")
	case json.Boolean:
		put(o, "true" if x else "false")
	case json.Integer:
		put_int(o, int(x))
	case json.Float:
		put_float(o, f64(x))
	case json.String:
		put_quoted(o, string(x))
	case json.Array:
		put(o, "[")
		for e, i in x {
			if i > 0 {
				put(o, ",")
			}
			put_value(o, e, depth + 1)
		}
		put(o, "]")
	case json.Object:
		put(o, "{")
		// Names are written in byte order so the text is deterministic.
		names, nerr := make([]string, len(x), context.allocator)
		if nerr != nil {
			if o.fail == .None {
				o.fail = .Resource
			}
			return
		}
		defer delete(names, context.allocator)
		at := 0
		for k in x {
			names[at] = k
			at += 1
		}
		slice.sort(names)
		for k, n in names {
			if n > 0 {
				put(o, ",")
			}
			put_quoted(o, k)
			put(o, ":")
			put_value(o, x[k], depth + 1)
		}
		put(o, "}")
	case:
		put(o, "null")
	}
}

// Compact byte size of a value, or Too_Large above limit.
compact_size :: proc(v: json.Value, limit: int) -> (n: int, st: client.Status) {
	o := out_make(limit, context.allocator, true)
	put_value(&o, v)
	return o.used, o.fail
}

// Compact text of a value in the given allocator, or a failure status.
compact_text :: proc(v: json.Value, limit: int, allocator: mem.Allocator) -> (text: string, st: client.Status) {
	o := out_make(limit, allocator)
	put_value(&o, v)
	if o.fail != .None {
		return "", o.fail
	}
	return string(o.buf[:]), .None
}
