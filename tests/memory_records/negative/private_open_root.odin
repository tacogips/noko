// Must not compile. The private root handle is not exported.
package probe

import store "../../../odin/memoryrecords/store"

main :: proc() {
	d, _ := store.open_root("x")
	_ = d
}
