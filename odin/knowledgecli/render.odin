package knowledgecli

import "core:mem"
import "core:unicode/utf8"

// Growing output buffer. A failed allocation poisons the buffer so nothing
// partial is ever written.
Out :: struct {
	buf:    [dynamic]u8,
	failed: bool,
}

bytes_of :: proc(s: string) -> []u8 {
	return transmute([]u8)s
}

out_make :: proc(a: mem.Allocator) -> Out {
	buf, err := make([dynamic]u8, 0, 256, a)
	return Out{buf = buf, failed = err != .None}
}

out_free :: proc(o: ^Out) {
	delete(o.buf)
	o^ = {}
}

put :: proc(o: ^Out, s: string) {
	if o.failed || len(s) == 0 {return}
	if _, err := append_elems(&o.buf, ..transmute([]u8)s); err != nil {o.failed = true}
}

@(private)
put_byte :: proc(o: ^Out, c: u8) {
	if o.failed {return}
	if _, err := append(&o.buf, c); err != nil {o.failed = true}
}

put_u64 :: proc(o: ^Out, v: u64) {
	digits: [20]u8
	n := 0
	x := v
	for {
		digits[n] = u8('0' + x % 10)
		n += 1
		x /= 10
		if x == 0 {break}
	}
	for i := n - 1; i >= 0; i -= 1 {put_byte(o, digits[i])}
}

@(private, rodata)
HEX := "0123456789abcdef"

@(private)
put_hex :: proc(o: ^Out, v: u32, width: int) {
	for i := width - 1; i >= 0; i -= 1 {put_byte(o, HEX[(v >> (u32(i) * 4)) & 15])}
}

// Controls, C1, line and paragraph separators, bidirectional controls, the
// byte order mark and undecodable bytes never reach a terminal or a log.
@(private)
unsafe_rune :: proc(r: rune) -> bool {
	switch {
	case r < 0x20, r == 0x7f: return true
	case r >= 0x80 && r <= 0x9f: return true
	case r == 0x61c, r == 0x200e, r == 0x200f, r == 0xfeff, r == utf8.RUNE_ERROR: return true
	case r >= 0x2028 && r <= 0x202e: return true
	case r >= 0x2066 && r <= 0x2069: return true
	}
	return false
}

@(private)
token_byte :: proc(c: u8) -> bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_'
}

@(private, rodata)
SECRET_PREFIXES := [4]string{"sk-", "ghp_", "xoxb-", "AKIA"}

// Length of a token-looking secret starting at i, else zero.
@(private)
secret_at :: proc(s: string, i: int) -> int {
	if i > 0 && token_byte(s[i - 1]) {return 0}
	for p in SECRET_PREFIXES {
		if len(s) - i >= len(p) && s[i:i + len(p)] == p {
			j := i + len(p)
			for j < len(s) && token_byte(s[j]) {j += 1}
			if j - i - len(p) >= 8 {return j - i}
		}
	}
	return 0
}

// Quote text for terminals (json false) or JSON (json true). Token-looking
// secrets become [REDACTED]; unsafe characters are escaped.
@(private)
put_quoted :: proc(o: ^Out, s: string, json: bool) {
	put_byte(o, '"')
	i := 0
	for i < len(s) {
		if hit := secret_at(s, i); hit > 0 {
			put(o, "[REDACTED]")
			i += hit
			continue
		}
		r, width := utf8.decode_rune_in_string(s[i:])
		switch {
		case r == '"' && width == 1: put(o, `\"`)
		case r == '\\' && width == 1: put(o, `\\`)
		case unsafe_rune(r):
			if json {
				put(o, `\u`)
				put_hex(o, u32(r), 4)
			} else {
				put(o, `\u{`)
				put_hex(o, u32(r), r > 0xffff ? 6 : 4)
				put_byte(o, '}')
			}
		case: put(o, s[i:i + width])
		}
		i += width
	}
	put_byte(o, '"')
}

