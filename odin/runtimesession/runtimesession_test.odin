#+test
package runtimesession

import "core:testing"
import flowapi "../flowapi"

// Drive a fresh session to Busy with identity and admission granted.
@(private = "file")
admitted_session :: proc(t: ^testing.T) -> (s: Runtime_Session) {
	rs_init(&s)
	testing.expect(t, rs_prepare(&s, true))
	testing.expect(t, rs_bind(&s, true))
	testing.expect(t, rs_begin(&s))
	testing.expect(t, rs_identify(&s, true))
	testing.expect(t, rs_check(&s, true))
	return
}

@(private = "file")
drain :: proc(t: ^testing.T, s: ^Runtime_Session) {
	rs_stop(s)
	for _ in 0 ..< 4 {
		if s.base.phase == .Closed { break }
		testing.expect(t, rs_release(s))
	}
}

@(test)
success_grants_one_read_and_releases_in_order :: proc(t: ^testing.T) {
	s := admitted_session(t)
	testing.expect_value(t, s.read, Read_State.Idle)
	testing.expect(t, rs_dispatch(&s))
	testing.expect_value(t, s.read, Read_State.Granted)
	testing.expect_value(t, s.base.dispatches, 1)
	testing.expect(t, s.base.borrow)
	testing.expect(t, rs_invariant(&s))
	// Neither finish nor release may run while the read is granted.
	before := s
	testing.expect(t, !rs_finish(&s, true))
	testing.expect(t, !rs_release(&s))
	testing.expect_value(t, s, before)
	testing.expect(t, rs_settle(&s, true))
	testing.expect_value(t, s.read, Read_State.Succeeded)
	testing.expect(t, rs_finish(&s, true))
	testing.expect_value(t, s.base.phase, flowapi.Phase.Draining)
	testing.expect(t, s.read == .Succeeded, "finish keeps the settled read for inspection")
	drain(t, &s)
	testing.expect_value(t, s.base.phase, flowapi.Phase.Closed)
	testing.expect_value(t, s.base.release_events, 2)
	testing.expect(t, rs_invariant(&s))
}

@(test)
unavailable_is_distinct_from_success :: proc(t: ^testing.T) {
	s := admitted_session(t)
	testing.expect(t, rs_dispatch(&s))
	testing.expect(t, rs_settle(&s, false))
	testing.expect_value(t, s.read, Read_State.Unavailable)
	// Absorbing: no second settle in either direction.
	before := s
	testing.expect(t, !rs_settle(&s, true))
	testing.expect(t, !rs_settle(&s, false))
	testing.expect_value(t, s, before)
	testing.expect(t, rs_finish(&s, true))
	testing.expect_value(t, s.read, Read_State.Unavailable)
}

@(test)
second_dispatch_is_refused_and_changes_nothing :: proc(t: ^testing.T) {
	s := admitted_session(t)
	testing.expect(t, rs_dispatch(&s))
	for settle in 0 ..< 3 {
		before := s
		testing.expect(t, !rs_dispatch(&s))
		testing.expect_value(t, s, before)
		testing.expect_value(t, s.base.dispatches, 1)
		if settle == 0 { testing.expect(t, rs_settle(&s, true)) }
	}
	testing.expect(t, rs_finish(&s, true))
	before := s
	testing.expect(t, !rs_dispatch(&s), "no dispatch after finish")
	testing.expect_value(t, s, before)
}

@(test)
no_read_before_identity_or_admission :: proc(t: ^testing.T) {
	s: Runtime_Session
	rs_init(&s)
	testing.expect(t, !rs_dispatch(&s), "New")
	testing.expect(t, rs_prepare(&s, true) && rs_bind(&s, true))
	testing.expect(t, !rs_dispatch(&s), "Ready")
	testing.expect(t, rs_begin(&s))
	testing.expect(t, !rs_dispatch(&s), "unauthenticated")
	testing.expect(t, !rs_identify(&s, false))
	testing.expect(t, !rs_check(&s, true), "identity must come first")
	testing.expect(t, !rs_dispatch(&s))
	testing.expect(t, rs_identify(&s, true))
	testing.expect(t, !rs_dispatch(&s), "unadmitted")
	testing.expect(t, !rs_check(&s, false))
	testing.expect(t, !rs_dispatch(&s), "denied")
	testing.expect_value(t, s.read, Read_State.Idle)
	testing.expect_value(t, s.base.dispatches, 0)
	testing.expect(t, rs_finish(&s, true))
	testing.expect_value(t, s.read, Read_State.Idle)
	testing.expect_value(t, s.base.dispatches, 0)
	drain(t, &s)
	testing.expect_value(t, s.base.phase, flowapi.Phase.Closed)
}

