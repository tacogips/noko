package main

// Must not compile. Representation helpers and the mount stay private.

import we "../../../odin/webeditor"
import "../../../odin/webhost"

main :: proc() {
	_ = we.digest
	_ = we.splice
	_ = we.token_used
	_ = webhost.editor_open
	_ = webhost.editor_cancel
	_ = webhost.publish_copy
}
