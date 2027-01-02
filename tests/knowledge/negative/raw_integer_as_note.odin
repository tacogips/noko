// Must not compile: a raw u64 is not a Note_ID.
package main

import kn "../../../odin/knowledge"

main :: proc() {
	raw: u64 = 5
	id: kn.Note_ID = raw
	_ = id
}
