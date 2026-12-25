#+test
package workflowconvert

import "base:runtime"
import "core:mem"
import "core:testing"

@(private = "file")
counted :: proc() -> Live {
	return {sizes = make(map[rawptr]int, 16, runtime.heap_allocator()), limit = max(int)}
}

@(test)
a_scratch_block_costs_one_request_and_a_header :: proc(t: ^testing.T) {
	live := counted()
	defer delete(live.sizes)
	s := scratch_make({live_proc, &live})
	a := mem.Allocator{scratch_proc, &s}
	blocks: [100][]u8
	asked := 0
	for &block, i in blocks {
		err: mem.Allocator_Error
		block, err = mem.alloc_bytes(i + 1, 8, a)
		testing.expect_value(t, err, nil)
		asked += i + 1
	}
	// Nothing else is asked of backing to remember them.
	testing.expect_value(t, live.requests, 100)
	testing.expect_value(t, s.requests, 100)
	testing.expect_value(t, live.live, asked + 100 * size_of(Block))

	// The newest, one in the middle and the oldest leave the list.
	for i in ([3]int{99, 50, 0}) {
		before := live.live
		testing.expect_value(t, mem.free(raw_data(blocks[i]), a), nil)
		testing.expect_value(t, live.live, before - (i + 1) - size_of(Block))
	}
	wide, err := mem.alloc_bytes(24, 64, a)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, uintptr(raw_data(wide)) % 64, 0)
	testing.expect_value(t, len(wide), 24)

	scratch_release(&s)
	testing.expect_value(t, live.live, 0)
	testing.expect_value(t, len(live.sizes), 0)
	scratch_release(&s)
}

@(test)
a_failed_resize_keeps_the_scratch_block :: proc(t: ^testing.T) {
	live := counted()
	defer delete(live.sizes)
	s := scratch_make({live_proc, &live})
	defer scratch_release(&s)
	a := mem.Allocator{scratch_proc, &s}
	block, err := mem.alloc_bytes(64, 8, a)
	if !testing.expect_value(t, err, nil) {
		return
	}
	for &b, i in block {
		b = u8(i)
	}
	held := live.live
	live.limit = held
	_, err = mem.resize_bytes(block, 256, 8, a)
	testing.expect_value(t, err, mem.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, live.live, held)
	testing.expect_value(t, block[63], 63)

	live.limit = max(int)
	grown: []u8
	grown, err = mem.resize_bytes(block, 256, 8, a)
	if !testing.expect_value(t, err, nil) || !testing.expect_value(t, len(grown), 256) {
		return
	}
	testing.expect_value(t, grown[63], 63)
	testing.expect_value(t, grown[64], 0)
	testing.expect_value(t, live.live, 256 + size_of(Block))
	testing.expect_value(t, mem.free(raw_data(grown), a), nil)
	testing.expect_value(t, live.live, 0)
}

@(test)
scratch_refuses_bad_requests_and_other_pointers :: proc(t: ^testing.T) {
	live := counted()
	defer delete(live.sizes)
	s := scratch_make({live_proc, &live})
	defer scratch_release(&s)
	Request :: struct {
		size, alignment: int,
		error:           mem.Allocator_Error,
	}
	requests := [?]Request{
		{8, 3, .Invalid_Argument},
		{8, 2 * SCRATCH_MAX_ALIGNMENT, .Invalid_Argument},
		{-1, 8, .Invalid_Argument},
		{max(int), 8, .Out_Of_Memory},
		{0, 8, .None},
	}
	for r in requests {
		bytes, err := scratch_proc(&s, .Alloc, r.size, r.alignment, nil, 0)
		testing.expect_value(t, err, r.error)
		testing.expect_value(t, len(bytes), 0)
	}
	testing.expect_value(t, live.requests, 0)

	// The words before the pointer are readable and name no scratch.
	other: [16]u64
	_, err := scratch_proc(&s, .Free, 0, 0, &other[8], 0)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, live.requests, 0)
	testing.expect_value(t, live.live, 0)
}

// A backing that refuses, before touching it, any release that is not exactly one
// of its live blocks, and counts the refusals.
@(private = "file")
Strict :: struct {
	live:    Live,
	refused: int,
}

