// Must not compile: admitted connections are private.
package main

import cache "../../../odin/cache"

main :: proc() {
	_ = cache.open_conn
}
