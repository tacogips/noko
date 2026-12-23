// Must not compile. Internal publication and branch names stay private.
package main

import catalog "../../../odin/catalog"

main :: proc() {
	_ = catalog.publish_prepared
	_ = catalog.commit_publication
	_ = catalog.load_branch
	_ = catalog.plan_definition
	_ = catalog.record_definition
}
