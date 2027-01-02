package retrieval

// Additive helpers for projections that share one Hako index across several
// source kinds (see odin/searchcli). They only widen the field bound for
// literal encoding and expose the existing match mapping; matching, snippets
// and grants stay in this package.

import "core:mem"
import hako "../../vendor/hako/search"

// Same representation as encode_literal for a field of at most max_scalars
// scalars. The caller owns the bound; the result needs seven bytes per scalar.
encode_literal_limit :: proc(text: string, max_scalars: int, allocator: mem.Allocator) -> (out: string, ok: bool) {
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

// Bounded window of the original (unencoded) field text around the first
// matched span of hit, as the retrieval session builds snippets.
hit_snippet :: proc(h: hako.Hit, field_text: string, mode: Match_Mode, allocator: mem.Allocator) -> (string, bool) {
	start, length := match_range(h, field_text, mode)
	return window_text(field_text, start, length, DISPLAY_SCALARS, allocator)
}
