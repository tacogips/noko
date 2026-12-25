#+build !darwin
// Other platforms have no callback listener yet.
package connector_google

import "core:time"

@(private)
CALLBACK_SUPPORTED :: false

@(private)
Listener :: struct {
	open: bool,
}

@(private)
Heard :: enum u8 {
	Nothing,
	Code,
	Refused,
	Too_Many,
}

@(private)
listener_open :: proc(l: ^Listener, port: u16) -> (u16, bool) {
	return 0, false
}

@(private)
listener_close :: proc(l: ^Listener) {}

@(private)
listener_step :: proc(l: ^Listener, wait: time.Duration, path, state: string, ctx: rawptr, take: proc(ctx: rawptr, kind: Callback_Kind, value: string)) -> Heard {
	return .Nothing
}
