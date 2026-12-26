#+build darwin
package reconcilestore

// Private memory of one call, freed together. A refused allocation is
// remembered, so no result built from a partial value is ever returned.

import "core:mem"

@(private)
Scratch_Block :: struct #align(16) {
	next:  ^Scratch_Block,
	bytes: int, // the whole allocation, header included
}

// lifetime: backing outlives the scratch, and every block is freed by
// scratch_release.
@(private)
Scratch :: struct {
	backing: mem.Allocator,
	head:    ^Scratch_Block,
	refused: bool,
}

// One block for each request, aligned as asked: maps need cache line alignment.
@(private)
scratch_take :: proc(s: ^Scratch, size, alignment: int) -> ([]byte, mem.Allocator_Error) {
	if size <= 0 {return nil, nil}
	align := max(alignment, align_of(Scratch_Block))
	if size > max(int) - align - size_of(Scratch_Block) {
		s.refused = true
		return nil, .Out_Of_Memory
	}
	total := size_of(Scratch_Block) + align + size
	raw, err := mem.alloc_bytes(total, align_of(Scratch_Block), s.backing)
	if err != nil || raw == nil {
		s.refused = true
		return nil, .Out_Of_Memory
	}
	block := (^Scratch_Block)(raw_data(raw))
	block.next, block.bytes = s.head, total
	s.head = block
	start := mem.align_forward_uintptr(uintptr(raw_data(raw)) + size_of(Scratch_Block), uintptr(align))
	return mem.byte_slice(rawptr(start), size), nil
}

@(private)
scratch_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Scratch)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		return scratch_take(s, size, alignment)
	case .Resize, .Resize_Non_Zeroed:
		out, err := scratch_take(s, size, alignment)
		if err == nil && old_memory != nil && out != nil {mem.copy(raw_data(out), old_memory, min(size, old_size))}
		return out, err
	case .Free:
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

@(private)
scratch_allocator :: proc(s: ^Scratch) -> mem.Allocator {
	return mem.Allocator{scratch_proc, s}
}

@(private)
scratch_release :: proc(s: ^Scratch) {
	for s.head != nil {
		block := s.head
		s.head = block.next
		mem.free_with_size(block, block.bytes, s.backing)
	}
}
