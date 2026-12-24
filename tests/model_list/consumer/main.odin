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
import cfg "../../../odin/modelconfig"
import mstore "../../../odin/modelconfig/store"
import pv "../../../odin/providers"
import ps "../../../odin/providers/store"

run :: proc(args: []string) -> int {
	if len(args) != 4 && len(args) != 5 {return 2}
	loc, lr := lc.resolve(args[1], args[2])
	if lr != .None {return 2}
	snap := new(pv.Snapshot)
	defer free(snap)
	if ps.load(&loc, args[3], snap) != .None {return 1}
	// Defaults are configuration: the consumer supplies them as the CLI does.
	config, status := mstore.load(os.get_env("HOME", context.temp_allocator), context.temp_allocator)
	if status != .Ready && status != .Absent {return 1}
	for route in cfg.Route {
		driver, known := pv.driver_parse(cfg.route_name(route))
		if !known {continue}
		snap.defaults[driver], _ = pv.text_make(cfg.resolve(&config, route, "").model)
	}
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
