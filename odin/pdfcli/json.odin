package pdfcli

// JSON line writer (design section 8). One growing buffer owned through the
// allocator given to `writer_init`. The writer refuses to grow past `limit`
// (`over`) and records an allocation failure (`oom`); after either flag every
// append is a no-op, so the caller checks once at the end.

import "core:mem"

Writer :: struct {
	buf:   [dynamic]u8,
	limit: int,
	oom:   bool,
	over:  bool,
}

writer_init :: proc(w: ^Writer, limit: int, a: mem.Allocator) -> bool {
	buf, err := make([dynamic]u8, 0, 256, a)
	if err != nil {
		w.oom = true
		return false
	}
	w.buf = buf
	w.limit = limit
	return true
}

writer_destroy :: proc(w: ^Writer) {
	delete(w.buf)
	w.buf = nil
}

writer_ok :: proc "contextless" (w: ^Writer) -> bool {
	return !w.oom && !w.over
}

w_bytes :: proc(w: ^Writer, data: []u8) {
	if w.oom || w.over {
		return
	}
	if len(w.buf) + len(data) > w.limit {
		w.over = true
		return
	}
	if _, err := append(&w.buf, ..data); err != nil {
		w.oom = true
	}
}

w_str :: proc(w: ^Writer, s: string) {
	w_bytes(w, transmute([]u8)s)
}

w_byte :: proc(w: ^Writer, b: u8) {
	one := [1]u8{b}
	w_bytes(w, one[:])
}

// Decimal, no sign, no exponent.
w_u64 :: proc(w: ^Writer, v: u64) {
	tmp: [20]u8
	k := len(tmp)
	n := v
	for {
		k -= 1
		tmp[k] = u8('0') + u8(n % 10)
		n /= 10
		if n == 0 {
			break
		}
	}
	w_bytes(w, tmp[k:])
}

// milli / 1000, then, if the remainder is not zero, "." and the three-digit
// fraction without trailing zeros: 160000 -> 160, 595276 -> 595.276, 1 -> 0.001.
w_milli :: proc(w: ^Writer, milli: u64) {
	w_u64(w, milli / 1000)
	frac := milli % 1000
	if frac == 0 {
		return
	}
	digits := [3]u8{u8('0') + u8(frac / 100), u8('0') + u8((frac / 10) % 10), u8('0') + u8(frac % 10)}
	n := 3
	for n > 0 && digits[n - 1] == '0' {
		n -= 1
	}
	w_byte(w, '.')
	w_bytes(w, digits[:n])
}

@(private)
HEX := "0123456789abcdef"

// The value of a JSON string, without the quotes. Input is valid UTF-8.
// U+2028 and U+2029 (bytes E2 80 A8 and E2 80 A9) are written as the six-byte
// escapes, built here from a backslash, a `u` and four digits.
w_escaped :: proc(w: ^Writer, data: []u8) {
	k := 0
	for k < len(data) {
		c := data[k]
		switch {
		case c == '"':
			w_str(w, "\\\"")
		case c == '\\':
			w_str(w, "\\\\")
		case c == 0x08:
			w_str(w, "\\b")
		case c == 0x0C:
			w_str(w, "\\f")
		case c == 0x0A:
			w_str(w, "\\n")
		case c == 0x0D:
			w_str(w, "\\r")
		case c == 0x09:
			w_str(w, "\\t")
		case c < 0x20 || c == 0x7F:
			esc := [6]u8{'\\', 'u', '0', '0', HEX[c >> 4], HEX[c & 0x0F]}
			w_bytes(w, esc[:])
		case c == 0xE2 && k + 2 < len(data) && data[k + 1] == 0x80 && (data[k + 2] == 0xA8 || data[k + 2] == 0xA9):
			sep := [6]u8{'\\', 'u', '2', '0', '2', '8' if data[k + 2] == 0xA8 else '9'}
			w_bytes(w, sep[:])
			k += 2
		case:
			w_byte(w, c)
		}
		k += 1
	}
}

// Output bound of design section 8.3.
output_limit :: proc "contextless" (command: Command, selected: u32, max_text_bytes: u64) -> int {
	switch command {
	case .Info, .Outline, .None: // outline: outline_output_limit
		return 256
	case .Pages:
		return 256 + 96 * int(selected)
	case .Text:
		return 256 + 96 * int(selected) + 6 * int(max_text_bytes)
	}
	return 256
}
