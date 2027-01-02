// Must not compile: parser internals are private to odin/anydoc.
package main

import anydoc "../../../odin/anydoc"

main :: proc() {
	sink := anydoc.Sink{}
	_ = anydoc.rtf_convert(nil, &sink)
}
