package hookintake

// Small strict codecs over fixed buffers. No custom cryptographic primitive
// lives here. Hashing uses core:crypto/sha2.

import "core:crypto"
import "core:crypto/sha2"

@(private)
b64_val :: proc "contextless" (c: u8) -> int {
	switch {
	case c >= 'A' && c <= 'Z':
		return int(c - 'A')
	case c >= 'a' && c <= 'z':
		return int(c - 'a') + 26
	case c >= '0' && c <= '9':
		return int(c - '0') + 52
	case c == '+':
		return 62
	case c == '/':
		return 63
	}
	return -1
}

// Strict standard base64 with padding and zero trailing bits. Returns the
// decoded length. Fails when dst is too small.
@(private)
b64_decode :: proc(src: []u8, dst: []u8) -> (n: int, ok: bool) {
	if len(src) == 0 || len(src) % 4 != 0 {
		return 0, false
	}
	for i := 0; i < len(src); i += 4 {
		last := i + 4 == len(src)
		pad := 0
		v: u32 = 0
		for j in 0 ..< 4 {
			c := src[i + j]
			if c == '=' {
				if !last || j < 2 {
					return 0, false
				}
				pad += 1
				v <<= 6
				continue
			}
			if pad > 0 {
				return 0, false
			}
			x := b64_val(c)
			if x < 0 {
				return 0, false
			}
			v = v << 6 | u32(x)
		}
		if (pad == 1 && v & 0xFF != 0) || (pad == 2 && v & 0xFFFF != 0) {
			return 0, false
		}
		count := 3 - pad
		if n + count > len(dst) {
			return 0, false
		}
		dst[n] = u8(v >> 16)
		if count > 1 {
			dst[n + 1] = u8(v >> 8)
		}
		if count > 2 {
			dst[n + 2] = u8(v)
		}
		n += count
	}
	return n, true
}

@(private)
b64_shape_ok :: proc(src: []u8) -> bool {
	if len(src) == 0 || len(src) % 4 != 0 {
		return false
	}
	for c in src {
		if c != '=' && b64_val(c) < 0 {
			return false
		}
	}
	return true
}

@(private)
hex_lower :: proc(dst: []u8, src: []u8) {
	digits := "0123456789abcdef"
	for b, i in src {
		dst[2 * i] = digits[b >> 4]
		dst[2 * i + 1] = digits[b & 15]
	}
}

// Writes the canonical decimal of v into dst and returns its length. dst
// needs 20 bytes.
@(private)
fmt_i64 :: proc(dst: []u8, v: i64) -> int {
	mag := i128(v)
	neg := mag < 0
	if neg {
		mag = -mag
	}
	tmp: [20]u8
	n := 0
	for {
		tmp[n] = u8('0') + u8(mag % 10)
		n += 1
		mag /= 10
		if mag == 0 {
			break
		}
	}
	out := 0
	if neg {
		dst[0] = '-'
		out = 1
	}
	for i := n - 1; i >= 0; i -= 1 {
		dst[out] = tmp[i]
		out += 1
	}
	return out
}

// Canonical unsigned decimal in the i64 range, no sign and no leading zero.
@(private)
parse_decimal :: proc(text: string) -> (v: i64, ok: bool) {
	if len(text) < 1 || len(text) > 19 || (len(text) > 1 && text[0] == '0') {
		return 0, false
	}
	acc: i128 = 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		acc = acc * 10 + i128(c - '0')
	}
	if acc > i128(max(i64)) {
		return 0, false
	}
	return i64(acc), true
}

// Signed integer lexeme. Rejects negative zero so one value has one text.
@(private)
parse_signed :: proc(text: []u8) -> (v: i64, ok: bool) {
	if len(text) == 0 {
		return 0, false
	}
	neg := text[0] == '-'
	body := text[1:] if neg else text
	if len(body) < 1 || len(body) > 19 || (len(body) > 1 && body[0] == '0') {
		return 0, false
	}
	acc: i128 = 0
	for c in body {
		if c < '0' || c > '9' {
			return 0, false
		}
		acc = acc * 10 + i128(c - '0')
	}
	if neg {
		if acc == 0 {
			return 0, false
		}
		acc = -acc
	}
	if acc < i128(min(i64)) || acc > i128(max(i64)) {
		return 0, false
	}
	return i64(acc), true
}

@(private)
wipe :: proc(b: []u8) {
	if len(b) > 0 {
		crypto.zero_explicit(raw_data(b), len(b))
	}
}

// Digest of the decimal time, a dot and the canonical payload. The R5 event
// ID is its lowercase hex.
@(private)
content_digest :: proc(t: i64, canonical: []u8) -> (d: [DIGEST_LEN]u8) {
	num: [20]u8
	n := fmt_i64(num[:], t)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, num[:n])
	sha2.update(&ctx, []u8{'.'})
	sha2.update(&ctx, canonical)
	sha2.final(&ctx, d[:])
	return
}

// Replay digest of the full timestamp-body signed encoding.
@(private)
signed_digest :: proc(stamp_text: string, body: []u8) -> (d: [DIGEST_LEN]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)stamp_text)
	sha2.update(&ctx, []u8{'.'})
	sha2.update(&ctx, body)
	sha2.final(&ctx, d[:])
	return
}

// Domain separated fingerprint of a registration key. It is not the key.
@(private)
key_fingerprint :: proc(key: []u8) -> (d: [DIGEST_LEN]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	domain := "noko-hook-key-v1"
	sha2.update(&ctx, transmute([]u8)domain)
	sha2.update(&ctx, []u8{0})
	sha2.update(&ctx, key)
	sha2.final(&ctx, d[:])
	return
}
