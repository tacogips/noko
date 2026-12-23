// Must not compile. Internal cleanup publication and reconstruction stay private.
package main

import catalog "../../../odin/catalog"

main :: proc() {
	_ = catalog.plan_retention
	_ = catalog.publish_retention
	_ = catalog.apply_recorded_retention
	_ = catalog.fence_retention
	_ = catalog.check_fence
}
