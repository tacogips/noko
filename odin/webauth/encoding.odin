package webauth

// Canonical unpadded base64url. This is an encoding, not a cryptographic step.

@(private)
ALPHABET :: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

base64url_length :: proc "contextless" (n: int) -> int {
	return (n * 4 + 2) / 3
}

// Encode `src` into the front of `dst`.
base64url_encode :: proc(dst, src: []u8) -> (string, bool) {
	if len(dst) < base64url_length(len(src)) {return "", false}
	digits := ALPHABET
	value: u32
	bits, n := 0, 0
	for b in src {
		value = (value << 8 | u32(b)) & 0xFFFFFF
		bits += 8
		for bits >= 6 {
			bits -= 6
			dst[n] = digits[(value >> u32(bits)) & 63]
			n += 1
		}
	}
	if bits > 0 {
		dst[n] = digits[(value << u32(6 - bits)) & 63]
		n += 1
	}
	return string(dst[:n]), true
}

@(private)
digit_of :: proc "contextless" (c: u8) -> (u32, bool) {
	switch c {
	case 'A' ..= 'Z':
		return u32(c - 'A'), true
	case 'a' ..= 'z':
		return u32(c - 'a') + 26, true
	case '0' ..= '9':
		return u32(c - '0') + 52, true
	case '-':
		return 62, true
	case '_':
		return 63, true
	}
	return 0, false
}

// Decode canonical text into the front of `dst`. Padding, other bytes and
// nonzero spare bits are refused.
base64url_decode :: proc(dst: []u8, text: string) -> (n: int, ok: bool) {
	if len(text) % 4 == 1 || len(text) * 3 / 4 > len(dst) {return 0, false}
	value: u32
	bits := 0
	for i in 0 ..< len(text) {
		digit := digit_of(text[i]) or_return
		value = (value << 6 | digit) & 0xFFFFFF
		bits += 6
		if bits >= 8 {
			bits -= 8
			dst[n] = u8(value >> u32(bits))
			n += 1
		}
	}
	if value & ((1 << u32(bits)) - 1) != 0 {return 0, false}
	return n, true
}
