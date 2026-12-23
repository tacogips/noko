package providertransport

// Pure session state machine. One dial, one connection attempt, no fallback.
// Every write requires the full chain of guards on the same session. A stop or
// fault is permanent. Only release advances a terminal session.

Stage :: enum u8 {
	Fresh,
	Bound,
	Dialing,
	Resolved,
	Connected,
	Peer_Verified,
	Secure,
	Terminal,
	Released,
}

Fault :: enum u8 {
	None,
	Policy,
	Resolution,
	Connect,
	Peer,
	Tls_Validation,
	Tls_Protocol,
	Timeout,
	Cancelled,
	Revoked,
}

Session :: struct {
	stage:           Stage,
	dest:            Destination,
	pin:             Addr,
	pin_set:         bool,
	dials:           u8, // dial spends, at most one
	connects:        u8, // numeric connects, at most one
	resolver_starts: u8,
	writes:          u32,
	possible_write:  bool, // latched before the first TLS application send
	fault:           Fault, // first fault only
}

session_new :: proc "contextless" (d: Destination) -> Session {
	if d == .None { return Session{stage = .Terminal, fault = .Policy} }
	return Session{stage = .Bound, dest = d}
}

@(private)
fail :: proc "contextless" (s: Session, f: Fault) -> Session {
	r := s
	if r.stage == .Released { return r }
	r.stage = .Terminal
	if r.fault == .None { r.fault = f }
	return r
}

// The dial is spent before any callback. A second dial is denied.
session_dial :: proc "contextless" (s: Session, denial: Denial) -> Session {
	if s.stage != .Bound || s.dials != 0 { return fail(s, .Policy) }
	r := s
	r.dials = 1
	if denial != .None { return fail(r, .Policy) }
	r.stage = .Dialing
	r.resolver_starts = 1
	return r
}

session_resolved :: proc "contextless" (s: Session, answers: []Addr) -> Session {
	if s.stage != .Dialing { return fail(s, .Policy) }
	pin, d := answer_select(answers)
	if d != .None { return fail(s, .Resolution) }
	r := s
	r.stage = .Resolved
	r.pin = pin
	r.pin_set = true
	return r
}

session_connected :: proc "contextless" (s: Session, ok: bool) -> Session {
	if s.stage != .Resolved || s.connects != 0 { return fail(s, .Policy) }
	r := s
	r.connects = 1
	if !ok { return fail(r, .Connect) }
	r.stage = .Connected
	return r
}

// The actual peer is compared against the whole pinned tuple before TLS.
session_peer :: proc "contextless" (s: Session, peer: Addr, peer_port: u16) -> Session {
	if s.stage != .Connected || !s.pin_set { return fail(s, .Policy) }
	if !addr_equal(s.pin, peer, PUBLIC_PORT, peer_port) { return fail(s, .Peer) }
	r := s
	r.stage = .Peer_Verified
	return r
}

Tls_Result :: enum u8 {
	Ok,
	Validation,
	Protocol,
}

session_tls :: proc "contextless" (s: Session, res: Tls_Result) -> Session {
	if s.stage != .Peer_Verified { return fail(s, .Policy) }
	switch res {
	case .Ok:
		r := s
		r.stage = .Secure
		return r
	case .Validation:
		return fail(s, .Tls_Validation)
	case .Protocol:
		return fail(s, .Tls_Protocol)
	}
	return fail(s, .Policy)
}

// Guard for every application write, including partial ones. Equality with
// the end denies.
write_allowed :: proc "contextless" (s: Session, now, end: i64) -> bool {
	return s.stage == .Secure && s.fault == .None && s.pin_set && s.dials == 1 && s.connects == 1 && now < end
}

// Records one write attempt. A denied write only records the first fault.
session_write :: proc "contextless" (s: Session, now, end: i64) -> (Session, bool) {
	if !write_allowed(s, now, end) {
		if s.stage == .Secure && s.fault == .None && now >= end { return fail(s, .Timeout), false }
		return fail(s, .Policy), false
	}
	r := s
	r.possible_write = true // latched before the send, never cleared
	r.writes += 1
	return r, true
}

session_stop :: proc "contextless" (s: Session, cause: Fault) -> Session {
	if cause != .Cancelled && cause != .Revoked && cause != .Timeout { return fail(s, .Policy) }
	return fail(s, cause)
}

// Release is idempotent and never clears facts.
session_release :: proc "contextless" (s: Session) -> Session {
	r := s
	r.stage = .Released
	return r
}
