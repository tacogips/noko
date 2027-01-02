// Prints the production decisions for the table that
// odin/connectors/transport/proofs/Hop.lean prints from the model.
package main

import "core:fmt"
import transport "../../../odin/connectors/transport"

refuse_name :: proc(c: transport.Code) -> string {
	#partial switch c {
	case .None:             return "none"
	case .Host_Refused:     return "host"
	case .Redirect_Refused: return "redirect"
	case .Redirect_Limit:   return "limit"
	}
	return "unexpected"
}

main :: proc() {
	hops := [?][2]int{{0, 0}, {0, 1}, {1, 1}, {1, 2}}
	for status in ([]int{301, 302, 303, 307, 308}) {
		for m in 0 ..< 32 {
			for h in hops {
				r := transport.hop_next(
					{
						status         = status,
						has_body       = m & 1 != 0,
						target_https   = m & 2 != 0,
						target_allowed = m & 4 != 0,
						same_authority = m & 8 != 0,
						live           = m & 16 != 0,
						hop            = h[0],
						max_hops       = h[1],
					},
				)
				fmt.printfln("hop %d %d %d %d %s %d %d", status, m, h[0], h[1], refuse_name(r.refuse), int(r.to_get), int(r.keep_credential))
			}
		}
	}
	Case :: struct {
		name: string,
		f:    transport.Retry_Facts,
	}
	base := transport.Retry_Facts{repeatable = true, status = 503, attempt = 1, attempts = 3, retry_after = -1, max_wait_ms = 30000, remaining_ms = 120000}
	with :: proc(f: transport.Retry_Facts, edit: proc(f: ^transport.Retry_Facts)) -> transport.Retry_Facts {
		f := f
		edit(&f)
		return f
	}
	cases := []Case {
		{"b1a", base},
		{"b1b", with(base, proc(f: ^transport.Retry_Facts) {f.attempt = 2})},
		{"b2c", with(base, proc(f: ^transport.Retry_Facts) {f.attempt = 3})},
		{"b3", with(base, proc(f: ^transport.Retry_Facts) {f.status, f.retry_after = 429, 2})},
		{"b4", with(base, proc(f: ^transport.Retry_Facts) {f.retry_after = 3})},
		{"b5", with(base, proc(f: ^transport.Retry_Facts) {f.status, f.retry_after = 429, 120})},
		{"b6", with(base, proc(f: ^transport.Retry_Facts) {f.repeatable = false})},
		{"b7", with(base, proc(f: ^transport.Retry_Facts) {f.repeatable, f.code, f.status = false, .Io, 0})},
		{"b8", base},
		{"b9a", with(base, proc(f: ^transport.Retry_Facts) {f.status = 500})},
		{"b9b", with(base, proc(f: ^transport.Retry_Facts) {f.status = 404})},
		{"b10", with(base, proc(f: ^transport.Retry_Facts) {f.delivered, f.code, f.status = true, .Io, 200})},
	}
	for c in cases {
		r := transport.retry_next(c.f)
		fmt.printfln("retry %s %d %d %d", c.name, int(r.again), r.wait_ms, int(r.limited))
	}
}
