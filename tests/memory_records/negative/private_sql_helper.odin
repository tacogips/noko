// Must not compile. Callers cannot run their own SQL.
package probe

import store "../../../odin/memoryrecords/store"

main :: proc() {
	_ = store.exec(nil, "select 1")
}
