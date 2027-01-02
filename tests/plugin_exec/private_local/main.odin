// Must not compile. The child launcher is private to pluginexec_local.
package main

import local "../../../odin/pluginexec/local"

main :: proc() {
	_, _, _ = local.run_child({})
}
