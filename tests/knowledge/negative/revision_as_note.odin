// Must not compile: a Revision is not a Note_ID.
package main

import kn "../../../odin/knowledge"

main :: proc() {
	revision := kn.Revision(1)
	id: kn.Note_ID = revision
	_ = id
}
