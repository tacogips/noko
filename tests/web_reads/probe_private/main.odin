package main

// Must not compile. Encoding and host adapters stay private.

import "../../../odin/webhost"
import wr "../../../odin/webreads"

main :: proc() {
	_ = wr.put
	_ = wr.decimal
	_ = webhost.console_load
	_ = webhost.observe_instance
	_ = webhost.load_source
}
