// Must compile. It uses the public companion of the private helper.
package main

import gm "../../../odin/connectors/gmail"

main :: proc() {
	_ = gm.valid_id("acct1")
}
