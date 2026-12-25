#+build darwin
package connector_web

import "core:c"
import "core:strings"
import "core:sys/posix"

foreign import iconvlib "system:iconv"

@(default_calling_convention = "c")
foreign iconvlib {
	@(private)
	iconv_open :: proc(to, from: cstring) -> rawptr ---
	@(private)
	iconv :: proc(cd: rawptr, inbuf: ^[^]u8, inleft: ^c.size_t, outbuf: ^[^]u8, outleft: ^c.size_t) -> c.size_t ---
	@(private)
	iconv_close :: proc(cd: rawptr) -> c.int ---
}

// Every bad sequence becomes U+FFFD; each round consumes at least one byte.
@(private)
from_iconv :: proc(data: []u8, from: string, allocator := context.allocator) -> (string, Status) {
	name := strings.clone_to_cstring(from, context.temp_allocator)
	cd := iconv_open("UTF-8", name)
	if uintptr(cd) == max(uintptr) {return "", .Unsupported_Charset}
	defer iconv_close(cd)
	out, err := make([dynamic]u8, 3 * len(data) + 16, allocator)
	if err != nil {return "", .Memory}
	utf16 := strings.has_prefix(from, "UTF-16")
	ip: [^]u8 = raw_data(data)
	il := c.size_t(len(data))
	used := 0
	for il > 0 {
		op: [^]u8 = raw_data(out[used:])
		room := len(out) - used
		ol := c.size_t(room)
		r := iconv(cd, &ip, &il, &op, &ol)
		used = len(out) - int(ol)
		if r != max(c.size_t) {break}
		e := posix.errno()
		if e == .E2BIG {
			if resize(&out, 2 * len(out) + 16) != nil {
				delete(out)
				return "", .Memory
			}
			continue
		}
		if e != .EILSEQ && e != .EINVAL {break}
		if len(out) - used < 3 && resize(&out, 2 * len(out) + 16) != nil {
			delete(out)
			return "", .Memory
		}
		used += copy(out[used:], "\ufffd")
		skip := c.size_t(1)
		if utf16 || (il >= 2 && ip[0] >= 0x80 && ip[1] >= 0x80) {skip = 2}
		skip = min(skip, il)
		ip = ip[skip:]
		il -= skip
		iconv(cd, nil, nil, nil, nil)
	}
	resize(&out, used)
	return string(out[:]), .Ok
}
