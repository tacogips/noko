#+build darwin
package cache

// NFC through CoreFoundation. ASCII is already composed and skips the call.

import "core:strings"
import "core:unicode/utf8"
import cf "core:sys/darwin/CoreFoundation"

// The composed form of s. The caller owns the copy. ok is false when the copy or
// the conversion failed: the bytes must then not stand in for the key. Bytes
// that are not UTF-8 have no composed form and are returned as they are.
@(private)
nfc :: proc(s: string, allocator := context.allocator) -> (composed_text: string, ok: bool) {
	ascii := true
	for i in 0 ..< len(s) {
		if s[i] >= 0x80 {
			ascii = false
			break
		}
	}
	if ascii || !utf8.valid_string(s) {
		out, err := strings.clone(s, allocator)
		return out, err == nil
	}
	encoding := cf.StringEncoding(cf.StringBuiltInEncodings.UTF8)
	source := cf.StringCreateWithBytes(nil, auto_cast raw_data(s), cf.Index(len(s)), encoding, false)
	if source == nil {
		return
	}
	defer cf.Release(cf.TypeRef(source))
	composed := cf.StringCreateMutableCopy(nil, 0, source)
	if composed == nil {
		return
	}
	defer cf.Release(cf.TypeRef(composed))
	cf.StringNormalize(composed, .C)
	whole := cf.Range{0, cf.StringGetLength(composed)}
	used: cf.Index
	if cf.StringGetBytes(composed, whole, encoding, 0, false, nil, 0, &used) != whole.length {
		return
	}
	out, err := make([]u8, int(used), allocator)
	if err != nil || len(out) != int(used) {
		return
	}
	if cf.StringGetBytes(composed, whole, encoding, 0, false, auto_cast raw_data(out), used, &used) != whole.length {
		delete(out, allocator)
		return
	}
	return string(out), true
}
