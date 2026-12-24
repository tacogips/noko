#+build !darwin
package modelfetch

import "core:mem"
import mc "../modelconfig"

@(private)
codex_fetch :: proc(r: Request, a: mem.Allocator) -> (mc.Listing, Reason) {
	return {}, .Launch
}
