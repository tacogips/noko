package main

// Must not compile. Parser and transport internals stay private.

import "../../../odin/webactions"
import "../../../odin/webhost"

main :: proc() {
	_ = webactions.take
	_ = webactions.read_string
	_ = webactions.accept
	_ = webhost.select_write
	_ = webhost.dispatch_write
	_ = webhost.publication_live
}
