package main

// This program must not compile. Commit helpers stay private to the store.

import containerregistry_store "../../../odin/containerregistry/store"

main :: proc() {
	_ = containerregistry_store.publish
	_ = containerregistry_store.lock_registry
	_ = containerregistry_store.open_root
	_ = containerregistry_store.parse_document
	_ = containerregistry_store.render_document
}
