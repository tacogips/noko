#+build !darwin
package main

import sm "../../servicemanifest"
import "core:time"

service_serve_load :: proc(root_path: string, svc: ^sm.Service) -> (code: string) {
	return "unsupported_platform"
}

// The private root reader exists for Darwin only. Argument errors were already
// reported by the shared parser.
service_serve_run :: proc(opts: Service_Serve_Options, start: time.Tick) -> int {
	return service_refuse("unsupported_platform")
}
