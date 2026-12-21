// Must not compile. The foreign SQLite declarations are private.
package probe

import store "../../../odin/memory/store"

main :: proc() {
	_ = store.sqlite3_libversion_number()
}
