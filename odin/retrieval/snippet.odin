package retrieval

// Bounded display text. Bounds are in Unicode scalars; cuts fall on scalar
// boundaries of the original UTF-8, never inside a code point.

import "core:mem"
import "core:unicode/utf8"

scalar_count :: proc(text: string) -> int {
	n := 0
	for _ in text {n += 1}
	return n
}

// Byte offset of scalar index (clamped to the end).
scalar_offset :: proc(text: string, index: int) -> int {
	at, n := 0, 0
	for at < len(text) && n < index {
		_, size := utf8.decode_rune_in_string(text[at:])
		at += size
		n += 1
	}
	return at
}

clone_text :: proc(text: string, allocator: mem.Allocator) -> (string, bool) {
	if len(text) == 0 {return "", true}
	buf, err := make([]u8, len(text), allocator)
	if err != .None {return "", false}
	copy(buf, text)
	return string(buf), true
}

// The first max scalars of text, copied.
bounded_prefix :: proc(text: string, max_scalars: int, allocator: mem.Allocator) -> (string, bool) {
	return clone_text(text[:scalar_offset(text, max_scalars)], allocator)
}

// A window of at most max_scalars around the scalar range [start, start+len).
// The window begins up to a quarter of its width before the match and never
// runs past the end of the text.
window_text :: proc(text: string, start, length, max_scalars: int, allocator: mem.Allocator) -> (string, bool) {
	total := scalar_count(text)
	if total <= max_scalars {return clone_text(text, allocator)}
	matched := min(length, max_scalars)
	left := min(max_scalars / 4, max_scalars - matched)
	from := min(start - min(start, left), total - max_scalars)
	lo := scalar_offset(text, from)
	hi := lo + scalar_offset(text[lo:], max_scalars)
	return clone_text(text[lo:hi], allocator)
}
