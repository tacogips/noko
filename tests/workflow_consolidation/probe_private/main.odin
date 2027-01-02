// This program must not compile. Each name below is internal to its package.
package main

import "../../../odin/catalog"
import "../../../odin/flowapi"

main :: proc() {
	_ = catalog.upgrade_activation
	_ = catalog.insert_activation
	_ = catalog.carry_activation
	_ = catalog.load_facts
	_ = catalog.consolidation_fingerprint
	_ = catalog.admit_replacement
	_ = flowapi.consolidate_authorize
	_ = flowapi.consolidate_resolve
}
