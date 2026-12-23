// Must not compile. The connection opener is private to the store.
package main

import store "../../../odin/meshstore"

main :: proc() {
	_, _, _ = store.open_conn("/synthetic", .Read)
}
