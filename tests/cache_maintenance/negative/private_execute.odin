// Must not compile: statements are private to the store.
package main

import cache "../../../odin/cache"

main :: proc() {
	_ = cache.execute
}
