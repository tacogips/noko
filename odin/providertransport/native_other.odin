#+build !darwin
package providertransport

// Other platforms have no adapter. open returns Unsupported before any effect,
// so none of these operations is reachable. They fail closed regardless.

import "core:c"
import "../../vendor/odin-http-client/odin/http"

NATIVE_SUPPORTED :: false

@(private)
Native :: struct {}

@(private)
native_init :: proc(st: ^State) {}

@(private)
native_prepare :: proc(st: ^State, l: http.Limits) -> Op {
	return .Failed
}

@(private)
native_reserve :: proc(st: ^State, l: http.Limits) -> Reserve_Status {
	return .Unsupported
}

@(private)
native_unreserve :: proc(st: ^State) -> bool {
	return false
}

@(private)
native_supervise :: proc() -> bool {
	return true
}

@(private)
native_host_entry :: proc() -> (bool, c.int) {
	return false, 0
}

@(private)
native_timing :: proc() -> Launch_Timing {
	return {}
}

@(private)
native_acceptance_exchange :: proc(st: ^State, der: []u8) -> (Trust_Verdict, Reserve_Status) {
	return .Failed, .Unsupported
}

@(private)
native_acceptance_stop_child :: proc() -> bool {
	return false
}

@(private)
native_acceptance_barrier :: proc(after_spawn: bool, ms: i64) {}

@(private)
native_resolve :: proc(st: ^State, host: string) -> (int, Op) {
	return 0, .Failed
}

@(private)
native_connect :: proc(st: ^State) -> Op {
	return .Failed
}

@(private)
native_peer :: proc(st: ^State) -> (Addr, u16, bool) {
	return {}, 0, false
}

@(private)
native_tls :: proc(st: ^State, host: string) -> (Tls_Result, Op) {
	return .Protocol, .Failed
}

@(private)
native_read :: proc(st: ^State, buf: []u8) -> (int, Op) {
	return 0, .Failed
}

@(private)
native_write :: proc(st: ^State, buf: []u8) -> (int, Op) {
	return 0, .Failed
}

@(private)
native_close :: proc(st: ^State) {}
