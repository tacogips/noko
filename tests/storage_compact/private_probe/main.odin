package main

// Must not compile. The writable effect is private to the adapter and is only
// reachable through `run`, which plans first and applies the public decisions.

import local "../../../odin/storagecompact/local"

main :: proc() {
	_ = local.vacuum
}
