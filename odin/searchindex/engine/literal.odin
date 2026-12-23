package searchindex_engine

// Literal field encoding for hosts that may not import odin/retrieval (which
// reaches workboard). The representation is retrieval's: a marker byte and six
// punctuation digits per scalar. odin/searchindex/literal_parity_test.odin pins
// byte equality with retrieval.encode_literal_limit.

import "core:mem"

LITERAL_MARKER :: u8('~')
CODE_BYTES :: 7

@(private)
DIGIT_SYMBOLS := [16]u8{'!', '#', '$', '%', '&', '(', ')', '*', '+', ',', '-', '.', '/', ':', ';', '='}

encode_literal_limit :: proc(text: string, max_scalars: int, allocator: mem.Allocator) -> (string, bool) {
	if max_scalars < 0 {return "", false}
	count := 0
	for _ in text {
		count += 1
		if count > max_scalars {return "", false}
	}
	if count == 0 {return "", true}
	if count > max(int) / CODE_BYTES {return "", false}
	buf, err := make([]u8, count * CODE_BYTES, allocator)
	if err != .None {return "", false}
	at := 0
	for r in text {
		v := u32(r)
		buf[at] = LITERAL_MARKER
		for k in 0 ..< CODE_BYTES - 1 {
			shift := u32(20 - 4 * k)
			buf[at + 1 + k] = DIGIT_SYMBOLS[(v >> shift) & 0xF]
		}
		at += CODE_BYTES
	}
	return string(buf), true
}
