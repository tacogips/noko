package datastep

import "core:crypto/sha2"

// Canonical JSON admits only integers that fit i64 and are spelled as such.
@(private)
canonical_numbers :: proc(w: ^Work, v: ^Value) -> Reason {
	if r := tick(w); r != .None {return r}
	switch v.kind {
	case .Number:
		if v.text == "-0" {return .Shape}
		for i in 0 ..< len(v.text) {
			c := v.text[i]
			if c == '.' || c == 'e' || c == 'E' {return .Shape}
		}
		if _, ok := value_int(v); !ok {return .Shape}
	case .Array:
		for item in v.items {
			if r := canonical_numbers(w, item); r != .None {return r}
		}
	case .Object:
		for m in v.members {
			if r := canonical_numbers(w, m.value); r != .None {return r}
		}
	case .Null, .False, .True, .String:
	}
	return .None
}

// The canonical bytes are the writer's: members are already in byte order.
@(private)
canonical_bytes :: proc(w: ^Work, v: ^Value) -> (string, Reason) {
	if v.height > MAX_VALUE_DEPTH || v.size > w.limits.value_bytes {return "", .Limit}
	if r := canonical_numbers(w, v); r != .None {return "", r}
	return encode(w, v)
}

// Lowercase SHA-256 of the canonical bytes, as an arena string.
@(private)
canonical_digest :: proc(w: ^Work, v: ^Value) -> (string, Reason) {
	bytes, r := canonical_bytes(w, v)
	if r != .None {return "", r}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)bytes)
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	HEX := "0123456789abcdef"
	out, err := make([]u8, 64, w.a)
	if err != nil {return "", .Out_Of_Memory}
	for b, i in sum {
		out[2*i], out[2*i+1] = HEX[b>>4], HEX[b&15]
	}
	return string(out), .None
}
