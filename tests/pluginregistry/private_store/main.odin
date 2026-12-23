// Must not compile. Publication stays private.
package main

import local "../../../odin/pluginregistry/local"

main :: proc() {
	entry := local.publish
	_ = entry
}
