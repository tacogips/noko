#+test
package eventstore_policy

import "core:testing"

@(test)
receive_accepts_only_the_next_position :: proc(t: ^testing.T) {
	testing.expect_value(t, receive_decide(1, {cursor = 0}), Receive_Verdict.Accept)
	testing.expect_value(t, receive_decide(5, {cursor = 4}), Receive_Verdict.Accept)
	testing.expect_value(t, receive_decide(3, {cursor = 1}), Receive_Verdict.Gap)
	testing.expect_value(t, receive_decide(0, {cursor = 0}), Receive_Verdict.Invalid)
	testing.expect_value(t, receive_decide(-4, {cursor = 0}), Receive_Verdict.Invalid)
}

@(test)
existing_keys_are_compared_first_even_behind_the_cursor :: proc(t: ^testing.T) {
	testing.expect_value(t, receive_decide(2, {cursor = 9, key_found = true, key_same = true}), Receive_Verdict.Duplicate)
	testing.expect_value(t, receive_decide(2, {cursor = 9, key_found = true}), Receive_Verdict.Conflict)
	testing.expect_value(t, receive_decide(2, {cursor = 9, position_held = true}), Receive_Verdict.Conflict)
	// A duplicate wins over overlap so a lost reply can always be retried.
	testing.expect_value(t, receive_decide(1, {cursor = 0, key_found = true, key_same = true, unsettled = true}), Receive_Verdict.Duplicate)
}

@(test)
overlap_is_suppressed_without_consuming_the_next_input :: proc(t: ^testing.T) {
	testing.expect_value(t, receive_decide(2, {cursor = 0, unsettled = true}), Receive_Verdict.Overlap)
	testing.expect_value(t, receive_decide(1, {cursor = 0, unsettled = true}), Receive_Verdict.Overlap)
}

@(test)
cursor_exhaustion_is_checked_before_addition :: proc(t: ^testing.T) {
	testing.expect_value(t, receive_decide(max(i64), {cursor = max(i64) - 1}), Receive_Verdict.Accept)
	testing.expect_value(t, receive_decide(max(i64), {cursor = max(i64)}), Receive_Verdict.Exhausted)
	_, ok := next_cursor(max(i64), max(i64))
	testing.expect(t, !ok)
	v, ok2 := next_cursor(max(i64) - 1, max(i64))
	testing.expect(t, ok2 && v == max(i64))
	_, ok3 := next_cursor(0, 2)
	testing.expect(t, !ok3)
	_, ok4 := next_cursor(-1, 0)
	testing.expect(t, !ok4)
}

@(test)
deliver_issues_only_pending_and_never_reissues :: proc(t: ^testing.T) {
	ok := Deliver_Facts{phase = .Pending, authorized = true}
	testing.expect_value(t, deliver_decide(ok), Deliver_Verdict.Issue)
	testing.expect_value(t, deliver_decide({phase = .Pending, authorized = true, cancelled = true}), Deliver_Verdict.Cancel)
	testing.expect_value(t, deliver_decide({phase = .Pending}), Deliver_Verdict.Refuse)
	testing.expect_value(t, deliver_decide({phase = .Issued, authorized = true}), Deliver_Verdict.Mark_Uncertain)
	testing.expect_value(t, deliver_decide({phase = .Issued, authorized = true, published = true}), Deliver_Verdict.Awaiting_Ack)
	testing.expect_value(t, deliver_decide({phase = .Uncertain, authorized = true}), Deliver_Verdict.Blocked)
	testing.expect_value(t, deliver_decide({phase = .Confirmed, authorized = true}), Deliver_Verdict.Confirmed)
	for phase in Phase {
		for published in ([2]bool{false, true}) {
			v := deliver_decide({phase = phase, authorized = true, published = published})
			testing.expect(t, (v == .Issue) == (phase == .Pending))
		}
	}
}

