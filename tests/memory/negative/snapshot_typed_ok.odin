// Must compile. The typed public snapshot API of the memory store.
package probe

import memory "../../../odin/memory"
import store "../../../odin/memory/store"

main :: proc() {
	h, err := store.snapshot_capture("x", "a", "s", 0, "d", 1)
	_ = err
	id := store.header_id(&h)
	_ = id
	_, rows, _ := store.snapshot_list("x", "a", "", 32)
	store.destroy_headers(rows)
	_, members, _ := store.snapshot_inspect("x", "a", "s")
	for i in 0 ..< len(members) {
		_ = memory.entry_key(&members[i])
	}
	store.destroy_entries(members)
	res, _ := store.snapshot_restore("x", "a", "s", 0, "r")
	_ = res.committed
}
