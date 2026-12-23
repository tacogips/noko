// An independent consumer of the public store and catalog surface. It reopens
// one private namespace and prints the list document.
//
// usage: consumer ROOT NAME ACTOR [PROVIDER]
package main

import "core:fmt"
import "core:os"
import "core:strings"
import lc "../../../odin/localconfig"
import mc "../../../odin/modelcatalog"
import pv "../../../odin/providers"
import ps "../../../odin/providers/store"

run :: proc(args: []string) -> int {
	if len(args) != 4 && len(args) != 5 {return 2}
	loc, lr := lc.resolve(args[1], args[2])
	if lr != .None {return 2}
	snap := new(pv.Snapshot)
	defer free(snap)
	if ps.load(&loc, args[3], snap) != .None {return 1}
	filter: mc.Filter
	if len(args) == 5 {filter = {true, args[4]}}
	storage, rows, r := mc.catalog(snap, filter)
	if r != .None {return mc.reason_exit(r)}
	defer delete(storage)
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	mc.list_json(&b, rows)
	fmt.print(strings.to_string(b))
	return 0
}

main :: proc() {
	os.exit(run(os.args))
}
