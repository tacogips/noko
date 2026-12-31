#+test
#+build darwin
package providertransport

// Deterministic offline tests of resolver ownership and classification. Lists
// are synthetic stack data handled by the borrowed classifier only. Nothing
// here starts a native lookup or touches a network.

import "core:testing"

@(private = "file")
Probe :: struct {
	cancelled: bool,
	revoked:   bool,
	cancels:   int,
}

@(private = "file")
probe_cancelled :: proc(ctx: rawptr) -> bool { return (^Probe)(ctx).cancelled }
@(private = "file")
probe_revoked :: proc(ctx: rawptr) -> bool { return (^Probe)(ctx).revoked }
@(private = "file")
probe_now :: proc(ctx: rawptr) -> i64 { return 0 }

@(private = "file")
cancel_count: int

// Fake native cancel, so no test ever calls the native cancel.
@(private = "file")
fake_cancel :: proc "c" (port: u32) {}

@(private = "file")
new_state :: proc(p: ^Probe) -> ^State {
	st := new(State)
	st.sess = session_new(.OpenAi)
	st.ctl = Control{ctx = p, cancelled = probe_cancelled, revoked = probe_revoked, now_ms = probe_now}
	now := tick_ns()
	st.start_ns = now
	st.prev_ns = now
	st.turn_end = now + 60 * SECOND_NS
	st.phase_end = now + 60 * SECOND_NS
	st.native.fd = -1
	return st
}

@(private = "file")
rec4 :: proc(a, b, c, d: u8) -> [16]u8 {
	return {16, AF_INET, 0, 0, a, b, c, d, 0, 0, 0, 0, 0, 0, 0, 0}
}

@(private = "file")
rec6 :: proc(last: u8, scope: u8 = 0) -> [28]u8 {
	r: [28]u8
	r[0] = 28
	r[1] = AF_INET6
	r[8] = 0x20
	r[9] = 0x01
	r[23] = last
	r[24] = scope
	return r
}

@(private = "file")
ai4 :: proc(sa: ^[16]u8, next: ^Addrinfo = nil) -> Addrinfo {
	return Addrinfo{family = AF_INET, addrlen = 16, addr = sa, next = next}
}

@(private = "file")
ai6 :: proc(sa: ^[28]u8, next: ^Addrinfo = nil) -> Addrinfo {
	return Addrinfo{family = AF_INET6, addrlen = 28, addr = sa, next = next}
}

@(private = "file")
arm :: proc(st: ^State) {
	r := &st.native.res
	r.cancel_fn = fake_cancel // never call native cancel on synthetic ports
	for i in 0 ..< 2 {
		r.fam[i] = .Pending
		r.live[i] = true
		r.port[i] = u32(100 + i)
	}
}

@(private = "file")
deliver_a :: proc(r: ^Resolver, sa: ^[16]u8) {
	ai := ai4(sa)
	classify_delivery(r, 0, 0, &ai)
}

@(private = "file")
deliver_aaaa :: proc(r: ^Resolver, sa: ^[28]u8) {
	ai := ai6(sa)
	classify_delivery(r, 1, 0, &ai)
}

@(test)
both_orders_give_stable_family_order :: proc(t: ^testing.T) {
	for order in 0 ..< 2 {
		p: Probe
		st := new_state(&p)
		defer free(st)
		arm(st)
		r := &st.native.res
		s4 := rec4(1, 2, 3, 4)
		s6 := rec6(9)
		if order == 0 {
			deliver_a(r, &s4)
			deliver_aaaa(r, &s6)
		} else {
			deliver_aaaa(r, &s6)
			deliver_a(r, &s4)
		}
		n, op := resolver_finish(st)
		testing.expect_value(t, op, Op.Ok)
		testing.expect_value(t, n, 2)
		testing.expect_value(t, st.answers[0].family, Family.V4)
		testing.expect_value(t, st.answers[0].b[3], u8(4))
		testing.expect_value(t, st.answers[1].family, Family.V6)
		testing.expect_value(t, st.answers[1].b[15], u8(9))
		testing.expect(t, !r.live[0] && !r.live[1], "delivery consumes the ports")
	}
}

@(test)
multiple_records_per_family :: proc(t: ^testing.T) {
	p: Probe
	st := new_state(&p)
	defer free(st)
	arm(st)
	r := &st.native.res
	a1, a2 := rec4(1, 1, 1, 1), rec4(2, 2, 2, 2)
	n2 := ai4(&a2)
	n1 := ai4(&a1, &n2)
	classify_delivery(r, 0, 0, &n1)
	b1 := rec6(1)
	deliver_aaaa(r, &b1)
	n, op := resolver_finish(st)
	testing.expect_value(t, op, Op.Ok)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, st.answers[1].b[0], u8(2))
	testing.expect_value(t, st.answers[2].family, Family.V6)
}

