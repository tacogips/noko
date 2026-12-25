// A secret string that does not show its bytes when formatted and is zeroed
// before its memory is released.
package connector_secret

import "base:runtime"
import "core:mem"

// Printing it with fmt shows an address, never the bytes.
Secret :: distinct rawptr

MAX_BYTES :: 16 * 1024

@(private)
Header :: struct {
	allocator: runtime.Allocator,
	length:    int,
}

// Copies value. False when empty, too long or out of memory.
make_secret :: proc(value: string, allocator := context.allocator) -> (Secret, bool) {
	if len(value) == 0 || len(value) > MAX_BYTES {return nil, false}
	block, err := mem.alloc_bytes(size_of(Header) + len(value), align_of(Header), allocator)
	if err != nil || len(block) != size_of(Header) + len(value) {return nil, false}
	h := (^Header)(raw_data(block))
	h.allocator = allocator
	h.length = len(value)
	copy(block[size_of(Header):], value)
	return Secret(h), true
}

// Borrowed until destroy. Empty for nil.
expose :: proc(s: Secret) -> string {
	if s == nil {return ""}
	h := (^Header)(rawptr(s))
	return string(([^]u8)(rawptr(uintptr(rawptr(s)) + size_of(Header)))[:h.length])
}

// Zeroes, frees and sets nil. Safe on nil.
destroy :: proc(s: ^Secret) {
	if s == nil || s^ == nil {return}
	h := (^Header)(rawptr(s^))
	a, size := h.allocator, size_of(Header) + h.length
	mem.zero_explicit(rawptr(s^), size)
	mem.free_with_size(rawptr(s^), size, a)
	s^ = nil
}

// Every byte is printable ASCII without a space (0x21 to 0x7e).
visible :: proc "contextless" (value: string) -> bool {
	for i in 0 ..< len(value) {
		if value[i] < 0x21 || value[i] > 0x7e {return false}
	}
	return true
}
