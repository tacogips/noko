package runtimesession

// The one-read run session of docs/migration/graphql-runtime.md ("Runtime
// session wrapper"). It wraps flowapi.Session, which is left unchanged: its
// session_dispatch still counts every resolver entry, so the file server and the
// catalog host keep their multi-root behavior. This package adds the bound that
// only the runtime host needs, at most one dispatch per run, and models whether
// the one granted read ended in a receipt or in unavailable state.
//
// Pure: no effect, no host import. Every transition returns whether it was
// accepted and leaves the whole value unchanged when it is refused. The runtime
// host drives every flowapi transition through this wrapper, so no caller can
// reach flowapi.session_dispatch directly, and `rs_dispatch` is the only entry
// to the store read.

import flowapi "../flowapi"

// The cap is fixed: one transport attempt, one read.
SLOTS :: 1

Read_State :: enum u8 {
	Idle,        // no read granted for the current request
	Granted,     // the single read is in progress; a transport borrow is live
	Succeeded,   // the read produced a confirmed receipt (terminal may be null)
	Unavailable, // the read failed, or the request ended while it was granted
}

Runtime_Session :: struct {
	base: flowapi.Session,
	read: Read_State,
}

rs_init :: proc "contextless" (s: ^Runtime_Session) {
	s^ = {}
	flowapi.session_init(&s.base, SLOTS)
}

rs_prepare :: proc "contextless" (s: ^Runtime_Session, ok: bool) -> bool {
	return flowapi.session_prepare(&s.base, ok)
}

rs_bind :: proc "contextless" (s: ^Runtime_Session, ok: bool) -> bool {
	return flowapi.session_bind(&s.base, ok)
}

// Reserve the one attempt. A fresh request has granted no read.
rs_begin :: proc "contextless" (s: ^Runtime_Session) -> bool {
	if !flowapi.session_begin(&s.base) { return false }
	s.read = .Idle
	return true
}

rs_identify :: proc "contextless" (s: ^Runtime_Session, ok: bool) -> bool {
	return flowapi.session_identify(&s.base, ok)
}

rs_check :: proc "contextless" (s: ^Runtime_Session, allowed: bool) -> bool {
	return flowapi.session_check(&s.base, allowed)
}

// Grant the single read. It needs no earlier dispatch and no earlier grant, and
// flowapi must itself accept: current identity, admission and a live borrow.
// A second call, a call before identify or check, or one after finish changes
// nothing. An accepted call is the only permission to call runhost.session_read.
rs_dispatch :: proc "contextless" (s: ^Runtime_Session) -> bool {
	if s.base.dispatches != 0 || s.read != .Idle { return false }
	if !flowapi.session_dispatch(&s.base) { return false }
	s.read = .Granted
	return true
}

// Record how the granted read ended. Success moves to Succeeded, anything else
// to Unavailable. The two outcomes are distinct and absorbing for the request.
rs_settle :: proc "contextless" (s: ^Runtime_Session, ok: bool) -> bool {
	if s.read != .Granted || !s.base.borrow { return false }
	s.read = .Succeeded if ok else .Unavailable
	return true
}

// The transport call returned. A granted read must be settled first: a
// disconnect or timeout is a settled Unavailable followed by finish.
rs_finish :: proc "contextless" (s: ^Runtime_Session, nonfatal: bool) -> bool {
	if s.read == .Granted { return false }
	return flowapi.session_finish(&s.base, nonfatal)
}

rs_stop :: proc "contextless" (s: ^Runtime_Session) -> bool {
	return flowapi.session_stop(&s.base)
}

// One orderly release step, refused while a transport call or a granted read
// is live.
rs_release :: proc "contextless" (s: ^Runtime_Session) -> bool {
	if s.base.borrow || s.read == .Granted { return false }
	return flowapi.session_release(&s.base)
}

// Abstract process death. flowapi clears the borrow, so a granted read settles
// to Unavailable in the same step and `Granted implies borrow` still holds.
// No release event is added.
rs_hard_exit :: proc "contextless" (s: ^Runtime_Session) -> bool {
	if !flowapi.session_hard_exit(&s.base) { return false }
	if s.read == .Granted { s.read = .Unavailable }
	return true
}

// The invariants of the design, asserted after every step by tests and replay.
rs_invariant :: proc "contextless" (s: ^Runtime_Session) -> bool {
	b := &s.base
	if b.dispatches < 0 || b.dispatches > 1 { return false }
	if s.read != .Idle && b.dispatches != 1 { return false }
	if s.read == .Granted && !b.borrow { return false }
	if b.admitted && !b.authenticated { return false }
	if b.release_events < 0 || b.release_events > 2 { return false }
	if b.phase == .Closed && (b.service_owned || b.listener_owned || b.borrow || s.read == .Granted) { return false }
	if b.phase == .Dead && (b.service_owned || b.listener_owned || b.borrow || s.read == .Granted) { return false }
	return true
}
