// Local Sub node serving. This file is the pure admission decision shared by the
// host, its tests, the Lean model and the Quint replay. It reads nothing.
package meshserve

import rules "../meshrules"

Serve_Refusal :: enum u8 {
	None,
	Not_Configured,
	Role_Not_Sub,
	Missing_Listen,
	Invalid_Listen,
	Invalid_Socket,
	Invalid_Local_Bind,
	Tailscale_Unavailable,
}

Serve_Facts :: struct {
	configured:           bool,
	role:                 rules.Role,
	has_listen:           bool,
	listen_valid_tailnet: bool,
	socket_valid:         bool,
	has_local_bind:       bool,
	local_bind_loopback:  bool,
	tailscale_live:       bool,
}

// The order matches the historical sub host checks.
admit_serve :: proc(f: Serve_Facts) -> Serve_Refusal {
	if !f.configured {
		return .Not_Configured
	}
	if f.role != .Sub {
		return .Role_Not_Sub
	}
	if !f.has_listen {
		return .Missing_Listen
	}
	if !f.listen_valid_tailnet {
		return .Invalid_Listen
	}
	if !f.socket_valid {
		return .Invalid_Socket
	}
	if f.has_local_bind && !f.local_bind_loopback {
		return .Invalid_Local_Bind
	}
	if !f.has_local_bind && !f.tailscale_live {
		return .Tailscale_Unavailable
	}
	return .None
}

FEDERATION_UNAVAILABLE :: "live Tailscale peer federation is unavailable"

refusal_text :: proc(refusal: Serve_Refusal) -> string {
	switch refusal {
	case .None: return ""
	case .Not_Configured: return "mesh is not configured"
	case .Role_Not_Sub: return "mesh serve requires the Sub role"
	case .Missing_Listen: return "Sub requires a listen address"
	case .Invalid_Listen: return "invalid mesh listen address"
	case .Invalid_Socket: return "tailscale socket path must be absolute"
	case .Invalid_Local_Bind: return "local bind address must be loopback"
	case .Tailscale_Unavailable: return FEDERATION_UNAVAILABLE
	}
	return "mesh serve refused"
}

// Exactly 127.0.0.1 or ::1 with a numeric port. Port zero picks a free port.
loopback_bind :: proc(text: string) -> (address: rules.Address, ok: bool) {
	address = rules.parse_socket_addr(text) or_return
	want: [16]u8
	if address.v6 {
		want[15] = 1
	} else {
		want[0], want[3] = 127, 1
	}
	return address, address.ip == want
}

MAX_REQUEST_BOUND :: 1_000_000

// A canonical positive decimal request bound.
parse_request_bound :: proc(text: string) -> (n: int, ok: bool) {
	if len(text) == 0 || len(text) > 7 || text[0] == '0' {
		return 0, false
	}
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {
			return 0, false
		}
		n = n * 10 + int(c - '0')
	}
	return n, n <= MAX_REQUEST_BOUND
}
