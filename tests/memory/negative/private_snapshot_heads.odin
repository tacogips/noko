// Must not compile. The head loader of the snapshot store is not exported.
package probe

import store "../../../odin/memory/store"

main :: proc() {
	heads, _, _ := store.load_heads(nil, "a", context.allocator)
	_ = heads
}