@(test)
one_and_both_no_data :: proc(t: ^testing.T) {
	p: Probe
	st := new_state(&p)
	defer free(st)
	arm(st)
	r := &st.native.res
	classify_delivery(r, 0, EAI_NODATA, nil)
	s6 := rec6(5)
	deliver_aaaa(r, &s6)
	n, op := resolver_finish(st)
	testing.expect_value(t, op, Op.Ok)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, st.answers[0].family, Family.V6)

	st2 := new_state(&p)
	defer free(st2)
	arm(st2)
	classify_delivery(&st2.native.res, 0, EAI_NONAME, nil)
	classify_delivery(&st2.native.res, 1, EAI_NODATA, nil)
	n, op = resolver_finish(st2)
	testing.expect_value(t, op, Op.Ok)
	testing.expect_value(t, n, 0)
}

@(test)
errors_and_empty_success_fail_closed :: proc(t: ^testing.T) {
	statuses := [?]i32{1, -1, 3, 9, 104}
	for s in statuses {
		p: Probe
		st := new_state(&p)
		defer free(st)
		arm(st)
		r := &st.native.res
		classify_delivery(r, 0, s, nil)
		testing.expect_value(t, r.fam[0], Fam_State.Failed)
		s6 := rec6(1)
		deliver_aaaa(r, &s6)
		_, op := resolver_finish(st)
		testing.expect_value(t, op, Op.Failed)
	}
	// Success with no list is not completion, and no-data with a list is bad.
	p: Probe
	st := new_state(&p)
	defer free(st)
	arm(st)
	classify_delivery(&st.native.res, 0, 0, nil)
	testing.expect_value(t, st.native.res.fam[0], Fam_State.Failed)
	s4 := rec4(1, 1, 1, 1)
	ai := ai4(&s4)
	classify_delivery(&st.native.res, 1, EAI_NODATA, &ai)
	testing.expect_value(t, st.native.res.fam[1], Fam_State.Failed)
}

@(test)
one_family_missing_is_not_complete :: proc(t: ^testing.T) {
	p: Probe
	st := new_state(&p)
	defer free(st)
	arm(st)
	s4 := rec4(1, 1, 1, 1)
	deliver_a(&st.native.res, &s4)
	_, op := resolver_finish(st)
	testing.expect_value(t, op, Op.Failed)
}

@(test)
invalid_and_scoped_addresses_poison :: proc(t: ^testing.T) {
	p: Probe
	st := new_state(&p)
	defer free(st)
	arm(st)
	r := &st.native.res
	scoped := rec6(1, 3)
	deliver_aaaa(r, &scoped)
	testing.expect(t, r.bad, "scope id")
	testing.expect_value(t, r.fam[1], Fam_State.Failed)

	st2 := new_state(&p)
	defer free(st2)
	arm(st2)
	wrong := rec4(1, 1, 1, 1)
	wrong[1] = AF_INET6
	deliver_a(&st2.native.res, &wrong)
	testing.expect(t, st2.native.res.bad, "family byte")

	st3 := new_state(&p)
	defer free(st3)
	arm(st3)
	nil_addr := Addrinfo{family = AF_INET, addrlen = 16}
	classify_delivery(&st3.native.res, 0, 0, &nil_addr)
	testing.expect(t, st3.native.res.bad, "nil sockaddr")

	st4 := new_state(&p)
	defer free(st4)
	arm(st4)
	short := rec4(1, 1, 1, 1)
	ai := ai4(&short)
	ai.addrlen = 8
	classify_delivery(&st4.native.res, 0, 0, &ai)
	testing.expect(t, st4.native.res.bad, "length")
}

@(test)
truncation_and_global_bound :: proc(t: ^testing.T) {
	p: Probe
	st := new_state(&p)
	defer free(st)
	arm(st)
	r := &st.native.res
	// One list over the bound is rejected while walking.
	sas: [MAX_ANSWER_RECORDS + 1][16]u8
	ais: [MAX_ANSWER_RECORDS + 1]Addrinfo
	for i in 0 ..< len(ais) {
		sas[i] = rec4(10, 0, 0, u8(i))
		ais[i] = ai4(&sas[i], &ais[i + 1] if i + 1 < len(ais) else nil)
	}
	classify_delivery(r, 0, 0, &ais[0])
	testing.expect(t, r.bad)
	testing.expect_value(t, r.fam[0], Fam_State.Failed)

	// Each family within its bound but the sum above it fails before dedup.
	st2 := new_state(&p)
	defer free(st2)
	arm(st2)
	r2 := &st2.native.res
	half := MAX_ANSWER_RECORDS / 2 + 1
	s6s: [MAX_ANSWER_RECORDS][28]u8
	a6s: [MAX_ANSWER_RECORDS]Addrinfo
	for i in 0 ..< half {
		sas[i] = rec4(10, 0, 0, 1) // identical, dedup must not lower the count
		ais[i] = ai4(&sas[i], &ais[i + 1] if i + 1 < half else nil)
		s6s[i] = rec6(1)
		a6s[i] = ai6(&s6s[i], &a6s[i + 1] if i + 1 < half else nil)
	}
	classify_delivery(r2, 0, 0, &ais[0])
	classify_delivery(r2, 1, 0, &a6s[0])
	testing.expect_value(t, r2.fam[0], Fam_State.Done)
	testing.expect_value(t, r2.fam[1], Fam_State.Done)
	_, op := resolver_finish(st2)
	testing.expect_value(t, op, Op.Failed)
}