@(private = "file")
strict_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	s := (^Strict)(data)
	if mode == .Free {
		held, known := s.live.sizes[old_memory]
		if !known || held != old_size {
			s.refused += 1
			return nil, .Invalid_Pointer
		}
	}
	return live_proc(&s.live, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
filled :: proc(bytes: []u8, value: u8) -> bool {
	for b in bytes {
		if b != value {
			return false
		}
	}
	return true
}

@(test)
a_foreign_pointer_is_neither_probed_nor_released :: proc(t: ^testing.T) {
	mine := Strict{live = counted()}
	theirs := Strict{live = counted()}
	defer delete(mine.live.sizes)
	defer delete(theirs.live.sizes)
	s := scratch_make({strict_proc, &mine})
	other := scratch_make({strict_proc, &theirs})
	defer scratch_release(&s)
	defer scratch_release(&other)
	a := mem.Allocator{scratch_proc, &s}

	blocks: [8][]u8
	for &block, i in blocks {
		err: mem.Allocator_Error
		block, err = mem.alloc_bytes(32, 8, a)
		if !testing.expect_value(t, err, nil) {
			return
		}
		mem.set(raw_data(block), byte(i + 1), len(block))
	}
	separate, heap_error := make([]u8, 32, runtime.heap_allocator())
	if !testing.expect_value(t, heap_error, nil) {
		return
	}
	defer delete(separate, runtime.heap_allocator())
	elsewhere, other_error := mem.alloc_bytes(32, 8, {scratch_proc, &other})
	if !testing.expect_value(t, other_error, nil) {
		return
	}
	// The five words before these bytes read as a header of s with no links:
	// previous, next, owner, base and size.
	padded: [32]u64
	padded[13] = u64(uintptr(&s))
	padded[14] = u64(uintptr(&padded[0]))
	padded[15] = 64
	mimic := mem.byte_slice(&padded[16], 32)
	foreigners := [3][]u8{separate, elsewhere, mimic}
	for foreigner, i in foreigners {
		mem.set(raw_data(foreigner), byte(0x40 + i), len(foreigner))
	}

	held, others := mine.live.live, theirs.live.live
	for foreigner, i in foreigners {
		_, err := scratch_proc(&s, .Free, 0, 0, raw_data(foreigner), len(foreigner))
		testing.expect_value(t, err, nil)
		testing.expect_value(t, mine.live.live, held)
		for mode in ([2]mem.Allocator_Mode{.Resize, .Resize_Non_Zeroed}) {
			// The copy is new memory of s; the input stays with its owner.
			copied, resize_error := scratch_proc(&s, mode, 48, 8, raw_data(foreigner), len(foreigner))
			if !testing.expect_value(t, resize_error, nil) || !testing.expect_value(t, len(copied), 48) {
				return
			}
			testing.expect(t, filled(copied[:32], byte(0x40 + i)))
			testing.expect(t, filled(foreigner, byte(0x40 + i)))
			testing.expect_value(t, mine.live.live, held + 48 + size_of(Block))
			testing.expect_value(t, mem.free(raw_data(copied), a), nil)
			testing.expect_value(t, mine.live.live, held)
			_, resize_error = scratch_proc(&s, mode, 0, 8, raw_data(foreigner), len(foreigner))
			testing.expect_value(t, resize_error, nil)
			testing.expect_value(t, mine.live.live, held)
		}
	}
	testing.expect_value(t, theirs.live.live, others)
	testing.expect_value(t, padded[13], u64(uintptr(&s)))

	// Blocks that are not the newest leave, and every other one is still found.
	for i in ([3]int{3, 0, 5}) {
		testing.expect_value(t, mem.free(raw_data(blocks[i]), a), nil)
		held -= 32 + size_of(Block)
		testing.expect_value(t, mine.live.live, held)
		// Freed once: a second time finds nothing.
		testing.expect_value(t, mem.free(raw_data(blocks[i]), a), nil)
		testing.expect_value(t, mine.live.live, held)
	}
	mine.live.limit = held
	_, err := mem.resize_bytes(blocks[1], 96, 8, a)
	testing.expect_value(t, err, mem.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, mine.live.live, held)
	mine.live.limit = max(int)
	grown: []u8
	grown, err = mem.resize_bytes(blocks[1], 96, 8, a)
	if !testing.expect_value(t, err, nil) || !testing.expect_value(t, len(grown), 96) {
		return
	}
	testing.expect(t, filled(grown[:32], 2))
	held += 96 - 32
	testing.expect_value(t, mine.live.live, held)
	for i in ([4]int{2, 4, 6, 7}) {
		testing.expect(t, filled(blocks[i], byte(i + 1)))
		testing.expect_value(t, mem.free(raw_data(blocks[i]), a), nil)
		held -= 32 + size_of(Block)
		testing.expect_value(t, mine.live.live, held)
	}
	testing.expect_value(t, mem.free(raw_data(grown), a), nil)
	testing.expect_value(t, mine.live.live, 0)

	// Many blocks in a scattered order, so blocks with blocks below them leave.
	many: [100][]u8
	for &block in many {
		block, err = mem.alloc_bytes(8, 8, a)
		if !testing.expect_value(t, err, nil) {
			return
		}
	}
	for i in 0 ..< 100 {
		before := mine.live.live
		testing.expect_value(t, mem.free(raw_data(many[i * 37 % 100]), a), nil)
		testing.expect_value(t, mine.live.live, before - 8 - size_of(Block))
	}
	// Release returns what is left, once.
	for _ in 0 ..< 5 {
		_, err = mem.alloc_bytes(8, 8, a)
		testing.expect_value(t, err, nil)
	}
	scratch_release(&s)
	scratch_release(&s)
	scratch_release(&other)
	testing.expect_value(t, mine.live.live, 0)
	testing.expect_value(t, theirs.live.live, 0)
	testing.expect_value(t, mine.refused, 0)
	testing.expect_value(t, theirs.refused, 0)
}
