// Must not compile: SQLite symbols are private to the store.
package main

import cache "../../../odin/cache"

main :: proc() {
	_ = cache.sqlite3_create_function_v2
}