@(test)
every_unconfirmed_attempt_after_issue_is_uncertain :: proc(t: ^testing.T) {
	testing.expect_value(t, settle_attempt(.Published), Settle.Keep_Issued_Published)
	testing.expect_value(t, settle_attempt(.Failed), Settle.Mark_Uncertain)
	testing.expect_value(t, settle_attempt(.Interrupted), Settle.Mark_Uncertain)
}

@(test)
ack_needs_authority_and_verified_evidence :: proc(t: ^testing.T) {
	good := Ack_Facts{phase = .Issued, authorized = true, evidence = .Verified, cursor = 3, position = 4}
	testing.expect_value(t, ack_decide(good), Ack_Verdict.Confirm)
	uncertain := good
	uncertain.phase = .Uncertain
	testing.expect_value(t, ack_decide(uncertain), Ack_Verdict.Confirm)
	pending := good
	pending.phase = .Pending
	testing.expect_value(t, ack_decide(pending), Ack_Verdict.Not_Pending)
	wrong := good
	wrong.authorized = false
	testing.expect_value(t, ack_decide(wrong), Ack_Verdict.Refuse)
	missing := good
	missing.evidence = .Missing
	testing.expect_value(t, ack_decide(missing), Ack_Verdict.Missing)
	mismatch := good
	mismatch.evidence = .Mismatch
	testing.expect_value(t, ack_decide(mismatch), Ack_Verdict.Mismatch)
	cancelled := good
	cancelled.cancelled = true
	testing.expect_value(t, ack_decide(cancelled), Ack_Verdict.Cancel)
	gap := good
	gap.position = 6
	testing.expect_value(t, ack_decide(gap), Ack_Verdict.Conflict)
}

@(test)
ack_is_idempotent_after_confirmation_but_refuses_wrong_authority :: proc(t: ^testing.T) {
	done := Ack_Facts{phase = .Confirmed, authorized = true, evidence = .Missing, cursor = 4, position = 4}
	testing.expect_value(t, ack_decide(done), Ack_Verdict.Already)
	done.authorized = false
	testing.expect_value(t, ack_decide(done), Ack_Verdict.Refuse)
}

@(test)
ack_at_the_numeric_limit_cannot_wrap :: proc(t: ^testing.T) {
	last := Ack_Facts{phase = .Issued, authorized = true, evidence = .Verified, cursor = max(i64) - 1, position = max(i64)}
	testing.expect_value(t, ack_decide(last), Ack_Verdict.Confirm)
	last.cursor = max(i64)
	testing.expect_value(t, ack_decide(last), Ack_Verdict.Conflict)
	zero := Ack_Facts{phase = .Issued, authorized = true, evidence = .Verified, cursor = 0, position = 1}
	testing.expect_value(t, ack_decide(zero), Ack_Verdict.Confirm)
}

@(test)
envelope_parses_exactly_one_shape :: proc(t: ^testing.T) {
	text := "noko-event 1\ninstance inst-1\nsource src.a\nevent e_1\ncursor 7\nlength 5\nhello"
	e, err := parse_envelope(transmute([]u8)text)
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, e.instance, "inst-1")
	testing.expect_value(t, e.source, "src.a")
	testing.expect_value(t, e.event, "e_1")
	testing.expect_value(t, e.position, i64(7))
	testing.expect_value(t, string(e.payload), "hello")
	empty := "noko-event 1\ninstance i\nsource s\nevent e\ncursor 1\nlength 0\n"
	e2, err2 := parse_envelope(transmute([]u8)empty)
	testing.expect(t, err2 == .None && len(e2.payload) == 0)
}

