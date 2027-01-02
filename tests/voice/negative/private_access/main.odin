// Must not compile. The helper adapter is private to odin/voice.
package main

import v "../../../../odin/voice"

main :: proc() {
	helper: v.Helper
	_ = v.discover_helper(&helper)
}
