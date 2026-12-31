package decoder

import companion "../../../odin/companion"

// Every string in a decoded manifest borrows raw until the last use.
// The caller keeps its bytes live and immutable for that entire interval.
decode :: proc(raw: string) -> (companion.Manifest, companion.Decode_Status) {
	return companion.decode_manifest(raw)
}
