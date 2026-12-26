package cachepolicy

import "core:mem"

// Forwards to backing and remembers a failed allocation. The parser and the
// string builders of this package drop such failures, so a caller tests `failed`
// before it trusts or stores what was built. The Latch must outlive every use of
// its allocator, including a dynamic array or map that was made with it.
Latch :: struct {
	backing: mem.Allocator,
	failed:  bool,
}

latch_allocator :: proc(l: ^Latch) -> mem.Allocator {
	return {procedure = latch_proc, data = l}
}

@(private)
latch_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	l := (^Latch)(data)
	out, err := l.backing.procedure(l.backing.data, mode, size, alignment, old_memory, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if err != nil {l.failed = true}
	}
	return out, err
}
