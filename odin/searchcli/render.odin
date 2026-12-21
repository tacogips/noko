package searchcli

// Immutable output. Rows are rendered into one buffer before anything is
// written. Stored text is data: control, C1 and bidirectional-control scalars
// are escaped in both formats and nothing is ever interpreted.

import "core:mem"
import "core:unicode/utf8"

@(private)
HEX := "0123456789abcdef"

@(private)
Out :: struct {
	buf: [dynamic]u8,
	ok:  bool,
}

@(private)
out_put :: proc(o: ^Out, s: string) {
	if !o.ok {return}
	for i in 0 ..< len(s) {
		if _, err := append(&o.buf, s[i]); err != .None {
			o.ok = false
			return
		}
	}
}

@(private)
out_hex :: proc(o: ^Out, prefix: string, v: u32, digits: int) {
	out_put(o, prefix)
	tmp: [8]u8
	x := v
	for i := digits - 1; i >= 0; i -= 1 {
		tmp[i] = HEX[x & 0xF]
		x >>= 4
	}
	out_put(o, string(tmp[:digits]))
}

// Scalars that must never reach a terminal or consumer raw.
@(private)
hazardous :: proc "contextless" (r: rune) -> bool {
	switch {
	case r < 0x20, r == 0x7f, r >= 0x80 && r <= 0x9f: return true
	case r == 0x061C, r == 0x200E, r == 0x200F: return true
	case r >= 0x202A && r <= 0x202E: return true
	case r >= 0x2066 && r <= 0x2069: return true
	case r == 0x2028, r == 0x2029, r == 0xFEFF: return true
	}
	return false
}

@(private)
put_text_escaped :: proc(o: ^Out, s: string) {
	at := 0
	for at < len(s) {
		r, size := utf8.decode_rune_in_string(s[at:])
		if r == utf8.RUNE_ERROR && size <= 1 {
			out_put(o, "\\ufffd")
			at += 1
			continue
		}
		switch {
		case r == '\\': out_put(o, "\\\\")
		case r == '\n': out_put(o, "\\n")
		case r == '\r': out_put(o, "\\r")
		case r == '\t': out_put(o, "\\t")
		case hazardous(r):
			out_hex(o, "\\u{", u32(r), 4)
			out_put(o, "}")
		case: out_put(o, s[at:at + size])
		}
		at += size
	}
}

@(private)
put_json_string :: proc(o: ^Out, s: string) {
	out_put(o, "\"")
	at := 0
	for at < len(s) {
		r, size := utf8.decode_rune_in_string(s[at:])
		if r == utf8.RUNE_ERROR && size <= 1 {
			out_put(o, "\\ufffd")
			at += 1
			continue
		}
		switch {
		case r == '"': out_put(o, "\\\"")
		case r == '\\': out_put(o, "\\\\")
		case r == '\n': out_put(o, "\\n")
		case r == '\r': out_put(o, "\\r")
		case r == '\t': out_put(o, "\\t")
		case hazardous(r): out_hex(o, "\\u", u32(r), 4)
		case: out_put(o, s[at:at + size])
		}
		at += size
	}
	out_put(o, "\"")
}

@(private)
put_int :: proc(o: ^Out, v: int) {
	if v == 0 {
		out_put(o, "0")
		return
	}
	digits: [20]u8
	n := 0
	x := u64(v)
	for x > 0 {
		digits[n] = u8('0' + x % 10)
		n += 1
		x /= 10
	}
	for n > 0 {
		n -= 1
		out_put(o, string(digits[n:n + 1]))
	}
}

// The whole output for rows in the chosen format. The caller releases it with
// delete. ok is false when the buffer could not grow, with nothing returned.
render :: proc(rows: []Row, format: Output, allocator: mem.Allocator) -> (text: []u8, ok: bool) {
	o := Out{buf = make([dynamic]u8, allocator), ok = true}
	switch format {
	case .Json:
		out_put(&o, "{\"results\":[")
		for row, i in rows {
			if i > 0 {out_put(&o, ",")}
			out_put(&o, "{\"doc_key\":")
			put_json_string(&o, row.doc_key)
			out_put(&o, ",\"rank\":")
			put_int(&o, row.rank)
			out_put(&o, ",\"snippet\":")
			put_json_string(&o, row.snippet)
			out_put(&o, ",\"title\":")
			put_json_string(&o, row.title)
			out_put(&o, "}")
		}
		out_put(&o, "]}\n")
	case .Text:
		if len(rows) == 0 {
			out_put(&o, "no results\n")
		}
		for row in rows {
			put_int(&o, row.rank)
			out_put(&o, ". ")
			put_text_escaped(&o, row.doc_key)
			out_put(&o, "  ")
			put_text_escaped(&o, row.title)
			out_put(&o, "\n    ")
			put_text_escaped(&o, row.snippet)
			out_put(&o, "\n")
		}
	}
	if !o.ok {
		delete(o.buf)
		return nil, false
	}
	return o.buf[:], true
}
