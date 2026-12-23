// Must compile. The typed companion of the negative probes.
package probe

import memory "../../../odin/memory"
import store "../../../odin/memory/store"

main :: proc() {
	ev := memory.Evidence{verified = true, owned = true, complete = true, dated = true}
	_ = memory.collectable(ev)
	plan, _ := store.gc_dry_run("x", {}, false, 1)
	store.destroy_plan(plan)
}
