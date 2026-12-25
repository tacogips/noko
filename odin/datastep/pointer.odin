package datastep

import "core:strings"

@(private)
MAX_POINTER_BYTES :: 4096
@(private)
MAX_POINTER_PARTS :: 64

// Compiled once and reused for every row.
@(private)
Pointer :: struct {
	parts: []string, // decoded segments
	norm:  []string, // their NFD forms
}

@(private)
pointer_compile :: proc(w: ^Work, text: string) -> (Pointer, Reason) {
	if len(text) > MAX_POINTER_BYTES {return {}, .Pointer}
	if r := tick_bytes(w, len(text)); r != .None {return {}, r}
	if len(text) == 0 {return {}, .None}
	if text[0] != '/' {return {}, .Pointer}
	count := strings.count(text, "/")
	if count > MAX_POINTER_PARTS {return {}, .Pointer}
	parts, err1 := make([]string, count, w.a)
	norm, err2 := make([]string, count, w.a)
	if err1 != nil || err2 != nil {return {}, .Out_Of_Memory}
	rest := text[1:]
	for i in 0 ..< count {
		at := strings.index_byte(rest, '/')
		raw := rest if at < 0 else rest[:at]
		rest = "" if at < 0 else rest[at+1:]
		decoded, r := unescape_segment(w, raw)
		if r != .None {return {}, r}
		parts[i] = decoded
		normal, nr := nfd_of(w, decoded)
		if nr != .None {return {}, nr}
		norm[i] = normal
	}
	return {parts, norm}, .None
}

@(private)
unescape_segment :: proc(w: ^Work, raw: string) -> (string, Reason) {
	if strings.index_byte(raw, '~') < 0 {return raw, .None}
	out, err := make([]u8, len(raw), w.a)
	if err != nil {return "", .Out_Of_Memory}
	n := 0
	for i := 0; i < len(raw); i += 1 {
		c := raw[i]
		if c == '~' {
			i += 1
			if i >= len(raw) {return "", .Pointer}
			switch raw[i] {
			case '0': c = '~'
			case '1': c = '/'
			case: return "", .Pointer
			}
		}
		out[n] = c
		n += 1
	}
	return string(out[:n]), .None
}

// A pointer stated by a configuration value.
@(private)
pointer_value :: proc(w: ^Work, v: ^Value) -> (Pointer, Reason) {
	if v.kind != .String {return {}, .Pointer}
	return pointer_compile(w, v.text)
}

// Canonical decimal array index.
@(private)
array_index :: proc "contextless" (part: string, count: int) -> (int, bool) {
	if len(part) == 0 || len(part) > 9 || len(part) > 1 && part[0] == '0' {return 0, false}
	n := 0
	for i in 0 ..< len(part) {
		if part[i] < '0' || part[i] > '9' {return 0, false}
		n = n*10 + int(part[i]-'0')
	}
	return n, n < count
}

// canonical matches object keys by NFD equivalence, else by bytes.
@(private)
lookup :: proc(w: ^Work, v: ^Value, p: Pointer, canonical: bool) -> (^Value, bool, Reason) {
	current := v
	for part, i in p.parts {
		if r := tick(w); r != .None {return nil, false, r}
		#partial switch current.kind {
		case .Object:
			next: ^Value
			ok: bool
			if canonical {
				if r := ensure_canon(w, current); r != .None {return nil, false, r}
				next, ok = find_member(current.canon, p.norm[i])
			} else {
				next, ok = find_member(current.members, part)
			}
			if !ok {return nil, false, .None}
			current = next
		case .Array:
			index, ok := array_index(part, len(current.items))
			if !ok {return nil, false, .None}
			current = current.items[index]
		case:
			return nil, false, .None
		}
	}
	return current, true, .None
}
