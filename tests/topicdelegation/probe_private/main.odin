// This package must not compile. Lease internals are private to workboard.
// The import has no alias so each refusal names the package.
package main

import "../../../odin/workboard"

main :: proc() {
	_ = workboard.new_lease
	_ = workboard.name_busy
	_ = workboard.scope_check
	_ = workboard.scope_commit
	_ = workboard.graph_check
	_ = workboard.repeated
	_ = workboard.apply_signed
}
