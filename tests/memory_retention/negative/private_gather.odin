// Must not compile. Reachability evidence is private to the store package.
package probe

import store "../../../odin/memory/store"

main :: proc() {
	_ = store.gather(nil, {})
}
