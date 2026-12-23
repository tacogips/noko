// Must not compile. Copy replacement stays private.
package main

import local "../../../odin/pluginregistry/local"

main :: proc() {
	entry := local.replace_copy
	_ = entry
}
