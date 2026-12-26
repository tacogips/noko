#+build darwin
package cache

// NFC through CoreFoundation. ASCII is already composed and skips the call.

import "core:strings"
import "core:unicode/utf8"
import cf "core:sys/darwin/CoreFoundation"

// Whether composing s can change its bytes. ASCII is composed already, and bytes
// that are not UTF-8 have no composed form.
@(private)
composable :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] >= 0x80 {
			return utf8.valid_string(s)
		}
	}
	return false
}

// The composed string of valid UTF-8, which the caller releases, or nil.
@(private)
compose :: proc(s: string) -> cf.MutableStringRef {
	encoding := cf.StringEncoding(cf.StringBuiltInEncodings.UTF8)
	source := cf.StringCreateWithBytes(nil, auto_cast raw_data(s), cf.Index(len(s)), encoding, false)
	if source == nil {
		return nil
	}
	defer cf.Release(cf.TypeRef(source))
	composed := cf.StringCreateMutableCopy(nil, 0, source)
	if composed != nil {
		cf.StringNormalize(composed, .C)
	}
	return composed
}

// The composed form of s. The caller owns the copy. ok is false when the copy or
// the conversion failed: the bytes must then not stand in for the key. Bytes
// that are not UTF-8 are returned as they are.
@(private)
nfc :: proc(s: string, allocator := context.allocator) -> (composed_text: string, ok: bool) {
	if !composable(s) {
		out, err := strings.clone(s, allocator)
		return out, err == nil
	}
	composed := compose(s)
	if composed == nil {
		return
	}
	defer cf.Release(cf.TypeRef(composed))
	encoding := cf.StringEncoding(cf.StringBuiltInEncodings.UTF8)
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

// The composed form of s without a copy in any Odin allocator: s itself when
// composing cannot change it, else the bytes written to buffer. ok is false when
// the conversion failed or buffer is too small.
@(private)
nfc_into :: proc(s: string, buffer: []u8) -> (composed_text: string, ok: bool) {
	if !composable(s) {
		return s, true
	}
	composed := compose(s)
	if composed == nil {
		return
	}
	defer cf.Release(cf.TypeRef(composed))
	encoding := cf.StringEncoding(cf.StringBuiltInEncodings.UTF8)
	whole := cf.Range{0, cf.StringGetLength(composed)}
	used: cf.Index
	if cf.StringGetBytes(composed, whole, encoding, 0, false, auto_cast raw_data(buffer), cf.Index(len(buffer)), &used) != whole.length {
		return
	}
	return string(buffer[:used]), true
}
