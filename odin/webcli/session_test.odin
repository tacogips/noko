#+test
#+build darwin
package webcli

import "core:mem"
import "core:testing"
import rs "../runstate"

@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
failing :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {return nil, .Out_Of_Memory}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, location)
}

// Fail each allocation in turn. A refused session keeps nothing, and the first
// success releases everything through session_destroy.
@(test)
session_allocation_failures_release_everything :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	header := rs.Header{identity = {run_id = 1, definition = 1, policy = 1}, limit = 8, deadline_ms = DEADLINE_MS}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	refused := 0
	created := false
	for budget in 0 ..< 4096 {
		state := Failing{mem.tracking_allocator(&track), budget}
		session := session_create(transmute([]u8)source, header, mem.Allocator{failing, &state})
		if session != nil {
			created = true
			session_destroy(session)
			testing.expect_value(t, len(track.allocation_map), 0)
			break
		}
		refused += 1
		testing.expect_value(t, len(track.allocation_map), 0)
	}
	// No diverging exit, so the deferred destroy also runs when this fails.
	testing.expect(t, created, "session creation never succeeded")
	testing.expect(t, refused > 0)
}
