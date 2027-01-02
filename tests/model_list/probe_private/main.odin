// Every name below is private. This package must not compile.
package main

import mc "../../../odin/modelcatalog"

main :: proc() {
	_ = mc.key_order
	_ = mc.serialized_after
	_ = mc.serialized_bound
	_ = mc.write_json_string
}
