package connector_host

// Bounded JSON writer into caller storage. Length is computed first so no allocation or
// write happens before the bound is checked.

Out :: struct {
	buf: []u8,
	n:   int,
	ok:  bool,
}

out_make :: proc(buf: []u8) -> Out {
	return Out{buf = buf, ok = true}
}

out_put :: proc(o: ^Out, s: string) {
	if !o.ok {return}
	if len(s) > len(o.buf) - o.n {
		o.ok = false
		return
	}
	copy(o.buf[o.n:], s)
	o.n += len(s)
}

out_byte :: proc(o: ^Out, b: u8) {
	if !o.ok {return}
	if o.n >= len(o.buf) {
		o.ok = false
		return
	}
	o.buf[o.n] = b
	o.n += 1
}

out_u64 :: proc(o: ^Out, v: u64) {
	tmp: [20]u8
	i := len(tmp)
	x := v
	for {
		i -= 1
		tmp[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {break}
	}
	out_put(o, string(tmp[i:]))
}

out_hex :: proc(o: ^Out, d: Digest) {
	tmp: [2 * DIGEST_BYTES]u8
	out_put(o, hex_encode(d, tmp[:]))
}

// Escaped length of a byte string without the quotes.
escaped_len :: proc(b: []u8) -> u64 {
	n := u64(0)
	for c in b {
		switch c {
		case '"', '\\', '\n', '\r', '\t': n += 2
		case: n += 6 if c < 0x20 else 1
		}
	}
	return n
}

out_escaped :: proc(o: ^Out, b: []u8) {
	for c in b {
		switch c {
		case '"': out_put(o, `\"`)
		case '\\': out_put(o, `\\`)
		case '\n': out_put(o, `\n`)
		case '\r': out_put(o, `\r`)
		case '\t': out_put(o, `\t`)
		case:
			if c < 0x20 {
				out_put(o, `\u00`)
				out_byte(o, hex_digit(c >> 4))
				out_byte(o, hex_digit(c & 15))
			} else {
				out_byte(o, c)
			}
		}
	}
}
