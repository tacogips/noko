package workflowconvert

// Memory that is returned as a whole: one workflow's work, or one step's.

import "core:mem"

// Every request reaches backing, so a failing or bounded backing sees each one.
// live holds what has not been freed, itself from backing.
@(private)
Scratch :: struct {
	backing: mem.Allocator,
	live:    map[rawptr]int,
}

@(private)
scratch_make :: proc "contextless" (backing: mem.Allocator) -> (s: Scratch) {
	s.backing = backing
	s.live.allocator = backing
	return
}

// A resize allocates, copies and frees, so a failure leaves the old block valid.
@(private)
scratch_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	s := (^Scratch)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		return scratch_alloc(s, mode, size, alignment, location)
	case .Resize, .Resize_Non_Zeroed:
		bytes: []u8
		if size > 0 {
			alloc_mode: mem.Allocator_Mode = .Alloc if mode == .Resize else .Alloc_Non_Zeroed
			err: mem.Allocator_Error
			bytes, err = scratch_alloc(s, alloc_mode, size, alignment, location)
			if err != nil {
				return nil, err
			}
			if old_memory != nil {
				mem.copy(raw_data(bytes), old_memory, min(old_size, size))
			}
		}
		scratch_free(s, old_memory, location)
		return bytes, nil
	case .Free:
		scratch_free(s, old_memory, location)
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

@(private)
scratch_alloc :: proc(s: ^Scratch, mode: mem.Allocator_Mode, size, alignment: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
	bytes, err := s.backing.procedure(s.backing.data, mode, size, alignment, nil, 0, location)
	if err != nil || raw_data(bytes) == nil {
		return bytes, err
	}
	if _, failed := map_insert(&s.live, raw_data(bytes), size); failed != nil {
		_, _ = s.backing.procedure(s.backing.data, .Free, 0, 0, raw_data(bytes), size, location)
		return nil, .Out_Of_Memory
	}
	return bytes, nil
}

// A pointer this scratch does not hold is left alone.
@(private)
scratch_free :: proc(s: ^Scratch, pointer: rawptr, location := #caller_location) {
	size, held := s.live[pointer]
	if !held {
		return
	}
	delete_key(&s.live, pointer)
	_, _ = s.backing.procedure(s.backing.data, .Free, 0, 0, pointer, size, location)
}

@(private)
scratch_release :: proc(s: ^Scratch) {
	for pointer, size in s.live {
		_, _ = s.backing.procedure(s.backing.data, .Free, 0, 0, pointer, size)
	}
	delete(s.live)
	s.live = {}
}
