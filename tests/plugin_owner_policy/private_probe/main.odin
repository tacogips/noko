// Must not compile. Writers and parser internals are private to the package.
package main

import store "../../../odin/pluginpolicy/local"
import registry "../../../odin/pluginregistry/local"

main :: proc() {
	_ = store.commit_release
	_ = store.write_change
	_ = registry.gather
	_ = registry.lock_transaction
	_ = store.publish
	_ = store.parse_document
	_ = store.render_document
	_ = store.open_dir
}
