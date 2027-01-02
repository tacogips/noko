// Must compile. The typed companion of the negative probes.
package probe

import memory "../../../odin/memory"
import store "../../../odin/memory/store"

main :: proc() {
	r := memory.Revision{}
	r.version = 1
	_, _, _ = store.mutate("x", memory.Request{scope = "a", key = "k", delivery = "d", verb = .Put}, nil)
}
