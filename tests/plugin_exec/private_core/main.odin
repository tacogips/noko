// Must not compile. The rule splitter is private to pluginexec.
package main

import px "../../../odin/pluginexec"

main :: proc() {
	_ = px.slug("x")
}