@(test)
envelope_rejects_malformed_truncated_and_oversized_input :: proc(t: ^testing.T) {
	bad := [?]struct {
		text: string,
		err:  Parse_Error,
	} {
		{"", .Truncated},
		{"noko-event 2\n", .Malformed},
		{"noko-event 1\ninstance i\nsource s\nevent e\ncursor 1\nlength 3\nab", .Truncated},
		{"noko-event 1\ninstance i\nsource s\nevent e\ncursor 1\nlength 3\nabcd", .Trailing},
		{"noko-event 1\nsource s\ninstance i\nevent e\ncursor 1\nlength 0\n", .Malformed},
		{"noko-event 1\ninstance i\ninstance i\nsource s\nevent e\ncursor 1\nlength 0\n", .Malformed},
		{"noko-event 1\ninstance i\nsource s\nevent e\ncursor 01\nlength 0\n", .Malformed},
		{"noko-event 1\ninstance i\nsource s\nevent e\ncursor 0\nlength 0\n", .Malformed},
		{"noko-event 1\ninstance i\nsource s\nevent e\ncursor 9223372036854775808\nlength 0\n", .Malformed},
		{"noko-event 1\ninstance i\nsource s\nevent e\ncursor -1\nlength 0\n", .Malformed},
		{"noko-event 1\ninstance i/x\nsource s\nevent e\ncursor 1\nlength 0\n", .Malformed},
		{"noko-event 1\ninstance i\nsource s\nevent e\ncursor 1\nlength 32769\n", .Oversized},
		{"noko-event 1\ninstance i\nsource s\nevent e\ncursor 1\nlength 1\n", .Truncated},
		{"noko-event 1\ninstance i\nsource s\nevent e\ncursor 1\nlength", .Truncated},
	}
	for c, i in bad {
		_, err := parse_envelope(transmute([]u8)c.text)
		testing.expectf(t, err == c.err, "case %d got %v want %v", i, err, c.err)
	}
	big := make([]u8, ENVELOPE_MAX + 1)
	defer delete(big)
	_, err := parse_envelope(big)
	testing.expect_value(t, err, Parse_Error.Oversized)
}

@(test)
position_parser_accepts_the_signed_range_only :: proc(t: ^testing.T) {
	v, ok := parse_position("9223372036854775807")
	testing.expect(t, ok && v == max(i64))
	_, ok = parse_position("9223372036854775808")
	testing.expect(t, !ok)
	_, ok = parse_position("99999999999999999999")
	testing.expect(t, !ok)
	_, ok = parse_position("")
	testing.expect(t, !ok)
	_, ok = parse_position("1x")
	testing.expect(t, !ok)
	_, ok = parse_position("+1")
	testing.expect(t, !ok)
}

@(test)
frame_binds_the_whole_tuple_and_payload :: proc(t: ^testing.T) {
	out: [FRAME_MAX]u8
	f := Frame_Fields{token = "0123456789abcdef0123456789abcdef", instance = "i", source = "s", event = "e", position = 12, payload = transmute([]u8)string("xy")}
	n, ok := frame_write(out[:], f)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		string(out[:n]),
		"noko-delivery 1\ntoken 0123456789abcdef0123456789abcdef\ninstance i\nsource s\nevent e\ncursor 12\nlength 2\nxy",
	)
	small: [10]u8
	_, ok = frame_write(small[:], f)
	testing.expect(t, !ok)
	f.token = "short"
	_, ok = frame_write(out[:], f)
	testing.expect(t, !ok)
	f.token = "0123456789abcdef0123456789abcdeF"
	_, ok = frame_write(out[:], f)
	testing.expect(t, !ok)
}

@(test)
identifiers_are_bounded_ascii :: proc(t: ^testing.T) {
	testing.expect(t, valid_id("a") && valid_id("A-b_c.9"))
	testing.expect(t, !valid_id("") && !valid_id(".a") && !valid_id("a/b") && !valid_id("a b") && !valid_id("é"))
	long: [65]u8
	for i in 0 ..< len(long) {
		long[i] = 'a'
	}
	testing.expect(t, valid_id(string(long[:64])) && !valid_id(string(long[:65])))
}