Value :: union {
	u64,
	string,
	bool,
}
Field :: struct {
	key:   string,
	value: Value,
}
MAX_ROW_FIELDS :: 8
Row :: struct {
	fields: [MAX_ROW_FIELDS]Field,
	n:      int,
}

// A successful result, rendered as text or JSON from one description.
View :: struct {
	verb:     Verb,
	fields:   [dynamic]Field,
	rows_key: string, // JSON array name; empty when the verb has no rows
	rows:     [dynamic]Row,
	failed:   bool,
}

view_make :: proc(verb: Verb, a: mem.Allocator) -> View {
	fields, fe := make([dynamic]Field, a)
	rows, re := make([dynamic]Row, a)
	return View{verb = verb, fields = fields, rows = rows, failed = fe != .None || re != .None}
}

view_free :: proc(v: ^View) {
	delete(v.fields)
	delete(v.rows)
	v^ = {}
}

add :: proc(v: ^View, key: string, value: Value) {
	if _, err := append(&v.fields, Field{key, value}); err != nil {v.failed = true}
}

add_row :: proc(v: ^View, r: Row) {
	if _, err := append(&v.rows, r); err != nil {v.failed = true}
}

row_add :: proc(r: ^Row, key: string, value: Value) {
	if r.n < MAX_ROW_FIELDS {
		r.fields[r.n] = Field{key, value}
		r.n += 1
	}
}

@(private)
put_value :: proc(o: ^Out, v: Value, json: bool) {
	switch x in v {
	case u64:
		if json {put_byte(o, '"')}
		put_u64(o, x)
		if json {put_byte(o, '"')}
	case string: put_quoted(o, x, json)
	case bool: put(o, x ? "true" : "false")
	}
}

render_view :: proc(o: ^Out, v: ^View, mode: Output) {
	render_operation(o, v, mode, verb_name(v.verb))
}

@(private)
render_operation :: proc(o: ^Out, v: ^View, mode: Output, label: string) {
	if mode == .Json {
		put(o, `{"ok":true,"verb":"`)
		put(o, label)
		put_byte(o, '"')
		for f in v.fields {
			put(o, `,"`)
			put(o, f.key)
			put(o, `":`)
			put_value(o, f.value, true)
		}
		if len(v.rows_key) > 0 {
			put(o, `,"`)
			put(o, v.rows_key)
			put(o, `":[`)
			for &row, i in v.rows {
				if i > 0 {put_byte(o, ',')}
				put_byte(o, '{')
				for k in 0 ..< row.n {
					if k > 0 {put_byte(o, ',')}
					put_byte(o, '"')
					put(o, row.fields[k].key)
					put(o, `":`)
					put_value(o, row.fields[k].value, true)
				}
				put_byte(o, '}')
			}
			put_byte(o, ']')
		}
		put(o, "}\n")
		return
	}
	put(o, "knowledge ")
	put(o, label)
	put(o, ": ok\n")
	for f in v.fields {
		put(o, f.key)
		put(o, ": ")
		put_value(o, f.value, false)
		put_byte(o, '\n')
	}
	for &row in v.rows {
		put(o, "- ")
		for k in 0 ..< row.n {
			if k > 0 {put_byte(o, ' ')}
			put(o, row.fields[k].key)
			put_byte(o, '=')
			put_value(o, row.fields[k].value, false)
		}
		put_byte(o, '\n')
	}
}

// The error text goes to stderr; JSON when it was selected.
render_error :: proc(o: ^Out, oc: Outcome, mode: Output) {
	if mode == .Json {
		put(o, `{"ok":false,"reason":"`)
		put(o, oc.name)
		put(o, `","retry":"`)
		put(o, oc.retry)
		put(o, "\"}\n")
		return
	}
	put(o, "noko knowledge: error: ")
	put(o, oc.name)
	put(o, "\nretry: ")
	put(o, oc.retry)
	put_byte(o, '\n')
}
