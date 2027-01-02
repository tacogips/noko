#+build darwin
// The Darwin adapter of the preflight: names are composed as the file system
// compares them.
package pkgarchive

import "core:mem"
import CF "core:sys/darwin/CoreFoundation"
import "core:unicode/utf8"

foreign import foundation "system:CoreFoundation.framework"

// CFStringCreateWithBytes and CFStringGetBytes come from the official package.
@(default_calling_convention = "c")
foreign foundation {
	@(private)
	CFStringCreateMutableCopy :: proc(alloc: rawptr, max: int, s: rawptr) -> rawptr ---
	@(private)
	CFStringNormalize :: proc(s: rawptr, form: int) ---
	@(private)
	CFStringGetLength :: proc(s: rawptr) -> int ---
	@(private)
	CFRelease :: proc(s: rawptr) ---
}

@(private)
UTF8_ENCODING :: 0x08000100
@(private)
NFC_FORM :: 2

// NFC of a UTF-8 path. An ASCII path is returned as it is.
compose_nfc :: proc(path: string, allocator: mem.Allocator) -> (composed: string, status: Compose_Status) {
	ascii := true
	for i in 0 ..< len(path) {
		if path[i] >= 0x80 {ascii = false}
	}
	if ascii {return path, .Composed}
	if !utf8.valid_string(path) {return "", .Invalid}
	encoding := CF.StringEncoding(UTF8_ENCODING)
	source := CF.StringCreateWithBytes(nil, raw_data(path), CF.Index(len(path)), encoding, false)
	if source == nil {return "", .Out_Of_Memory}
	defer CFRelease(rawptr(source))
	copy_ref := CFStringCreateMutableCopy(nil, 0, rawptr(source))
	if copy_ref == nil {return "", .Out_Of_Memory}
	defer CFRelease(copy_ref)
	CFStringNormalize(copy_ref, NFC_FORM)
	units := CFStringGetLength(copy_ref)
	// The buffer holds three bytes for every UTF-16 unit, the UTF-8 worst case.
	buf, error := make([]u8, units * 3 + 1, allocator)
	if error != nil || len(buf) != units * 3 + 1 {return "", .Out_Of_Memory}
	used: CF.Index
	done := CF.StringGetBytes(CF.StringRef(copy_ref), CF.Range{0, CF.Index(units)}, encoding, 0, false, (^CF.UInt8)(raw_data(buf)), CF.Index(len(buf)), &used)
	if done != CF.Index(units) {return "", .Invalid}
	return string(buf[:used]), .Composed
}
