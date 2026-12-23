// Literal socket address syntax. Names, scope IDs and trailing bytes are refused.
package meshrules

Address :: struct {
	v6:   bool,
	ip:   [16]u8, // IPv4 uses the first four bytes
	port: u16,
}

// "a.b.c.d:port" or "[ipv6]:port".
parse_socket_addr :: proc(text: string) -> (a: Address, ok: bool) {
	if len(text) == 0 || len(text) > 64 {
		return {}, false
	}
	colon := -1
	for i in 0 ..< len(text) {
		if text[i] == ':' {
			colon = i
		}
	}
	if colon < 1 {
		return {}, false
	}
	port := parse_decimal(text[colon + 1:], 65535) or_return
	host := text[:colon]
	if host[0] == '[' {
		if len(host) < 3 || host[len(host) - 1] != ']' {
			return {}, false
		}
		a.ip = parse_ipv6(host[1:len(host) - 1]) or_return
		a.v6 = true
	} else {
		four := parse_ipv4(host) or_return
		for i in 0 ..< 4 {
			a.ip[i] = four[i]
		}
	}
	a.port = u16(port)
	return a, true
}

// An IPv4-mapped IPv6 address is judged as IPv4. The tailnet ranges are
// 100.64.0.0/10 and fd7a:115c:a1e0::/48.
is_tailnet :: proc(a: Address) -> bool {
	v4_first, v4_second: u8
	if a.v6 {
		mapped := a.ip[10] == 0xff && a.ip[11] == 0xff
		for i in 0 ..< 10 {
			mapped = mapped && a.ip[i] == 0
		}
		if !mapped {
			return a.ip[0] == 0xfd && a.ip[1] == 0x7a && a.ip[2] == 0x11 && a.ip[3] == 0x5c && a.ip[4] == 0xa1 && a.ip[5] == 0xe0
		}
		v4_first, v4_second = a.ip[12], a.ip[13]
	} else {
		v4_first, v4_second = a.ip[0], a.ip[1]
	}
	return v4_first == 100 && v4_second >= 64 && v4_second <= 127
}

@(private)
parse_decimal :: proc(text: string, limit: u32) -> (value: u32, ok: bool) {
	if len(text) == 0 {
		return 0, false
	}
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		value = value * 10 + u32(c - '0')
		if value > limit {
			return 0, false
		}
	}
	return value, true
}

// Four decimal octets without leading zeros.
@(private)
parse_ipv4 :: proc(text: string) -> (out: [4]u8, ok: bool) {
	start, count := 0, 0
	for i in 0 ..= len(text) {
		if i < len(text) && text[i] != '.' {
			continue
		}
		part := text[start:i]
		if count == 4 || len(part) > 3 || (len(part) > 1 && part[0] == '0') {
			return {}, false
		}
		value := parse_decimal(part, 255) or_return
		out[count] = u8(value)
		count += 1
		start = i + 1
	}
	return out, count == 4
}

@(private)
hex_value :: proc(c: u8) -> (u32, bool) {
	switch c {
	case '0' ..= '9':
		return u32(c - '0'), true
	case 'a' ..= 'f':
		return u32(c - 'a') + 10, true
	case 'A' ..= 'F':
		return u32(c - 'A') + 10, true
	}
	return 0, false
}

// Colon separated 16 bit groups. The final group may be a dotted IPv4 tail.
@(private)
parse_groups :: proc(text: string, allow_v4: bool, out: ^[8]u16) -> (count: int, ok: bool) {
	if len(text) == 0 {
		return 0, true
	}
	start := 0
	for i in 0 ..= len(text) {
		if i < len(text) && text[i] != ':' {
			continue
		}
		part := text[start:i]
		start = i + 1
		dotted := false
		for k in 0 ..< len(part) {
			dotted = dotted || part[k] == '.'
		}
		if dotted {
			if !allow_v4 || i != len(text) || count > 6 {
				return 0, false
			}
			four := parse_ipv4(part) or_return
			out[count] = u16(four[0]) << 8 | u16(four[1])
			out[count + 1] = u16(four[2]) << 8 | u16(four[3])
			count += 2
			continue
		}
		if len(part) == 0 || len(part) > 4 || count >= 8 {
			return 0, false
		}
		value: u32
		for k in 0 ..< len(part) {
			digit := hex_value(part[k]) or_return
			value = value * 16 + digit
		}
		out[count] = u16(value)
		count += 1
	}
	return count, true
}

@(private)
parse_ipv6 :: proc(text: string) -> (out: [16]u8, ok: bool) {
	gap := -1
	for i in 0 ..< len(text) - 1 {
		if text[i] == ':' && text[i + 1] == ':' {
			gap = i
			break
		}
	}
	groups: [8]u16
	if gap < 0 {
		count := parse_groups(text, true, &groups) or_return
		if count != 8 {
			return {}, false
		}
	} else {
		head, tail: [8]u16
		n_head := parse_groups(text[:gap], false, &head) or_return
		n_tail := parse_groups(text[gap + 2:], true, &tail) or_return
		if n_head + n_tail > 7 {
			return {}, false
		}
		for i in 0 ..< n_head {
			groups[i] = head[i]
		}
		for i in 0 ..< n_tail {
			groups[8 - n_tail + i] = tail[i]
		}
	}
	for i in 0 ..< 8 {
		out[2 * i] = u8(groups[i] >> 8)
		out[2 * i + 1] = u8(groups[i] & 0xff)
	}
	return out, true
}