@(test)
settle_needs_a_granted_read :: proc(t: ^testing.T) {
	s := admitted_session(t)
	before := s
	testing.expect(t, !rs_settle(&s, true))
	testing.expect(t, !rs_settle(&s, false))
	testing.expect_value(t, s, before)
}

@(test)
disconnect_settles_unavailable_then_finish :: proc(t: ^testing.T) {
	s := admitted_session(t)
	testing.expect(t, rs_dispatch(&s))
	testing.expect(t, rs_settle(&s, false))
	testing.expect(t, rs_finish(&s, false))
	testing.expect_value(t, s.read, Read_State.Unavailable)
	testing.expect_value(t, s.base.dispatches, 1)
	testing.expect_value(t, s.base.phase, flowapi.Phase.Draining)
}

@(test)
hard_exit_settles_a_granted_read_without_a_release_event :: proc(t: ^testing.T) {
	s := admitted_session(t)
	testing.expect(t, rs_dispatch(&s))
	testing.expect(t, rs_hard_exit(&s))
	testing.expect_value(t, s.base.phase, flowapi.Phase.Dead)
	testing.expect_value(t, s.read, Read_State.Unavailable)
	testing.expect_value(t, s.base.release_events, 0)
	testing.expect_value(t, s.base.dispatches, 1)
	testing.expect(t, rs_invariant(&s))
	before := s
	testing.expect(t, !rs_release(&s))
	testing.expect(t, !rs_hard_exit(&s))
	testing.expect(t, !rs_dispatch(&s))
	testing.expect_value(t, s, before)
	// A hard exit with no granted read leaves the read state alone.
	idle := admitted_session(t)
	testing.expect(t, rs_hard_exit(&idle))
	testing.expect_value(t, idle.read, Read_State.Idle)
}

@(test)
stop_while_busy_waits_for_finish :: proc(t: ^testing.T) {
	s := admitted_session(t)
	testing.expect(t, rs_dispatch(&s))
	testing.expect(t, rs_stop(&s))
	testing.expect_value(t, s.base.phase, flowapi.Phase.Busy)
	testing.expect(t, !rs_release(&s), "release is refused while borrowed")
	testing.expect(t, rs_settle(&s, true))
	testing.expect(t, !rs_release(&s), "release is still refused until finish returns the borrow")
	testing.expect(t, rs_finish(&s, true))
	drain(t, &s)
	testing.expect_value(t, s.base.phase, flowapi.Phase.Closed)
	testing.expect_value(t, s.base.release_events, 2)
}

@(test)
failed_mount_releases_only_what_was_acquired :: proc(t: ^testing.T) {
	a: Runtime_Session
	rs_init(&a)
	testing.expect(t, rs_prepare(&a, false))
	drain(t, &a)
	testing.expect_value(t, a.base.phase, flowapi.Phase.Closed)
	testing.expect_value(t, a.base.release_events, 0)
	b: Runtime_Session
	rs_init(&b)
	testing.expect(t, rs_prepare(&b, true) && rs_bind(&b, false))
	drain(t, &b)
	testing.expect_value(t, b.base.phase, flowapi.Phase.Closed)
	testing.expect_value(t, b.base.release_events, 1)
}

@(test)
cap_is_one_attempt :: proc(t: ^testing.T) {
	s := admitted_session(t)
	testing.expect_value(t, s.base.cap, u64(1))
	testing.expect(t, rs_finish(&s, true))
	testing.expect_value(t, s.base.phase, flowapi.Phase.Draining)
	testing.expect(t, !rs_begin(&s))
}

