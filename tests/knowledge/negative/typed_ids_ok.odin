// Must compile: the same shapes with explicit, typed conversions.
package main

import kn "../../../odin/knowledge"

main :: proc() {
	raw: u64 = 7
	id := kn.Note_ID(raw)
	revision := kn.Revision(raw)
	cursor := kn.Cursor(u64(id))
	version := kn.Version(u64(revision))
	digest := kn.content_id_of(nil)
	_, _, _, _, _ = id, revision, cursor, version, digest
}
