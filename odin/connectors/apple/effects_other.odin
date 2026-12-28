#+build !darwin
package connector_apple

import "core:mem"

@(private)
native_effect :: proc(ctx: rawptr, request: Effect_Request, allocator: mem.Allocator) -> ([]u8, Failure) {
	return nil, not_sent(failure(.Platform))
}
