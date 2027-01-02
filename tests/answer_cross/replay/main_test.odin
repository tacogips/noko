package main

import "core:mem"
import "core:testing"

Failing :: struct {
	backing: mem.Allocator,
	left: int,
}

failing_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Failing)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if f.left == 0 {return nil, .Out_Of_Memory}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Each allocation of a session start fails in turn and everything is released.
// The test runner reports a leak or bad free as a failure.
@(test)
every_allocation_failure_releases_the_session :: proc(t: ^testing.T) {
	backing := context.allocator
	succeeded := false
	for budget in 0 ..< 32 {
		count, steps = 0, 0
		f := Failing{backing, budget}
		context.allocator = {failing_proc, &f}
		s: State
		ok := apply_init(&s, {op = "init"})
		cleanup(&s)
		context.allocator = backing
		if ok {
			testing.expect(t, budget > 0)
			succeeded = true
			break
		}
	}
	testing.expect(t, succeeded)
}
