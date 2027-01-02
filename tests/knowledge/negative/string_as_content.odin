// Must not compile: a string is not a Content_ID.
package main

import kn "../../../odin/knowledge"

main :: proc() {
	digest: kn.Content_ID = "abc"
	_ = digest
}
