// The states of a task that an agent runs, the bearer token rule and the
// capacity rule (docs/migration/noko-research-mesh.md, section 6). Pure and
// portable: the host, its tests and the Quint replay share them.
package meshserve

import "core:crypto"

// The stored phase of a sub task. The first value is never a terminal one.
Phase :: enum u8 {
	Pending,
	Running,
	Cancelling,
	Terminal,
}

Run_Event :: enum u8 {
	Claim,
	Cancel,
	Not_Launched, // proven: no drone row exists, so nothing was launched
	Settle,
}

// The one transition table. A refused event leaves the phase unchanged.
run_step :: proc "contextless" (p: Phase, e: Run_Event) -> (next: Phase, ok: bool) {
	switch p {
	case .Pending:
		#partial switch e {
		case .Claim: return .Running, true
		case .Cancel: return .Terminal, true
		}
	case .Running:
		#partial switch e {
		case .Cancel: return .Cancelling, true
		case .Not_Launched: return .Pending, true
		case .Settle: return .Terminal, true
		}
	case .Cancelling:
		#partial switch e {
		case .Cancel: return .Cancelling, true
		case .Not_Launched: return .Terminal, true
		case .Settle: return .Terminal, true
		}
	case .Terminal:
	}
	return p, false
}

phase_name :: proc "contextless" (p: Phase) -> string {
	switch p {
	case .Pending: return "pending"
	case .Running: return "running"
	case .Cancelling: return "cancelling"
	case .Terminal: return "terminal"
	}
	return ""
}

phase_parse :: proc "contextless" (text: string) -> (Phase, bool) {
	for p in Phase {
		if phase_name(p) == text {return p, true}
	}
	return .Pending, false
}

// Whether one more drone may be claimed or started. Nothing starts once a stop
// signal was seen.
may_start :: proc "contextless" (stopping: bool, live, max_drones: int) -> bool {
	return !stopping && live < max_drones
}

// Whether one more task may be accepted.
has_room :: proc "contextless" (not_terminal: i64, max_drones: int) -> bool {
	return not_terminal < i64(max_drones)
}

BEARER :: "Bearer "
TOKEN_ENV :: "NOKO_MESH_LOCAL_TOKEN"
TOKEN_REFUSAL :: "NOKO_MESH_LOCAL_TOKEN must hold 32 to 256 visible characters"
TOKEN_MIN :: 32
TOKEN_MAX :: 256

// Visible ASCII of the admitted length.
token_valid :: proc "contextless" (token: string) -> bool {
	if len(token) < TOKEN_MIN || len(token) > TOKEN_MAX {return false}
	for i in 0 ..< len(token) {
		if token[i] < 0x21 || token[i] > 0x7e {return false}
	}
	return true
}

// Exactly "Bearer TOKEN". The token is compared in constant time once the
// lengths agree; an invalid token admits nothing.
bearer_ok :: proc(header, token: string) -> bool {
	if !token_valid(token) || len(header) != len(BEARER) + len(token) || header[:len(BEARER)] != BEARER {
		return false
	}
	return crypto.compare_constant_time(transmute([]u8)header[len(BEARER):], transmute([]u8)token) == 1
}
