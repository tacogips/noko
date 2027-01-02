#+build !darwin
package main

import catalog "../../connectors/catalog"

service_effects_local_handler :: proc(handler: catalog.Handler) -> bool {
	// The registration exists and carries a Darwin-only platform predicate.
	return handler != .None
}
