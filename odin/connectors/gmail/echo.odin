package gmail

// A provider answer must never carry the request's own token back into output
// or storage. One pass, no value tree.

import "core:mem"
import "core:strings"

// True when data holds token, written as it is or with JSON escapes. data need
// not be JSON. ok is false when the scan had no memory, and then nothing is
// known. A token is visible ASCII, so a decoded byte outside it never matches.
echoed :: proc(data: []u8, token: string, allocator := context.allocator) -> (found, ok: bool) {
	if len(token) == 0 {return false, true}
	if strings.contains(string(data), token) {return true, true}
	if len(data) < len(token) || strings.index_byte(string(data), '\\') < 0 {return false, true}
	plain, err := make([]u8, len(data), allocator)
	if err != nil {return false, false}
	n := 0
	for i := 0; i < len(data); i += 1 {
		c := data[i]
		if c == '\\' && i + 1 < len(data) {
			i += 1
			switch data[i] {
			case '"', '\\', '/':
				c = data[i]
			case 'b', 'f', 'n', 'r', 't':
				c = 0
			case 'u':
				value, good := hex4(data[i + 1:])
				if good {
					c = u8(value) if value < 0x80 else 0
					i += 4
				} else {
					// Not an escape: both bytes stay, so nothing joins up.
					plain[n] = '\\'
					n += 1
					c = 'u'
				}
			case:
				// Not a JSON escape. A decoder never drops this backslash, and
				// dropping it would refuse bytes that hold no token.
				plain[n] = '\\'
				n += 1
				c = data[i]
			}
		}
		plain[n] = c
		n += 1
	}
	found = strings.contains(string(plain[:n]), token)
	// The copy then holds the token.
	if found {mem.zero_explicit(raw_data(plain), len(plain))}
	delete(plain, allocator)
	return found, true
}

@(private)
hex4 :: proc "contextless" (data: []u8) -> (value: u32, ok: bool) {
	if len(data) < 4 {return 0, false}
	for c in data[:4] {
		digit: u8
		switch c {
		case '0' ..= '9': digit = c - '0'
		case 'a' ..= 'f': digit = c - 'a' + 10
		case 'A' ..= 'F': digit = c - 'A' + 10
		case:             return 0, false
		}
		value = value << 4 | u32(digit)
	}
	return value, true
}
