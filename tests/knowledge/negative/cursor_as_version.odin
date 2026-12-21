// Must not compile: a Cursor is not a Version.
package main

import kn "../../../odin/knowledge"

main :: proc() {
	cursor := kn.Cursor(1)
	version: kn.Version = cursor
	_ = version
}
