package main

// This package must not compile. Decoder and validation helpers are private.

import input "../../../odin/terminalinput"

main :: proc() {
	_ = input.paste_byte
	_ = input.marker_byte
	_ = input.append_text
	_ = input.clusters_ok
}
