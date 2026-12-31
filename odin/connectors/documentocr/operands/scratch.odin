package documentocr_operands

import "core:mem"
import "core:mem/virtual"

// Scratch is bounded virtual memory for provider JSON, raw document encodings
// and publication buffers. Close zeroes the committed allocation before release.
Scratch :: virtual.Arena

scratch_open :: proc(s: ^Scratch, capacity: uint) -> bool {
	return virtual.arena_init_static(s, capacity, 64*1024) == nil
}

scratch_close :: proc(s: ^Scratch) {
	virtual.arena_free_all(s)
	virtual.arena_destroy(s)
}

scratch_allocator :: proc(s: ^Scratch) -> mem.Allocator {
	return virtual.arena_allocator(s)
}
