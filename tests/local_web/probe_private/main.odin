package main

// Must not compile. Private state and representation helpers stay in webhost.

import "../../../odin/webhost"

main :: proc() {
	_ = webhost.read_port
	_ = webhost.publish
	_ = webhost.unpublish
	_ = webhost.mint_token
	_ = webhost.parse_head
}
