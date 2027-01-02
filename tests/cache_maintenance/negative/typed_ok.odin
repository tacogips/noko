// The public companion of the private probes. It compiles.
package main

import cache "../../../odin/cache"

main :: proc() {
	store := cache.Store{root = "unused"}
	_ = store
	_ = cache.message(.Busy)
}
