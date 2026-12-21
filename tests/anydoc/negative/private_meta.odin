// Must not compile: the descriptor helpers of the Darwin adapter are private.
package main

import local "../../../odin/anydoc/local"

main :: proc() {
	_, _ = local.fd_meta(0)
}
