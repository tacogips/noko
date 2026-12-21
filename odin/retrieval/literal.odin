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

@(private)
wbmax_scalars :: proc() -> int {
	return MAX_FIELD_BYTES / CODE_BYTES
}

// Encodes one field, or reports false when it exceeds the field bound.
encode_literal :: proc(text: string, allocator: mem.Allocator) -> (out: string, ok: bool) {
	return encode_literal_limit(text, wbmax_scalars(), allocator)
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
		for k in 1 ..< CODE_BYTES {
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
