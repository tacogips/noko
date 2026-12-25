#+build !darwin
// Other platforms have no connector transport yet: client_open reports
// Unsupported, so none of these runs.
package connector_transport

import http "../../../vendor/odin-http-client/odin/http"

@(private)
SUPPORTED :: false

@(private)
Part :: struct {
	fd: i32,
}

@(private)
dialer_for :: proc(ctx: ^Hop_Ctx) -> http.Dialer {
	return {}
}

@(private)
part_create :: proc(p: ^Part, path: string, replace := false) -> bool {
	return false
}

@(private)
part_reset :: proc(fd: i32) -> bool {
	return false
}

@(private)
part_commit :: proc(p: ^Part) -> bool {
	return false
}

@(private)
part_abort :: proc(p: ^Part) {}