@(test)
repeat_and_stale_deliveries_poison :: proc(t: ^testing.T) {
	p: Probe
	st := new_state(&p)
	defer free(st)
	arm(st)
	r := &st.native.res
	s4 := rec4(1, 1, 1, 1)
	deliver_a(r, &s4)
	testing.expect(t, !r.bad)
	deliver_a(r, &s4) // repeat after completion
	testing.expect(t, r.bad)
	s6 := rec6(1)
	deliver_aaaa(r, &s6)
	_, op := resolver_finish(st)
	testing.expect_value(t, op, Op.Failed)

	st2 := new_state(&p)
	defer free(st2) // idle family: a callback with no operation is stale
	deliver_a(&st2.native.res, &s4)
	testing.expect(t, st2.native.res.bad)
}

@(test)
delivered_failure_is_never_cancelled_again :: proc(t: ^testing.T) {
	p: Probe
	st := new_state(&p)
	defer free(st)
	arm(st)
	r := &st.native.res
	r.cancel_fn = proc "c" (port: u32) { cancel_count += 1 }
	cancel_count = 0
	classify_delivery(r, 0, 1, nil) // delivered failure consumes port 100
	testing.expect(t, !r.live[0])
	resolver_cancel(st)
	// Only the undelivered family is cancelled, exactly once.
	testing.expect_value(t, cancel_count, 1)
	resolver_cancel(st)
	testing.expect_value(t, cancel_count, 1)
	testing.expect_value(t, r.fam[1], Fam_State.Failed)
}

@(test)
cancellation_and_revocation_stop_before_effect :: proc(t: ^testing.T) {
	for kind in 0 ..< 2 {
		p: Probe
		st := new_state(&p)
		defer free(st)
		arm(st)
		r := &st.native.res
		r.cancel_fn = fake_cancel
		s4 := rec4(1, 1, 1, 1)
		s6 := rec6(1)
		deliver_a(r, &s4)
		deliver_aaaa(r, &s6)
		if kind == 0 { p.cancelled = true } else { p.revoked = true }
		n, op := resolver_finish(st)
		testing.expect_value(t, op, Op.Cancelled if kind == 0 else Op.Revoked)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, st.answers[0].b[0], u8(0)) // no effect
	}
}

@(test)
expired_deadline_stops_before_effect :: proc(t: ^testing.T) {
	p: Probe
	st := new_state(&p)
	defer free(st)
	arm(st)
	r := &st.native.res
	s4 := rec4(1, 1, 1, 1)
	s6 := rec6(1)
	deliver_a(r, &s4)
	deliver_aaaa(r, &s6)
	st.phase_end = tick_ns() - 1
	n, op := resolver_finish(st)
	testing.expect_value(t, op, Op.Timeout)
	testing.expect_value(t, n, 0)
}

@(test)
mixed_no_data_and_error_fail_closed :: proc(t: ^testing.T) {
	for order in 0 ..< 2 {
		p: Probe
		st := new_state(&p)
		defer free(st)
		arm(st)
		r := &st.native.res
		if order == 0 {
			classify_delivery(r, 0, EAI_NODATA, nil)
			classify_delivery(r, 1, 2, nil) // transient failure, not no-data
		} else {
			classify_delivery(r, 1, 2, nil)
			classify_delivery(r, 0, EAI_NONAME, nil)
		}
		testing.expect_value(t, r.fam[0] == .No_Data, true)
		testing.expect_value(t, r.fam[1], Fam_State.Failed)
		n, op := resolver_finish(st)
		testing.expect_value(t, op, Op.Failed)
		testing.expect_value(t, n, 0)
	}
}

@(test)
typed_destinations_deny_a_mixed_resolution_snapshot :: proc(t: ^testing.T) {
	for dest in ([?]Destination{.OpenRouter_Decisions, .OpenRouter_Extractions, .TypeSafe_SystemOne}) {
		for first_private in ([?]bool{false, true}) {
			p: Probe
			st := new_state(&p)
			defer free(st)
			st.sess = session_dial(session_new(dest), .None)
			arm(st)
			public := rec4(1, 2, 3, 4)
			private := rec4(10, 0, 0, 1)
			second := ai4(&public if first_private else &private)
			first := ai4(&private if first_private else &public, &second)
			classify_delivery(&st.native.res, 0, 0, &first)
			classify_delivery(&st.native.res, 1, EAI_NODATA, nil)
			n, op := resolver_finish(st)
			testing.expect_value(t, op, Op.Ok)
			testing.expect_value(t, n, 2)
			resolved := session_resolved(st.sess, st.answers[:n])
			testing.expect_value(t, resolved.dest, dest)
			testing.expect_value(t, resolved.stage, Stage.Terminal)
			testing.expect_value(t, resolved.fault, Fault.Resolution)
			testing.expect(t, !resolved.pin_set && resolved.connects == 0 && !resolved.possible_write)
		}
	}
}
