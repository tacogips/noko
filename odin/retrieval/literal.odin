package retrieval

// Reversible tokenless representation for literal mode.
//
// Each scalar becomes a marker byte followed by six hexadecimal digits drawn
// from sixteen distinct ASCII punctuation symbols. None is a letter, digit,
// whitespace or the marker, so Hako sees a tokenless field and answers by its
// verified substring path for every query, including ASCII with word decoys.
// Because the marker never appears inside a code, an encoded query that starts
// with the marker can only match at a scalar boundary. Encoding preserves case,
// spaces, marks and punctuation exactly; Hako's one-to-one case folding cannot
// change these symbols.

import "core:mem"
import "core:unicode/utf8"

LITERAL_MARKER :: u8('~')
@(private)
DIGIT_SYMBOLS := [16]u8{'!', '#', '$', '%', '&', '(', ')', '*', '+', ',', '-', '.', '/', ':', ';', '='}

// Byte length of the encoding, or false on overflow beyond one field.
encoded_len :: proc(text: string) -> (n: int, ok: bool) {
	count := 0
	for _ in text {count += 1}
	if count > wbmax_scalars() {return 0, false}
	return count * CODE_BYTES, true
}

@(private)
wbmax_scalars :: proc() -> int {
	return MAX_FIELD_BYTES / CODE_BYTES
}

encode_literal :: proc(text: string, allocator: mem.Allocator) -> (out: string, ok: bool) {
	n, fits := encoded_len(text)
	if !fits {return "", false}
	if n == 0 {return "", true}
	buf, err := make([]u8, n, allocator)
	if err != .None {return "", false}
	at := 0
	for r in text {
		v := u32(r)
		buf[at] = LITERAL_MARKER
		for k in 0 ..< 6 {
			shift := u32(20 - 4 * k)
			buf[at + 1 + k] = DIGIT_SYMBOLS[(v >> shift) & 0xF]
		}
		at += CODE_BYTES
	}
	return string(buf), true
}

// Inverse of encode_literal for well-formed input. Used by tests to prove the
// representation is lossless.
decode_literal :: proc(code: string, allocator: mem.Allocator) -> (out: string, ok: bool) {
	if len(code) % CODE_BYTES != 0 {return "", false}
	buf := make([dynamic]u8, 0, len(code) / CODE_BYTES, allocator)
	for at := 0; at < len(code); at += CODE_BYTES {
		if code[at] != LITERAL_MARKER {
			delete(buf)
			return "", false
		}
		v: u32
		for k in 1 ..= 6 {
			d := -1
			for sym, i in DIGIT_SYMBOLS {
				if sym == code[at + k] {d = i}
			}
			if d < 0 {
				delete(buf)
				return "", false
			}
			v = v << 4 | u32(d)
		}
		enc, size := utf8.encode_rune(rune(v))
		for i in 0 ..< size {append(&buf, enc[i])}
	}
	return string(buf[:]), true
}
