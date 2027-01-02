#+build darwin
package main

import catalog "../../connectors/catalog"
import host "../../connectors/host"

service_effects_local_handler :: proc(handler: catalog.Handler) -> bool {
	return host.handler_available(handler)
}
