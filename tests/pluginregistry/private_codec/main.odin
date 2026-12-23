// Must not compile. The manifest parser stays private.
package main

import reg "../../../odin/pluginregistry"

main :: proc() {
	_, _, _ = reg.parse_manifest("")
}
