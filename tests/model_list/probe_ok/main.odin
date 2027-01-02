// The public surface of the legacy catalog compiles for an outside consumer.
package main

import mc "../../../odin/modelcatalog"
import pv "../../../odin/providers"

main :: proc() {
	snap: ^pv.Snapshot = new(pv.Snapshot)
	defer free(snap)
	storage, rows, r := mc.catalog(snap, mc.Filter{})
	defer delete(storage)
	assert(r == .None)
	assert(mc.show_index(rows, "") == -1)
	_ = mc.merge
	_ = mc.snapshot_candidates
	_ = mc.filter_syntax
	_ = mc.list_json
	_ = mc.list_text
	_ = mc.show_json
	_ = mc.entry_text
}
