package topic_memory_test

import "core:mem"
import "core:testing"
import tm "../../../odin/topicmemory"

Failure_Allocator :: struct {
	base: mem.Allocator,
	fail_at, count: int,
}

fail_at :: proc(data: rawptr, mode: mem.Allocator_Mode, size, align: int, old: rawptr, old_size: int,
               loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Failure_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		current := f.count
		f.count += 1
		if current == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.base.procedure(f.base.data, mode, size, align, old, old_size, loc)
}

@(test)
document_allocation_failure_leaves_no_result :: proc(t: ^testing.T) {
	data := "## Instructions\n## Preferences\n## Notes\n- {\"id\":\"x\",\"text\":\"sk-abcdefgh 😀\"}\n## History\n"
	completed := false
	for at in 0..<128 {
		// The fixed arena makes each request fallible and releases all partial
		// allocations together at the end of this attempt.
		storage: [8192]u8
		arena: mem.Arena
		mem.arena_init(&arena, storage[:])
		f := Failure_Allocator{mem.arena_allocator(&arena), at, 0}
		entries, canonical, result := tm.decode(data, {}, false, {fail_at, &f})
		if result == .None {
			testing.expect(t, len(entries) == 1 && entries[0].text == "[REDACTED] 😀")
			testing.expect(t, canonical != data && f.count == at)
			completed = true
			break
		}
		testing.expect(t, result == .Allocation && entries == nil && canonical == "")
	}
	testing.expect(t, completed)
}
