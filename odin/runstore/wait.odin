package runstore

import rs "../runstate"

// Canonical version-one store key bytes. The host only needs them to build
// the stable question ID. The record codec itself stays private.
KEY_BYTES :: 104

key_bytes :: proc "contextless" (key: rs.Key) -> (out: [KEY_BYTES]u8) {
	write_key(out[:], key)
	return
}
