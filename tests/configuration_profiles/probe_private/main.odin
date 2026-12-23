// Negative control: private helpers must not be importable.
package main

import localconfig "../../../odin/localconfig"

main :: proc() {
	_ = localconfig.parse_generation
	_ = localconfig.catalog_load
}