// flowapi.Session is unchanged: its own dispatch still counts every resolver
// entry, which is what the file server and the catalog host rely on.
@(test)
flowapi_session_keeps_multi_root_dispatch :: proc(t: ^testing.T) {
	bare: flowapi.Session
	flowapi.session_init(&bare, 1)
	testing.expect(t, flowapi.session_prepare(&bare, true) && flowapi.session_bind(&bare, true))
	testing.expect(t, flowapi.session_begin(&bare))
	testing.expect(t, flowapi.session_identify(&bare, true) && flowapi.session_check(&bare, true))
	for _ in 0 ..< 5 { testing.expect(t, flowapi.session_dispatch(&bare)) }
	testing.expect_value(t, bare.dispatches, 5)
}

// ---- exhaustive reachability, with an off-by-one control ----------------

Action :: enum u8 {
	Prepare_Ok, Prepare_Fail, Bind_Ok, Bind_Fail, Begin,
	Identify_Ok, Identify_Fail, Check_Ok, Check_Fail, Dispatch,
	Settle_Ok, Settle_Fail, Finish_Ok, Finish_Fail, Stop, Release, Hard_Exit,
}

// The mutated wrapper of the control: it allows dispatches < 2 and drops the
// Idle requirement, the exact off-by-one the design names.
@(private = "file")
mutant_dispatch :: proc(s: ^Runtime_Session) -> bool {
	if s.base.dispatches >= 2 { return false }
	if !flowapi.session_dispatch(&s.base) { return false }
	s.read = .Granted
	return true
}

@(private = "file")
apply :: proc(s: ^Runtime_Session, a: Action, mutant: bool) -> bool {
	switch a {
	case .Prepare_Ok:   return rs_prepare(s, true)
	case .Prepare_Fail: return rs_prepare(s, false)
	case .Bind_Ok:      return rs_bind(s, true)
	case .Bind_Fail:    return rs_bind(s, false)
	case .Begin:        return rs_begin(s)
	case .Identify_Ok:  return rs_identify(s, true)
	case .Identify_Fail: return rs_identify(s, false)
	case .Check_Ok:     return rs_check(s, true)
	case .Check_Fail:   return rs_check(s, false)
	case .Dispatch:     return mutant_dispatch(s) if mutant else rs_dispatch(s)
	case .Settle_Ok:    return rs_settle(s, true)
	case .Settle_Fail:  return rs_settle(s, false)
	case .Finish_Ok:    return rs_finish(s, true)
	case .Finish_Fail:  return rs_finish(s, false)
	case .Stop:         return rs_stop(s)
	case .Release:      return rs_release(s)
	case .Hard_Exit:    return rs_hard_exit(s)
	}
	return false
}

// Breadth-first closure over every action from the initial state. Returns
// whether every reachable state satisfies the invariants and the number of
// states visited; a refused action must leave the state unchanged.
@(private = "file")
explore :: proc(mutant: bool) -> (invariant_held: bool, states: int, refusals_pure: bool) {
	start: Runtime_Session
	rs_init(&start)
	seen: [dynamic]Runtime_Session
	defer delete(seen)
	append(&seen, start)
	invariant_held, refusals_pure = true, true
	for next := 0; next < len(seen); next += 1 {
		for a in Action {
			s := seen[next]
			before := s
			accepted := apply(&s, a, mutant)
			if !accepted && s != before { refusals_pure = false }
			if !rs_invariant(&s) { invariant_held = false }
			known := false
			for old in seen { if old == s { known = true; break } }
			if !known { append(&seen, s) }
		}
	}
	return invariant_held, len(seen), refusals_pure
}

@(test)
every_reachable_state_keeps_the_invariants :: proc(t: ^testing.T) {
	held, states, pure := explore(false)
	testing.expect(t, held, "an invariant failed in a reachable state")
	testing.expect(t, pure, "a refused action changed the state")
	testing.expect(t, states > 20, "the exploration reached too few states to mean anything")
}

@(test)
off_by_one_mutant_violates_the_invariant :: proc(t: ^testing.T) {
	held, _, _ := explore(true)
	testing.expect(t, !held, "the dispatches < 2 mutant must break an invariant")
	s := admitted_session(t)
	testing.expect(t, mutant_dispatch(&s))
	testing.expect(t, mutant_dispatch(&s), "the mutant takes a second dispatch")
	testing.expect_value(t, s.base.dispatches, 2)
	testing.expect(t, !rs_invariant(&s))
}