@(test)
reconcile_grants_retry_only_with_verified_absence_and_zero_effects :: proc(t: ^testing.T) {
	base := Reconcile_Facts{format = .Bound_V2, phase = .Uncertain, authorized = true, revision_ok = true, sink_ok = true, known = true, evidence = .Missing, zero_effects = true}
	testing.expect_value(t, reconcile_decide(.Retry, base), Reconcile_Verdict.Grant_Retry)
	// Absence alone is not enough.
	f := base
	f.zero_effects = false
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Remain_Uncertain)
	// Unknown evidence leaves uncertainty unchanged.
	f = base
	f.known = false
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Remain_Uncertain)
	// Mismatch and verified evidence never grant a retry.
	for ev in ([2]Evidence{.Mismatch, .Verified}) {
		f = base
		f.evidence = ev
		testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Remain_Uncertain)
	}
}

@(test)
reconcile_refuses_legacy_stale_wrong_sink_and_unauthorized :: proc(t: ^testing.T) {
	base := Reconcile_Facts{format = .Bound_V2, phase = .Uncertain, authorized = true, revision_ok = true, sink_ok = true, known = true, evidence = .Missing, zero_effects = true}
	f := base
	f.format = .Legacy_V1
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Unsupported)
	f = base
	f.revision_ok = false
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Stale)
	f = base
	f.sink_ok = false
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Wrong_Sink)
	f = base
	f.authorized = false
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Refuse)
	for phase in ([3]Phase{.Pending, .Issued, .Confirmed}) {
		f = base
		f.phase = phase
		testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Not_Uncertain)
	}
	f = base
	f.quarantined = true
	testing.expect_value(t, reconcile_decide(.Quarantine, f), Reconcile_Verdict.Not_Uncertain)
}

@(test)
reconcile_quarantines_mismatch_and_never_confirms :: proc(t: ^testing.T) {
	base := Reconcile_Facts{format = .Bound_V2, phase = .Uncertain, authorized = true, revision_ok = true, sink_ok = true, known = true, evidence = .Mismatch}
	testing.expect_value(t, reconcile_decide(.Quarantine, base), Reconcile_Verdict.Seal_Quarantine)
	f := base
	f.evidence, f.zero_effects = .Missing, false
	testing.expect_value(t, reconcile_decide(.Quarantine, f), Reconcile_Verdict.Seal_Quarantine)
	f.zero_effects = true
	testing.expect_value(t, reconcile_decide(.Quarantine, f), Reconcile_Verdict.Remain_Uncertain)
	f = base
	f.evidence = .Verified
	testing.expect_value(t, reconcile_decide(.Quarantine, f), Reconcile_Verdict.Remain_Uncertain)
	f = base
	f.cancelled = true
	testing.expect_value(t, reconcile_decide(.Quarantine, f), Reconcile_Verdict.Cancel)
}

@(test)
reconcile_checks_run_in_a_fixed_order_and_cancel_wins :: proc(t: ^testing.T) {
	// Every check fails at once. Authority is judged first so a refusal never
	// reveals format, revision or sink state.
	f := Reconcile_Facts{format = .Legacy_V1, phase = .Pending, quarantined = true}
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Refuse)
	f.authorized = true
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Unsupported)
	f.format = .Bound_V2
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Stale)
	f.revision_ok = true
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Wrong_Sink)
	f.sink_ok = true
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Not_Uncertain)
	f.phase, f.quarantined = .Uncertain, false
	// Cancellation beats a retry grant, even with perfect evidence.
	f.cancelled, f.known, f.evidence, f.zero_effects = true, true, .Missing, true
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Cancel)
	// Unknown evidence stays uncertain for both actions and never seals.
	f.cancelled, f.known, f.evidence = false, false, .Mismatch
	testing.expect_value(t, reconcile_decide(.Retry, f), Reconcile_Verdict.Remain_Uncertain)
	testing.expect_value(t, reconcile_decide(.Quarantine, f), Reconcile_Verdict.Remain_Uncertain)
}
