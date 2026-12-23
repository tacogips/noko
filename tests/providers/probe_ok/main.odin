// The public provider surface an external package may use.
package main

import pv "../../../odin/providers"
import ps "../../../odin/providers/store"

main :: proc() {
	s: ^pv.Snapshot = new(pv.Snapshot)
	defer free(s)
	next := new(pv.Snapshot)
	defer free(next)
	cmd := pv.Command{op = .List, grant = {.List}}
	_ = pv.decide(s, &cmd, next)
	_ = pv.view_count(next)
	_ = ps.load
	_ = ps.mutate
	_ = ps.file_source
}
