#+build darwin
package cache

// NFC through CoreFoundation. ASCII is already composed and skips the call.

import "core:strings"
import cf "core:sys/darwin/CoreFoundation"

// The composed form of valid UTF-8. The caller owns the copy.
@(private)
nfc :: proc(s: string, allocator := context.allocator) -> string {
	ascii := true
	for i in 0 ..< len(s) {
		if s[i] >= 0x80 {
			ascii = false
			break
		}
	}
	if ascii {
		return strings.clone(s, allocator)
	}
	utf8 := cf.StringEncoding(cf.StringBuiltInEncodings.UTF8)
	source := cf.StringCreateWithBytes(nil, auto_cast raw_data(s), cf.Index(len(s)), utf8, false)
	if source == nil {
		return strings.clone(s, allocator)
	}
	defer cf.Release(cf.TypeRef(source))
	composed := cf.StringCreateMutableCopy(nil, 0, source)
	if composed == nil {
		return strings.clone(s, allocator)
	}
	defer cf.Release(cf.TypeRef(composed))
	cf.StringNormalize(composed, .C)
	whole := cf.Range{0, cf.StringGetLength(composed)}
	used: cf.Index
	_ = cf.StringGetBytes(composed, whole, utf8, 0, false, nil, 0, &used)
	out := make([]u8, int(used), allocator)
	_ = cf.StringGetBytes(composed, whole, utf8, 0, false, auto_cast raw_data(out), used, &used)
	return string(out)
}
