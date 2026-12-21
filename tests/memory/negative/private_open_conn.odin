// Must not compile. The private connection handle is not exported.
package probe

import store "../../../odin/memory/store"

main :: proc() {
	c, _ := store.open_conn("x", .Read)
	_ = c
}
