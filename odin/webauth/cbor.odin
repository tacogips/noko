package webauth

// A bounded definite-length CBOR reader for WebAuthn structures. Indefinite
// lengths, tags, floats, composite or duplicate map keys and deep nesting are
// refused.

import "core:mem"

Cbor_Kind :: enum u8 {
	Unsigned,
	Negative, // the value is -1 - number
	Bytes,
	Text,
	Array,
	Map,
	Simple,
}

Cbor :: struct {
	kind:   Cbor_Kind,
	number: u64,
	bytes:  []u8, // borrows the input
	keys:   []Cbor,
	items:  []Cbor, // array elements or map values
}

@(private)
CBOR_FALSE :: 20
@(private)
CBOR_NULL :: 22

@(private)
cbor_item :: proc(data: []u8, at: ^int, depth: int, allocator: mem.Allocator) -> (out: Cbor, ok: bool) {
	if depth > MAX_CBOR_DEPTH || at^ >= len(data) {return {}, false}
	first := data[at^]
	at^ += 1
	major := first >> 5
	info := first & 31
	number := u64(info)
	if info >= 24 {
		if info > 27 || major == 7 {return {}, false}
		width := 1 << uint(info - 24)
		if width > len(data) - at^ {return {}, false}
		number = 0
		for i in 0 ..< width {number = number << 8 | u64(data[at^ + i])}
		at^ += width
	}
	out.number = number
	remaining := u64(len(data) - at^)
	switch major {
	case 0:
		out.kind = .Unsigned
	case 1:
		out.kind = .Negative
	case 2, 3:
		out.kind = .Bytes if major == 2 else .Text
		if number > remaining {return {}, false}
		out.bytes = data[at^:at^ + int(number)]
		at^ += int(number)
	case 4, 5:
		out.kind = .Array if major == 4 else .Map
		// Every element needs at least one byte.
		if number > remaining || number > MAX_CBOR_ENTRIES {return {}, false}
		items, items_err := make([]Cbor, int(number), allocator)
		if items_err != nil {return {}, false}
		out.items = items
		if major == 5 {
			keys, keys_err := make([]Cbor, int(number), allocator)
			if keys_err != nil {return {}, false}
			out.keys = keys
		}
		for i in 0 ..< int(number) {
			if major == 5 {
				key := cbor_item(data, at, depth + 1, allocator) or_return
				if key.kind == .Array || key.kind == .Map || key.kind == .Simple {return {}, false}
				for other in out.keys[:i] {
					if cbor_same_key(other, key) {return {}, false}
				}
				out.keys[i] = key
			}
			out.items[i] = cbor_item(data, at, depth + 1, allocator) or_return
		}
	case 7:
		if number < CBOR_FALSE || number > CBOR_NULL {return {}, false}
		out.kind = .Simple
	case:
		return {}, false
	}
	return out, true
}

@(private)
cbor_same_key :: proc(a, b: Cbor) -> bool {
	if a.kind != b.kind {return false}
	if a.kind == .Bytes || a.kind == .Text {return string(a.bytes) == string(b.bytes)}
	return a.number == b.number
}

// One item from the front of `data`. `rest` is what follows it.
cbor_decode :: proc(data: []u8, allocator: mem.Allocator) -> (value: Cbor, rest: []u8, ok: bool) {
	at := 0
	value = cbor_item(data, &at, 1, allocator) or_return
	return value, data[at:], true
}

cbor_text_member :: proc(value: Cbor, name: string) -> (Cbor, bool) {
	for key, i in value.keys {
		if key.kind == .Text && string(key.bytes) == name {return value.items[i], true}
	}
	return {}, false
}

cbor_int_member :: proc(value: Cbor, name: i64) -> (Cbor, bool) {
	for key, i in value.keys {
		number, ok := cbor_int(key)
		if ok && number == name {return value.items[i], true}
	}
	return {}, false
}

cbor_int :: proc(value: Cbor) -> (i64, bool) {
	if value.number > u64(max(i64)) {return 0, false}
	#partial switch value.kind {
	case .Unsigned:
		return i64(value.number), true
	case .Negative:
		return -1 - i64(value.number), true
	}
	return 0, false
}
