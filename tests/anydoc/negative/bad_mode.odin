// Must not compile: an operation is a closed type, not an integer or a string.
package main

import anydoc "../../../odin/anydoc"

main :: proc() {
	r := anydoc.Request{}
	r.operation = "convert"
}
