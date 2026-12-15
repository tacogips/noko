package flowapi

// The run session of design.md ("Q, session"): a pure transition system with
// no effect. The host loop drives prepare, bind, begin, identify, finish,
// stop and release from the real events; the Quint replay drives every action.
// Each transition returns whether it was accepted and leaves the whole
// session unchanged when it is not.
//
// Resources are released in reverse acquisition order: listener, then
// service. A hard exit abstracts kernel reclamation after process death. It is
// terminal, clears no event counter and never counts as an orderly release.

Phase :: enum u8 {
	New,
	Prepared,
	Ready,
	Busy,
	Draining,
	Closed,
	Dead,
}

Session :: struct {
	phase:          Phase,
	cap, used:      u64,
	service_owned:  bool,
	listener_owned: bool,
	borrow:         bool, // a transport call is in progress
	authenticated:  bool,
	admitted:       bool,
	stop:           bool,
	release_events: int,
	dispatches:     int,
}

session_init :: proc "contextless" (s: ^Session, slots: u64) {
	s^ = {}
	s.cap = slots
}

// A validated mount: New -> Prepared. Failure latches stop and drains with
// nothing held.
session_prepare :: proc "contextless" (s: ^Session, ok: bool) -> bool {
	if s.phase != .New { return false }
	if ok {
		s.service_owned = true
		s.phase = .Prepared
	} else {
		s.stop = true
		s.phase = .Draining
	}
	return true
}

// A listener acquired and announced: Prepared -> Ready. Failure keeps the
// service and drains.
session_bind :: proc "contextless" (s: ^Session, ok: bool) -> bool {
	if s.phase != .Prepared { return false }
	if ok {
		s.listener_owned = true
		s.phase = .Ready
	} else {
		s.stop = true
		s.phase = .Draining
	}
	return true
}

// Reserve one slot (obligation B) before the transport is entered.
session_begin :: proc "contextless" (s: ^Session) -> bool {
	if s.phase != .Ready || s.stop || !s.service_owned || !s.listener_owned { return false }
	if !slot_can_reserve(s.cap, s.used) { return false }
	s.used = slot_next_used(s.cap, s.used)
	s.authenticated = false
	s.admitted = false
	s.borrow = true
	s.phase = .Busy
	return true
}

// Identity is decided by the transport callback. Only success is an accepted
// transition; a failed identity leaves the request unauthenticated.
session_identify :: proc "contextless" (s: ^Session, ok: bool) -> bool {
	if s.phase != .Busy || !s.borrow || s.authenticated || !ok { return false }
	s.authenticated = true
	return true
}

// The aggregate all-root gate. Identity must come first.
session_check :: proc "contextless" (s: ^Session, allowed: bool) -> bool {
	if s.phase != .Busy || !s.authenticated || s.admitted || !allowed { return false }
	s.admitted = true
	return true
}

// A resolver entry needs the current identity, admission and a live borrow.
session_dispatch :: proc "contextless" (s: ^Session) -> bool {
	if s.phase != .Busy || !s.borrow || !s.authenticated || !s.admitted { return false }
	s.dispatches += 1
	return true
}

// The transport call returned. Resume only for a nonfatal result with spare
// capacity and no pending stop; otherwise drain.
session_finish :: proc "contextless" (s: ^Session, nonfatal: bool) -> bool {
	if s.phase != .Busy || !s.borrow { return false }
	s.borrow = false
	s.authenticated = false
	s.admitted = false
	if nonfatal && !s.stop && slot_can_reserve(s.cap, s.used) {
		s.phase = .Ready
	} else {
		s.phase = .Draining
	}
	return true
}

// Latch stop. A busy session waits for finish; any other live session
// drains. A repeated stop has no second effect.
session_stop :: proc "contextless" (s: ^Session) -> bool {
	if s.stop || s.phase == .Closed || s.phase == .Dead { return false }
	s.stop = true
	if s.phase != .Busy { s.phase = .Draining }
	return true
}

// One orderly step while draining: the listener first, then the service,
// then Closed. At most one release event per call.
session_release :: proc "contextless" (s: ^Session) -> bool {
	if s.phase != .Draining || s.borrow { return false }
	if s.listener_owned {
		if !release_permit(s.listener_owned, s.borrow, s.stop) { return false }
		s.listener_owned = release_next_owned(s.listener_owned, s.borrow, s.stop)
		s.release_events += 1
		return true
	}
	if s.service_owned {
		if !release_permit(s.service_owned, s.borrow, s.stop) { return false }
		s.service_owned = release_next_owned(s.service_owned, s.borrow, s.stop)
		s.release_events += 1
		return true
	}
	s.phase = .Closed
	return true
}

// Abstract process death: the kernel reclaims everything, with no orderly
// release event. Nothing reopens a dead or closed run.
session_hard_exit :: proc "contextless" (s: ^Session) -> bool {
	if s.phase == .Closed || s.phase == .Dead { return false }
	s.phase = .Dead
	s.service_owned = false
	s.listener_owned = false
	s.borrow = false
	s.authenticated = false
	s.admitted = false
	s.stop = true
	return true
}
