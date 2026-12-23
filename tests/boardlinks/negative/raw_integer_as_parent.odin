// Must not compile: a parent filter takes an item ID, not a raw integer value.
package main

import wp "../../../odin/workplan"

main :: proc() {
	raw: u64 = 1
	selection := wp.Select_Req{parent = raw}
	_ = selection
}
