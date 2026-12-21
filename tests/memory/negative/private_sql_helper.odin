// Must not compile. The SQL helpers are private to the store package.
package probe

import store "../../../odin/memory/store"

main :: proc() {
	_ = store.exec(nil, "SELECT 1")
}
