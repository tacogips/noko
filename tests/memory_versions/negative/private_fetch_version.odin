// Must not compile. Callers cannot read snapshots around the owner checks.
package probe

import store "../../../odin/memoryrecords/store"

main :: proc() {
	_ = store.fetch_version
}
