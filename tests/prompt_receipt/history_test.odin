#+build darwin
package prompt_receipt_consumer

import host "../../odin/runhost"
import rp "../../odin/runprogress"
import rs "../../odin/runstate"
import st "../../odin/runstore"
import "core:testing"

// Park, reopen, repair once, launch the reserved input and settle. Reopen at
// the end must reproduce the same selected history.
repair_history :: proc(t: ^testing.T, r: ^Run, rejection: rp.Rejection) {
	parked := host.prompt_host_view(r.h)
	testing.expect_value(t, parked.phase, rs.Prompt_Phase.Parked)
	testing.expect(t, parked.parent == r.parent && parked.successor == rs.Key{})
	starts := u32(rejection == .Provider_Refusal ? 1 : 0)
	testing.expect_value(t, parked.launches, starts)
	testing.expect_value(t, parked.charged, u64(0))

	if !reopen(t, r) {return}
	testing.expect(t, same_history(parked, host.prompt_host_view(r.h)))

	class, out := host.prompt_host_repair(r.h, repair_request(r))
	testing.expect_value(t, class, rp.Retry_Class.Fresh)
	if !committed(t, out) {return}
	retried := host.prompt_host_view(r.h)
	testing.expect_value(t, retried.phase, rs.Prompt_Phase.Retried)
	testing.expect_value(t, retried.revision, parked.revision + 1)
	testing.expect_value(t, retried.charged, u64(1))
	testing.expect_value(t, retried.effective_limit, u32(4))
	testing.expect_value(t, retried.scheduler_used, parked.scheduler_used)
	testing.expect(t, retried.successor.ticket == r.parent.ticket && retried.successor.attempt == r.parent.attempt + 1)
	testing.expect(t, retried.successor_frame_bytes < retried.parent_frame_bytes && retried.successor_frame_bytes <= LIMIT_B)
	testing.expect(t, retried.image == parked.image && retried.image_size == parked.image_size)
	testing.expect_value(t, retried.launches, starts)

	successor := retried.successor
	facts, measured := measure(t, rejection, "ok")
	if !measured {return}
	// Another input can never take the reserved launch.
	other, _ := measure(t, rejection, "no")
	refused := step(r, {op = .Dispatch, key = successor}, other)
	testing.expect_value(t, refused.deny, host.Prompt_Deny.Facts)
	testing.expect_value(t, host.prompt_host_view(r.h).revision, retried.revision)

	issued := step(r, {op = .Dispatch, key = successor}, facts)
	if !committed(t, issued) {return}
	testing.expect_value(t, host.prompt_host_view(r.h).charged, u64(1))
	if !committed(t, step(r, {op = .Progress, key = successor})) {return}
	testing.expect_value(t, host.prompt_host_view(r.h).launches, starts + 1)
	if !committed(t, step(r, {op = .Complete, key = successor, outcome = .Success}, {}, "answer")) {return}
	done := host.prompt_host_view(r.h)
	testing.expect_value(t, done.terminal, rs.Cause.Succeeded)

	if !reopen(t, r) {return}
	testing.expect(t, same_history(done, host.prompt_host_view(r.h)))
}

@(test)
test_refusal_history_repairs_once_and_reopens :: proc(t: ^testing.T) {
	r: Run
	defer close_run(&r)
	if !start_run(t, &r) || !parked_refusal(t, &r) {return}
	testing.expect_value(t, host.prompt_host_view(r.h).rejection, st.Prompt_Rejection.Provider_Refusal)
	repair_history(t, &r, .Provider_Refusal)
}

@(test)
test_overflow_history_repairs_once_and_reopens :: proc(t: ^testing.T) {
	r: Run
	defer close_run(&r)
	if !start_run(t, &r) || !parked_overflow(t, &r) {return}
	testing.expect_value(t, host.prompt_host_view(r.h).rejection, st.Prompt_Rejection.Local_Overflow)
	repair_history(t, &r, .Local_Overflow)
}

