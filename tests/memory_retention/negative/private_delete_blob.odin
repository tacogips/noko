// Must not compile. The guarded blob delete is private to the store package.
package probe

import store "../../../odin/memory/store"

main :: proc() {
	_ = store.delete_blob(nil, {})
}
