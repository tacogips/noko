// Negative control: private owner helpers must not be importable.
package main

import localconfig "../../../odin/localconfig"

main :: proc() {
	_ = localconfig.owner_publish
	_ = localconfig.owner_step
	_ = localconfig.shared_absorb
}