@(test)
test_repeats_and_denials_leave_the_history_alone :: proc(t: ^testing.T) {
	r: Run
	defer close_run(&r)
	if !start_run(t, &r) || !parked_refusal(t, &r) {return}
	before := host.prompt_host_view(r.h)

	Denial :: struct {request: host.Prompt_Repair, deny: host.Prompt_Deny, why: rp.Repair_Deny}
	long: [OVERSIZE_PARENT]u8
	base := repair_request(&r)
	no_consent, revoked, grant, boot, renewal, larger, empty := base, base, base, base, base, base, base
	no_consent.consent = false
	revoked.revoked = true
	grant.grant.model = "n"
	boot.boot[1] = 9
	renewal.renewal = 5
	larger.text = filled(long[:], FITTING_PARENT + 1, 'q')
	empty.text = " "
	cases := [?]Denial{
		{no_consent, .Repair, .No_Consent},
		{revoked, .Repair, .Revoked},
		{grant, .Authority, .None},
		{boot, .Facts, .None},
		{renewal, .Repair, .Unused_Renewal},
		{larger, .Repair, .Not_Smaller},
		{empty, .Facts, .None},
	}
	for c in cases {
		_, out := host.prompt_host_repair(r.h, c.request)
		testing.expect_value(t, out.deny, c.deny)
		testing.expect_value(t, out.repair, c.why)
		testing.expect(t, same_history(before, host.prompt_host_view(r.h)))
	}
	stale := base
	stale.head -= 1
	_, out := host.prompt_host_repair(r.h, stale)
	testing.expect_value(t, out.reason, st.Reason.Stale)
	testing.expect(t, same_history(before, host.prompt_host_view(r.h)))

	accepted := repair_request(&r)
	_, first := host.prompt_host_repair(r.h, accepted)
	if !committed(t, first) {return}
	after := host.prompt_host_view(r.h)

	// The repeat is classified before the stale head and writes nothing.
	conflict, consumed := accepted, accepted
	conflict.text = "no"
	consumed.id = 2
	wants := [?]rp.Retry_Class{.Duplicate, .Conflict, .Consumed}
	for request, i in ([3]host.Prompt_Repair{accepted, conflict, consumed}) {
		class, _ := host.prompt_host_repair(r.h, request)
		testing.expect_value(t, class, wants[i])
		testing.expect(t, same_history(after, host.prompt_host_view(r.h)))
	}
	if !reopen(t, &r) {return}
	class, _ := host.prompt_host_repair(r.h, accepted)
	testing.expect_value(t, class, rp.Retry_Class.Duplicate)
	testing.expect(t, same_history(after, host.prompt_host_view(r.h)))
}

@(test)
test_depleted_step_limit_needs_one_bounded_renewal :: proc(t: ^testing.T) {
	r: Run
	defer close_run(&r)
	// The seed and the agent ticket use both steps.
	if !start_run(t, &r, 2, 3) || !parked_refusal(t, &r) {return}
	before := host.prompt_host_view(r.h)
	Bound :: struct {renewal: u32, why: rp.Repair_Deny}
	for c in ([3]Bound{{0, .Step_Limit}, {2, .Bad_Renewal}, {4, .Bad_Renewal}}) {
		request := repair_request(&r)
		request.renewal = c.renewal
		_, out := host.prompt_host_repair(r.h, request)
		testing.expect_value(t, out.repair, c.why)
		testing.expect(t, same_history(before, host.prompt_host_view(r.h)))
	}
	request := repair_request(&r)
	request.renewal = 3
	_, out := host.prompt_host_repair(r.h, request)
	if !committed(t, out) {return}
	view := host.prompt_host_view(r.h)
	testing.expect_value(t, view.effective_limit, u32(3))
	testing.expect_value(t, view.scheduler_used, u32(2))
	testing.expect_value(t, view.charged, u64(1))
	facts, measured := measure(t, .Provider_Refusal, "ok")
	if !measured {return}
	if !committed(t, step(&r, {op = .Dispatch, key = view.successor}, facts)) {return}
}

@(test)
test_reopen_never_issues_and_cancel_closes :: proc(t: ^testing.T) {
	// A committed reservation stays spent and blocked after a reopen.
	r: Run
	defer close_run(&r)
	if !start_run(t, &r) || !parked_refusal(t, &r) {return}
	_, out := host.prompt_host_repair(r.h, repair_request(&r))
	if !committed(t, out) || !reopen(t, &r) {return}
	view := host.prompt_host_view(r.h)
	testing.expect(t, view.blocked)
	facts, measured := measure(t, .Provider_Refusal, "ok")
	if !measured {return}
	blocked := step(&r, {op = .Dispatch, key = view.successor}, facts)
	testing.expect_value(t, blocked.reason, st.Reason.Invalid)
	testing.expect(t, same_history(view, host.prompt_host_view(r.h)))
	if !committed(t, step(&r, {op = .Stop, reason = .Cancel}, {}, "", true)) {return}
	testing.expect_value(t, host.prompt_host_view(r.h).terminal, rs.Cause.Cancelled)
	if !reopen(t, &r) {return}
	testing.expect_value(t, host.prompt_host_view(r.h).terminal, rs.Cause.Cancelled)
}

@(test)
test_refusal_needs_complete_teardown_facts :: proc(t: ^testing.T) {
	r: Run
	defer close_run(&r)
	text: [FITTING_PARENT]u8
	if !start_run(t, &r) || !dispatched(t, &r, filled(text[:], FITTING_PARENT, 'p')) {return}
	if !committed(t, step(&r, {op = .Progress, key = r.parent})) {return}
	before := host.prompt_host_view(r.h)
	partial: [7]st.Prompt_Observed
	for &f in partial {f = refusal_facts()}
	partial[0].stop_refused = false
	partial[1].terminal_evidence = false
	partial[2].exited = false
	partial[3].joined = false
	partial[4].retired = false
	partial[5].cleanup_done = false
	partial[6].effects = st.PROMPT_EFFECTS_UNKNOWN
	for f in partial {
		out := step(&r, {op = .Prompt_Reject, key = r.parent}, f)
		testing.expect_value(t, out.deny, host.Prompt_Deny.Facts)
		testing.expect(t, same_history(before, host.prompt_host_view(r.h)))
	}
	committed(t, step(&r, {op = .Prompt_Reject, key = r.parent}, refusal_facts()))
}
