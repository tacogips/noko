#+test
package providertransport

import "core:testing"

@(private = "file")
pub :: proc() -> Addr {
	a := Addr{family = .V4}
	a.b[0], a.b[1], a.b[2], a.b[3] = 8, 8, 8, 8
	return a
}

@(private = "file")
secure :: proc() -> Session {
	s := session_new(.OpenAi)
	s = session_dial(s, .None)
	s = session_resolved(s, {pub()})
	s = session_connected(s, true)
	s = session_peer(s, pub(), 443)
	return session_tls(s, .Ok)
}

@(test)
success_path_writes_once_latched :: proc(t: ^testing.T) {
	s := secure()
	testing.expect_value(t, s.stage, Stage.Secure)
	testing.expect_value(t, s.dials, u8(1))
	testing.expect_value(t, s.connects, u8(1))
	testing.expect_value(t, s.resolver_starts, u8(1))
	ok: bool
	s, ok = session_write(s, 5, 10)
	testing.expect(t, ok && s.possible_write && s.writes == 1)
	s, ok = session_write(s, 9, 10) // partial sends are rechecked
	testing.expect(t, ok && s.writes == 2)
	s = session_release(s)
	testing.expect(t, s.possible_write)
}

@(test)
equality_expires :: proc(t: ^testing.T) {
	s, ok := session_write(secure(), 10, 10)
	testing.expect(t, !ok && s.fault == .Timeout && s.stage == .Terminal && !s.possible_write)
}

@(test)
second_dial_denied :: proc(t: ^testing.T) {
	s := session_dial(session_new(.Gemini), .None)
	s = session_dial(s, .None)
	testing.expect(t, s.stage == .Terminal && s.fault == .Policy && s.dials == 1)
}

@(test)
policy_denial_spends_dial_without_resolver :: proc(t: ^testing.T) {
	s := session_dial(session_new(.Gemini), .Host)
	testing.expect(t, s.stage == .Terminal && s.dials == 1 && s.resolver_starts == 0)
	testing.expect_value(t, session_new(.None).stage, Stage.Terminal)
}

@(test)
mixed_answers_never_connect :: proc(t: ^testing.T) {
	bad := Addr{family = .V4}
	bad.b[0] = 10
	s := session_dial(session_new(.OpenAi), .None)
	s = session_resolved(s, {pub(), bad})
	testing.expect(t, s.stage == .Terminal && s.fault == .Resolution && !s.pin_set)
	s = session_connected(s, true)
	testing.expect(t, s.connects == 0 && s.fault == .Resolution) // first fault kept
}

@(test)
peer_mismatch_blocks_tls_and_write :: proc(t: ^testing.T) {
	other := pub()
	other.b[3] = 9
	for case_ in 0 ..< 2 {
		s := session_connected(session_resolved(session_dial(session_new(.OpenAi), .None), {pub()}), true)
		s = session_peer(s, other if case_ == 0 else pub(), 443 if case_ == 0 else 8443)
		testing.expect_value(t, s.fault, Fault.Peer)
		s = session_tls(s, .Ok)
		_, ok := session_write(s, 1, 10)
		testing.expect(t, !ok && s.fault == .Peer && s.writes == 0)
	}
}

@(test)
tls_failures_deny_write :: proc(t: ^testing.T) {
	for r in ([?]Tls_Result{.Validation, .Protocol}) {
		s := session_connected(session_resolved(session_dial(session_new(.OpenAi), .None), {pub()}), true)
		s = session_tls(session_peer(s, pub(), 443), r)
		_, ok := session_write(s, 1, 10)
		testing.expect(t, !ok && s.stage == .Terminal)
	}
}

@(test)
stop_is_permanent_and_release_idempotent :: proc(t: ^testing.T) {
	s := session_stop(secure(), .Cancelled)
	_, ok := session_write(s, 1, 10)
	testing.expect(t, !ok && s.fault == .Cancelled)
	s = session_stop(s, .Revoked)
	testing.expect_value(t, s.fault, Fault.Cancelled)
	s = session_release(session_release(s))
	testing.expect_value(t, s.stage, Stage.Released)
	s = session_stop(s, .Revoked)
	testing.expect_value(t, s.stage, Stage.Released)
	_, ok = session_write(s, 1, 10)
	testing.expect(t, !ok)
}

@(test)
possible_write_survives_later_faults :: proc(t: ^testing.T) {
	s, _ := session_write(secure(), 1, 10)
	s = session_stop(s, .Timeout)
	s = session_release(s)
	testing.expect(t, s.possible_write)
}

@(test)
adapter_is_ready_where_native_support_exists :: proc(t: ^testing.T) {
	testing.expect_value(t, ADAPTER_READY, NATIVE_SUPPORTED)
}

@(test)
write_before_tls_is_denied :: proc(t: ^testing.T) {
	s := session_connected(session_resolved(session_dial(session_new(.OpenAi), .None), {pub()}), true)
	_, ok := session_write(s, 1, 10)
	testing.expect(t, !ok)
	s = session_peer(s, pub(), 443)
	s, ok = session_write(s, 1, 10)
	testing.expect(t, !ok && s.writes == 0 && !s.possible_write)
}

@(test)
second_connect_denied :: proc(t: ^testing.T) {
	s := session_connected(session_resolved(session_dial(session_new(.OpenAi), .None), {pub()}), true)
	s = session_connected(s, true)
	testing.expect(t, s.stage == .Terminal && s.fault == .Policy && s.connects == 1)
}

@(test)
connect_failure_is_terminal :: proc(t: ^testing.T) {
	s := session_connected(session_resolved(session_dial(session_new(.OpenAi), .None), {pub()}), false)
	testing.expect(t, s.stage == .Terminal && s.fault == .Connect)
}

// White box boundary state where only the fault clause of write_allowed can
// deny. No reachable session holds it, a fault always leaves Secure.
@(test)
write_allowed_denies_faulted_secure_session :: proc(t: ^testing.T) {
	for f in ([?]Fault{.Revoked, .Cancelled, .Timeout, .Policy}) {
		s := secure()
		s.fault = f
		testing.expect(t, !write_allowed(s, 5, 10))
		s2, ok := session_write(s, 5, 10)
		testing.expect(t, !ok)
		testing.expect_value(t, s2.stage, Stage.Terminal)
		testing.expect_value(t, s2.fault, f)
		testing.expect_value(t, s2.writes, u32(0))
		testing.expect(t, !s2.possible_write)
	}
}
