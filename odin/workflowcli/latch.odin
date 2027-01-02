package workflowcli

import "base:runtime"
import "core:mem"

// An append, a map insert or a builder write that gets no memory is silently
// short. A latch remembers the refusal, so the whole reading or rendering
// refuses instead of returning a shorter result.
@(private)
Latch :: struct {
	// lifetime: borrowed; it outlives everything made through the latch.
	parent: mem.Allocator,
	failed: bool,
}

// lifetime: the latch must outlive every container made with the result.
@(private)
latch_allocator :: proc(l: ^Latch) -> mem.Allocator {
	return {procedure = latch_proc, data = l}
}

@(private)
latch_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	l := (^Latch)(data)
	bytes, err := l.parent.procedure(l.parent.data, mode, size, alignment, old_memory, old_size, loc)
	// An unsupported mode is answered by the caller with another one.
	if err != nil && err != .Mode_Not_Implemented {
		l.failed = true
	}
	return bytes, err
}

// The built text, or nothing when any write was refused.
@(private)
latched_text :: proc(text: string, failed: bool) -> (string, bool) {
	if failed {
		return "", false
	}
	return text, true
}
