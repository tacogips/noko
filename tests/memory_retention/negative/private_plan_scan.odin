// Must not compile. A plan can only be made through the read-only dry run.
package probe

import store "../../../odin/memory/store"

main :: proc() {
	_, _ = store.plan_scan(nil, {}, false, 1, {})
}
