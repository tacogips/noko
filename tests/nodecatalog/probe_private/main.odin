// Must not compile: every name below is private to its package. The import
// names equal the package names, so each refusal names its owner.
package main

import nodecatalog "../../../odin/nodecatalog"
import nodecataloglocal "../../../odin/nodecatalog/local"

main :: proc() {
	_ = nodecatalog.release_state
	_ = nodecatalog.delete_key
	_ = nodecataloglocal.parse_json
	_ = nodecataloglocal.read_file
	_ = nodecataloglocal.load_registry
}
