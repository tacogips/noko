package flowcore

// The one JSON string array encoder of the joins. The runner, the window binding
// and the journal all write their join text through it.

emit :: proc(dst: []u8, pos: ^int, b: u8) -> bool {
	if pos^ >= len(dst) {
		return false
	}
	dst[pos^] = b
	pos^ += 1
	return true
}

// One quoted and escaped JSON string. Shared by every join encoder.
emit_string :: proc(dst: []u8, pos: ^int, text: []u8) -> bool {
	hex := "0123456789abcdef"
	emit(dst, pos, '"') or_return
	for b in text {
		switch {
		case b == '"' || b == '\\':
			emit(dst, pos, '\\') or_return
			emit(dst, pos, b) or_return
		case b < 0x20:
			emit(dst, pos, '\\') or_return
			emit(dst, pos, 'u') or_return
			emit(dst, pos, '0') or_return
			emit(dst, pos, '0') or_return
			emit(dst, pos, hex[b >> 4]) or_return
			emit(dst, pos, hex[b & 15]) or_return
		case:
			emit(dst, pos, b) or_return
		}
	}
	return emit(dst, pos, '"')
}

// Compact JSON array of n child texts. The capacity is checked before every
// append, so the worst case of 196 633 bytes either fits or fails cleanly.
join_array :: proc(slots: ^[MAX_ITEMS][MAX_TEXT_BYTES]u8, lens: ^[MAX_ITEMS]int, n: int, dst: []u8) -> (size: int, ok: bool) {
	pos := 0
	emit(dst, &pos, '[') or_return
	for i in 0 ..< n {
		if i > 0 {
			emit(dst, &pos, ',') or_return
		}
		emit_string(dst, &pos, slots[i][:lens[i]]) or_return
	}
	emit(dst, &pos, ']') or_return
	return pos, true
}
