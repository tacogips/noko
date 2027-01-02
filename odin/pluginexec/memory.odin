// What one reader's allocations came to. A reader that lost memory reports that
// instead of a verdict on its input, so a release that could not be read is
// never taken for one that does not match.
package pluginexec

import "base:runtime"
import "core:mem/virtual"

// The caller owns the value and it outlives the call it is passed to.
Reader_Memory :: struct {
	fail_at: int, // refuse this allocation, counted from one; only a test sets it
	count:   int, // allocations asked for
	lost:    bool, // one of them failed
	backing: runtime.Allocator, // set by the reader
}

@(private)
refused :: proc(m: ^Reader_Memory) -> bool {
	m.count += 1
	if m.count != m.fail_at {return false}
	m.lost = true
	return true
}

@(private)
watched_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	m := (^Reader_Memory)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if refused(m) {return nil, .Out_Of_Memory}
	}
	out, error := m.backing.procedure(m.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if error == .Out_Of_Memory {m.lost = true}
	return out, error
}

// backing with every refusal recorded in m.
// lifetime: the result borrows m; nothing that keeps it outlives the reader.
@(private)
watched :: proc(m: ^Reader_Memory, backing: runtime.Allocator) -> runtime.Allocator {
	m.backing = backing
	return {watched_proc, m}
}

// A new growing arena, or nil with the loss recorded.
@(private)
reader_arena :: proc(m: ^Reader_Memory) -> ^virtual.Arena {
	if refused(m) {return nil}
	arena, error := new(virtual.Arena)
	if error != nil {
		m.lost = true
		return nil
	}
	if refused(m) || virtual.arena_init_growing(arena) != nil {
		m.lost = true
		free(arena)
		return nil
	}
	return arena
}
