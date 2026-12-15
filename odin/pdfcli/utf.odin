package pdfcli

// Bounded UTF-16 to UTF-8 transcoding (design section 8.2). Pure, no allocation.

@(private)
is_high :: proc "contextless" (u: u16) -> bool {
	return u >= 0xD800 && u < 0xDC00
}

@(private)
is_low :: proc "contextless" (u: u16) -> bool {
	return u >= 0xDC00 && u < 0xE000
}

// Transcodes whole scalars from the front of `units` while the UTF-8 length
// stays within `room` and within `dst`. A valid surrogate pair is one 4-byte
// scalar; a lone surrogate becomes U+FFFD (3 bytes). `n` bytes were written to
// `dst`, `used` units were consumed, and `cut` is true when a scalar was left
// over. The caller sizes `dst` at min(room, 3 * len(units)); the output then
// never needs more than that.
take_utf8 :: proc "contextless" (units: []u16, room: u64, dst: []u8) -> (n: int, used: int, cut: bool) {
	i := 0
	for i < len(units) {
		u := units[i]
		scalar: u32
		width_units := 1
		if is_high(u) && i + 1 < len(units) && is_low(units[i + 1]) {
			scalar = 0x10000 + ((u32(u) - 0xD800) << 10) + (u32(units[i + 1]) - 0xDC00)
			width_units = 2
		} else if is_high(u) || is_low(u) {
			scalar = 0xFFFD
		} else {
			scalar = u32(u)
		}
		w := 1
		if scalar >= 0x10000 {
			w = 4
		} else if scalar >= 0x800 {
			w = 3
		} else if scalar >= 0x80 {
			w = 2
		}
		if u64(n + w) > room || n + w > len(dst) {
			return n, i, true
		}
		switch w {
		case 1:
			dst[n] = u8(scalar)
		case 2:
			dst[n] = u8(0xC0 | (scalar >> 6))
			dst[n + 1] = u8(0x80 | (scalar & 0x3F))
		case 3:
			dst[n] = u8(0xE0 | (scalar >> 12))
			dst[n + 1] = u8(0x80 | ((scalar >> 6) & 0x3F))
			dst[n + 2] = u8(0x80 | (scalar & 0x3F))
		case 4:
			dst[n] = u8(0xF0 | (scalar >> 18))
			dst[n + 1] = u8(0x80 | ((scalar >> 12) & 0x3F))
			dst[n + 2] = u8(0x80 | ((scalar >> 6) & 0x3F))
			dst[n + 3] = u8(0x80 | (scalar & 0x3F))
		}
		n += w
		i += width_units
	}
	return n, i, false
}
