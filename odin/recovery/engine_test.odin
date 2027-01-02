#+test
package recovery

import "core:testing"
import fr "../flowrun"
import rs "../runstate"

@(test)
test_policy_resolution :: proc(t: ^testing.T) {
	p, st := resolve_policy({})
	testing.expect_value(t, st, Policy_Status.Ok)
	testing.expect_value(t, p.check_ms, u64(30_000))
	testing.expect_value(t, p.stall_ms, u64(180_000))
	testing.expect_value(t, p.grace_ms, u64(90_000))
	testing.expect_value(t, p.strategy, Strategy.Nudge)
	testing.expect_value(t, p.max_nudges, u32(2))
	testing.expect_value(t, p.max_replacements, u32(2))
	testing.expect(t, p.enabled && policy_valid(p))

	// Request beats step, node and workflow per field.
	layers: [4]Layer
	layers[0].stall_s = Field{true, 60}
	layers[1].stall_s = Field{true, 70}
	layers[3].stall_s = Field{true, 80}
	layers[2].strategy_set, layers[2].strategy = true, .Rerun
	layers[3].max_nudges = Field{true, 0}
	p, st = resolve_policy(layers)
	testing.expect_value(t, st, Policy_Status.Ok)
	testing.expect_value(t, p.stall_ms, u64(60_000))
	testing.expect_value(t, p.strategy, Strategy.Rerun)
	testing.expect_value(t, p.max_nudges, u32(0))

	layers = {}
	layers[1].monitoring = .Disabled
	p, st = resolve_policy(layers)
	testing.expect(t, st == .Ok && !p.enabled && p.stall_ms == 0 && policy_valid(p))

	bad: [4]Layer
	bad[0].stall_s = Field{true, 0}
	_, st = resolve_policy(bad)
	testing.expect_value(t, st, Policy_Status.Zero_Interval)
	bad = {}
	bad[0].check_s = Field{true, 200}
	_, st = resolve_policy(bad)
	testing.expect_value(t, st, Policy_Status.Check_After_Stall)
	bad = {}
	bad[0].max_replacements = Field{true, 33}
	_, st = resolve_policy(bad)
	testing.expect_value(t, st, Policy_Status.Cap_Too_Large)
	bad = {}
	bad[0].stall_s = Field{true, max(u64)}
	bad[0].check_s = Field{true, 1}
	_, st = resolve_policy(bad)
	testing.expect_value(t, st, Policy_Status.Overflow)
	bad = {}
	bad[0].stall_s = Field{true, 86_400}
	_, st = resolve_policy(bad)
	testing.expect_value(t, st, Policy_Status.Overflow)
	bad = {}
	bad[0].final_limit = Field{true, 0}
	_, st = resolve_policy(bad)
	testing.expect_value(t, st, Policy_Status.Bad_Limit)
}

@(test)
test_success_and_frozen :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	testing.expect_value(t, rig_beat(r, key).status, Status.Applied)
	res := rig_done(r, key, .Success)
	testing.expect_value(t, res.status, Status.Applied)
	testing.expect_value(t, res.cause, Cause.Succeeded)
	testing.expect(t, res.park)
	sum := inspect(r.e)
	testing.expect_value(t, sum.totals.launches, u32(1))
	testing.expect_value(t, sum.allowance_used, u32(0))
	testing.expect_value(t, rig_tick(r).status, Status.Idle)
	next := rig_reserve(r)
	testing.expect_value(t, rig_claim(r, next, 2, 10).status, Status.Frozen)
	testing.expect(t, validate(r.e))
}

@(test)
test_heartbeat_is_not_progress :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	r.now = RIG_START + 9_000
	testing.expect_value(t, rig_beat(r, key).status, Status.Applied)
	res := rig_tick(r)
	testing.expect_value(t, res.status, Status.Idle)
	testing.expect(t, !res.park && res.delay_ms >= 1 && res.delay_ms <= 2_000)
	r.now = RIG_START + 10_000
	testing.expect_value(t, rig_beat(r, key).status, Status.Applied)
	res = rig_tick(r)
	testing.expect_value(t, res.status, Status.Applied)
	testing.expect_value(t, res.effect.kind, Effect_Kind.Send_Nudge)
	testing.expect_value(t, res.effect.ordinal, u32(1))
	// Heartbeats never refund or replenish anything.
	testing.expect_value(t, inspect(r.e).allowance_used, u32(0))
	testing.expect_value(t, r.e.attempts[0].nudges, u32(1))
}

@(test)
test_nudge_grace_and_progress :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	r.now = RIG_START + 10_000
	res := rig_tick(r)
	testing.expect_value(t, res.effect.kind, Effect_Kind.Send_Nudge)
	// One outstanding nudge only; the second tick has nothing to do.
	testing.expect_value(t, rig_tick(r).status, Status.Idle)
	testing.expect_value(t, rig_nudge(r, key, 1, .Delivered).status, Status.Applied)
	// Genuine new work cancels grace; it never refunds the charge.
	r.now += 2_000
	testing.expect_value(t, rig_work(r, key).status, Status.Applied)
	testing.expect_value(t, r.e.nudges[0][0].state, Nudge_State.Answered)
	r.now += 4_000
	testing.expect_value(t, rig_tick(r).status, Status.Idle)
	// A superseded callback is ignored.
	testing.expect_value(t, rig_nudge(r, key, 1, .Failed).status, Status.Superseded)
	r.now += 6_000
	res = rig_tick(r)
	testing.expect_value(t, res.effect.kind, Effect_Kind.Send_Nudge)
	testing.expect_value(t, res.effect.ordinal, u32(2))
	testing.expect_value(t, r.e.attempts[0].nudges, u32(2))
}

@(test)
test_grace_expiry_replaces_with_handover :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	r.now = RIG_START + 10_000
	testing.expect_value(t, rig_tick(r).effect.kind, Effect_Kind.Send_Nudge)
	testing.expect_value(t, rig_nudge(r, key, 1, .Delivered).status, Status.Applied)
	r.now += 4_999
	testing.expect_value(t, rig_tick(r).status, Status.Idle)
	r.now += 1 // equality with the grace bound reevaluates
	res := rig_tick(r)
	testing.expect_value(t, res.effect.kind, Effect_Kind.Stop_Attempt)
	testing.expect_value(t, res.effect.reason, Stop_Reason.Stall)
	// A late result from the fenced attempt cannot succeed.
	late := rig_done(r, key, .Success)
	testing.expect_value(t, late.status, Status.Late)
	testing.expect_value(t, r.e.cause, Cause.None)
	// No replacement before the teardown is confirmed.
	fresh := rig_reserve(r)
	testing.expect_value(t, rig_claim(r, fresh, 2, 50).status, Status.Denied)
	testing.expect_value(t, rig_fence(r, key).status, Status.Applied)
	testing.expect_value(t, r.e.next, Next.Handover)
	testing.expect_value(t, r.e.attempts[0].late_results, u32(1))
	res = rig_claim(r, fresh, 2, 50)
	testing.expect_value(t, res.status, Status.Applied)
	testing.expect_value(t, res.effect.kind, Effect_Kind.Launch)
	testing.expect_value(t, res.effect.mode, Mode.Handover)
	testing.expect_value(t, inspect(r.e).allowance_used, u32(1))
	testing.expect(t, validate(r.e))
}

@(test)
test_claimed_grace_expiry_latches_uncertain :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	r.now = RIG_START + 10_000
	testing.expect_value(t, rig_tick(r).effect.kind, Effect_Kind.Send_Nudge)
	// The claim was never reported delivered, so silence is not safety.
	r.now += 4_999
	idle := rig_tick(r)
	testing.expect_value(t, idle.status, Status.Idle)
	testing.expect(t, !idle.committed)
	testing.expect_value(t, r.e.nudges[0][0].state, Nudge_State.Claimed)
	r.now += 1
	res := rig_tick(r)
	testing.expect_value(t, res.status, Status.Latched)
	testing.expect_value(t, res.reason, Reason.Uncertain)
	testing.expect_value(t, res.effect.kind, Effect_Kind.Stop_Attempt)
	testing.expect_value(t, res.effect.reason, Stop_Reason.Uncertain)
	testing.expect_value(t, r.e.cause, Cause.Uncertain)
	// An uncertain claim never escalates to a replacement handover.
	testing.expect(t, r.e.next != Next.Handover)
	// The late callback of the fenced attempt cannot change the claim.
	testing.expect_value(t, rig_nudge(r, key, 1, .Delivered).status, Status.Superseded)
	testing.expect_value(t, r.e.nudges[0][0].state, Nudge_State.Claimed)
	testing.expect(t, validate(r.e))
}

stall_cycle :: proc(t: ^testing.T, r: ^Rig, key: rs.Key) {
	r.now += 10_000
	res := rig_tick(r)
	testing.expect_value(t, res.effect.kind, Effect_Kind.Stop_Attempt)
	testing.expect_value(t, rig_fence(r, key).status, Status.Applied)
}

@(test)
test_shared_allowance_exhausts :: proc(t: ^testing.T) {
	layers: [4]Layer
	layers[0].strategy_set, layers[0].strategy = true, .Rerun
	r := rig_new(layers)
	defer rig_free(r)
	key := rig_running(r)
	for i in 0 ..< 2 {
		stall_cycle(t, r, key)
		testing.expect_value(t, r.e.next, Next.Rerun)
		key = rig_reserve(r)
		res := rig_claim(r, key, u64(i + 2), 100)
		testing.expect_value(t, res.effect.mode, Mode.Rerun)
		testing.expect_value(t, rig_start(r, key).status, Status.Applied)
	}
	testing.expect_value(t, inspect(r.e).allowance_left, u32(0))
	// Progress and heartbeats do not replenish. The third stall is final.
	testing.expect_value(t, rig_work(r, key).status, Status.Applied)
	testing.expect_value(t, rig_beat(r, key).status, Status.Applied)
	stall_cycle(t, r, key)
	testing.expect_value(t, r.e.cause, Cause.Stalled)
	testing.expect_value(t, r.e.next, Next.None)
	testing.expect_value(t, inspect(r.e).totals.launches, u32(3))
	testing.expect(t, validate(r.e))
}

@(test)
test_rerun_selection :: proc(t: ^testing.T) {
	// No existing eligible session: rerun, never a nudge.
	r := rig_new()
	key := rig_running(r)
	r.session = Session{.Absent, 0}
	r.now += 10_000
	testing.expect_value(t, rig_tick(r).effect.kind, Effect_Kind.Stop_Attempt)
	testing.expect_value(t, r.e.attempts[0].plan, Next.Rerun)
	testing.expect_value(t, rig_fence(r, key).status, Status.Applied)
	rig_free(r)

	// Zero nudge cap: rerun.
	layers: [4]Layer
	layers[0].max_nudges = Field{true, 0}
	r = rig_new(layers)
	key = rig_running(r)
	r.now += 10_000
	testing.expect_value(t, rig_tick(r).effect.kind, Effect_Kind.Stop_Attempt)
	testing.expect_value(t, r.e.attempts[0].plan, Next.Rerun)
	rig_free(r)

	// Definite delivery failure without progress: rerun.
	r = rig_new()
	key = rig_running(r)
	r.now += 10_000
	testing.expect_value(t, rig_tick(r).effect.kind, Effect_Kind.Send_Nudge)
	testing.expect_value(t, rig_nudge(r, key, 1, .Failed).status, Status.Applied)
	testing.expect_value(t, rig_tick(r).effect.kind, Effect_Kind.Stop_Attempt)
	testing.expect_value(t, r.e.attempts[0].plan, Next.Rerun)
	rig_free(r)

	// Progress since the claim defeats a known failure.
	r = rig_new()
	key = rig_running(r)
	r.now += 10_000
	testing.expect_value(t, rig_tick(r).effect.kind, Effect_Kind.Send_Nudge)
	testing.expect_value(t, rig_nudge(r, key, 1, .Failed).status, Status.Applied)
	testing.expect_value(t, rig_work(r, key).status, Status.Applied)
	testing.expect_value(t, rig_tick(r).status, Status.Idle)
	rig_free(r)

	// Disabled monitoring never acts.
	layers = {}
	layers[0].monitoring = .Disabled
	r = rig_new(layers)
	key = rig_running(r)
	r.now += 500_000
	testing.expect_value(t, rig_tick(r).reason, Reason.Monitoring_Off)
	rig_free(r)
}

@(test)
test_unknown_effects_fail_closed :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	r.now += 10_000
	testing.expect_value(t, rig_tick(r).effect.kind, Effect_Kind.Send_Nudge)
	res := rig_nudge(r, key, 1, .Unknown)
	testing.expect_value(t, res.status, Status.Latched)
	testing.expect_value(t, res.cause, Cause.Uncertain)
	testing.expect_value(t, res.effect.kind, Effect_Kind.Stop_Attempt)
	// A late success after the fence cannot rescue the invocation.
	testing.expect_value(t, rig_done(r, key, .Success).status, Status.Late)
	testing.expect_value(t, rig_fence(r, key).status, Status.Applied)
	testing.expect_value(t, r.e.cause, Cause.Uncertain)
	testing.expect_value(t, r.e.next, Next.None)
	fresh := rig_reserve(r)
	testing.expect_value(t, rig_claim(r, fresh, 2, 10).status, Status.Frozen)
	// Accounting stays possible.
	testing.expect_value(t, rig_usage(r, key, true, 0).status, Status.Applied)
}

@(test)
test_unverified_teardown_ends_recovery :: proc(t: ^testing.T) {
	layers: [4]Layer
	layers[0].strategy_set, layers[0].strategy = true, .Rerun
	r := rig_new(layers)
	defer rig_free(r)
	key := rig_running(r)
	r.now += 10_000
	testing.expect_value(t, rig_tick(r).effect.kind, Effect_Kind.Stop_Attempt)
	res := rig_fence(r, key, false)
	testing.expect_value(t, res.status, Status.Denied)
	testing.expect_value(t, r.e.cause, Cause.Uncertain)
	testing.expect_value(t, r.e.next, Next.None)
	// Allowance remains but replacement is closed.
	testing.expect_value(t, inspect(r.e).allowance_left, u32(2))
	fresh := rig_reserve(r)
	testing.expect_value(t, rig_claim(r, fresh, 2, 10).status, Status.Frozen)
}

@(test)
test_cancellation_deadline_and_clock :: proc(t: ^testing.T) {
	r := rig_new(deadline_ms = 5_000)
	key := rig_running(r)
	// Cancellation beats a simultaneous deadline.
	r.now = RIG_START + 5_000
	res := rig_apply(r, Request{id = rig_id(r), op = .Heartbeat, key = key, seq = 2}, cancel = true)
	testing.expect_value(t, res.status, Status.Latched)
	testing.expect_value(t, res.cause, Cause.Cancelled)
	testing.expect_value(t, res.effect.reason, Stop_Reason.Cancelled)
	rig_free(r)

	// One millisecond before equality still runs; equality times out.
	r = rig_new(deadline_ms = 5_000)
	key = rig_running(r)
	r.now = RIG_START + 4_999
	testing.expect_value(t, rig_beat(r, key).status, Status.Applied)
	r.now = RIG_START + 5_000
	res = rig_beat(r, key)
	testing.expect_value(t, res.status, Status.Latched)
	testing.expect_value(t, res.cause, Cause.Timeout)
	testing.expect_value(t, res.reason, Reason.Deadline)
	// A completion at the same instant is late and cannot succeed.
	testing.expect_value(t, rig_done(r, key, .Success).status, Status.Late)
	testing.expect_value(t, r.e.cause, Cause.Timeout)
	rig_free(r)

	// Equal samples are fine; a regression closes execution.
	r = rig_new()
	key = rig_running(r)
	r.now = RIG_START + 3_000
	testing.expect_value(t, rig_beat(r, key).status, Status.Applied)
	testing.expect_value(t, rig_beat(r, key).status, Status.Applied)
	r.now = RIG_START + 2_000
	res = rig_beat(r, key)
	testing.expect_value(t, res.status, Status.Latched)
	testing.expect_value(t, res.reason, Reason.Clock)
	testing.expect_value(t, r.e.last_ms, u64(RIG_START + 3_000))
	rig_free(r)
}

@(test)
test_local_preflight_overflow_then_smaller_retry :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	limit := r.e.policy.final_limit
	key := r.e.first
	// Empty assembly is rejected separately and records nothing.
	res := rig_claim(r, key, 1, 0)
	testing.expect_value(t, res.status, Status.Invalid)
	testing.expect_value(t, res.reason, Reason.Empty_Assembly)
	testing.expect_value(t, r.e.receipt_n, u32(0))
	// Over the final limit: zero launches, no charge, no automatic retry.
	req := Request{id = rig_id(r), op = .Claim, key = key, input_rev = 1, final_bytes = limit + 1}
	req.auth = rig_auth(r, req.id, key, 1)
	res = rig_apply(r, req)
	testing.expect_value(t, res.status, Status.Applied)
	testing.expect_value(t, res.reason, Reason.Local_Overflow)
	testing.expect_value(t, res.effect.kind, Effect_Kind.None)
	sum := inspect(r.e)
	testing.expect_value(t, sum.totals.launches, u32(0))
	testing.expect_value(t, sum.totals.local_overflows, u32(1))
	testing.expect_value(t, sum.next, Next.Explicit)
	testing.expect_value(t, rig_tick(r).status, Status.Idle)
	// A stable duplicate returns the original receipt and adds nothing.
	revision := r.e.revision
	dup := rig_apply(r, req)
	testing.expect_value(t, dup.status, Status.Duplicate)
	testing.expect_value(t, dup.original, Status.Applied)
	testing.expect_value(t, r.e.revision, revision)
	changed := req
	changed.input_rev = 99
	testing.expect_value(t, rig_apply(r, changed).status, Status.Conflict)

	// An unchanged or not smaller input is not retried.
	fresh := rig_reserve(r)
	testing.expect_value(t, rig_claim(r, fresh, 1, limit - 1, .Retry).reason, Reason.Same_Input)
	testing.expect_value(t, rig_claim(r, fresh, 2, limit + 1, .Retry).reason, Reason.Not_Smaller)
	testing.expect_value(t, r.e.allowance_used, u32(0))
	// A smaller authorized input proceeds and keeps the old outcome visible.
	res = rig_claim(r, fresh, 2, limit, .Retry)
	testing.expect_value(t, res.status, Status.Applied)
	testing.expect_value(t, res.effect.mode, Mode.Explicit)
	testing.expect_value(t, res.effect.final_bytes, limit)
	testing.expect_value(t, rig_start(r, fresh).status, Status.Applied)
	sum = inspect(r.e)
	testing.expect_value(t, sum.totals.launches, u32(1))
	testing.expect_value(t, sum.allowance_used, u32(1))
	testing.expect_value(t, r.e.attempts[0].result, Result_Kind.Local_Overflow)
	// A new id for the same retry cannot start another attempt.
	testing.expect_value(t, rig_claim(r, fresh, 2, limit, .Retry).status, Status.Denied)
	testing.expect_value(t, inspect(r.e).totals.launches, u32(1))
}

@(test)
test_provider_overflow_counts_launches :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	res := rig_done(r, key, .Refused)
	testing.expect_value(t, res.status, Status.Applied)
	testing.expect_value(t, res.reason, Reason.Provider_Overflow)
	sum := inspect(r.e)
	testing.expect_value(t, sum.totals.launches, u32(1))
	testing.expect_value(t, sum.totals.provider_overflows, u32(1))
	testing.expect_value(t, sum.next, Next.Explicit)
	fresh := rig_reserve(r)
	testing.expect_value(t, rig_claim(r, fresh, 1, 50, .Retry).reason, Reason.Same_Input)
	testing.expect_value(t, rig_claim(r, fresh, 2, 100, .Retry).reason, Reason.Not_Smaller)
	testing.expect_value(t, rig_claim(r, fresh, 2, 50, .Retry).status, Status.Applied)
	testing.expect_value(t, rig_start(r, fresh).status, Status.Applied)
	sum = inspect(r.e)
	testing.expect_value(t, sum.totals.launches, u32(2))
	testing.expect_value(t, sum.totals.provider_overflows, u32(1))
	testing.expect_value(t, r.e.attempts[0].result, Result_Kind.Provider_Overflow)
}

@(test)
test_usage_pending_zero_and_reverse :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	// Launched but nothing reported is pending, not zero.
	sum := inspect(r.e)
	testing.expect_value(t, sum.totals.pending_n, u32(1))
	testing.expect_value(t, sum.totals.zero_n, u32(0))
	// Usage may arrive before the terminal event.
	testing.expect_value(t, rig_usage(r, key, true, 0).status, Status.Applied)
	testing.expect_value(t, rig_done(r, key, .Failed).status, Status.Applied)
	// Duplicates add nothing; conflicts are refused.
	revision := r.e.revision
	testing.expect_value(t, rig_usage(r, key, true, 0).status, Status.Idle)
	testing.expect_value(t, rig_usage(r, key, true, 5).status, Status.Conflict)
	testing.expect_value(t, rig_usage(r, key, false, 0).status, Status.Conflict)
	testing.expect_value(t, r.e.revision, revision)
	sum = inspect(r.e)
	testing.expect_value(t, sum.totals.pending_n, u32(0))
	testing.expect_value(t, sum.totals.zero_n, u32(1))
	testing.expect_value(t, sum.totals.units, u64(0))
	// Second attempt: unreported cost differs from reported zero.
	fresh := rig_reserve(r)
	testing.expect_value(t, rig_claim(r, fresh, 2, 40, .Retry).status, Status.Applied)
	testing.expect_value(t, rig_usage(r, fresh, true, 1).status, Status.Stale_Key)
	testing.expect_value(t, rig_start(r, fresh).status, Status.Applied)
	testing.expect_value(t, rig_usage(r, fresh, false, 0).status, Status.Applied)
	sum = inspect(r.e)
	testing.expect_value(t, sum.totals.unreported_n, u32(1))
	testing.expect_value(t, sum.totals.zero_n, u32(1))
	testing.expect_value(t, sum.totals.reported_n, u32(1))
	testing.expect_value(t, sum.totals.launches, u32(2))
}

@(test)
test_authorization_is_scoped_evidence :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	snapshot := new(Engine)
	defer free(snapshot)
	snapshot^ = r.e^
	key := r.e.first
	id := rig_id(r)
	base := Request{id = id, op = .Claim, key = key, input_rev = 1, final_bytes = 10}
	base.auth = rig_auth(r, id, key, 1)

	mutate :: proc(base: Request, f: proc(a: ^Auth)) -> Request {
		out := base
		f(&out.auth)
		return out
	}
	cases := [?]Request{
		mutate(base, proc(a: ^Auth) {a.request += 1}),
		mutate(base, proc(a: ^Auth) {a.input_rev += 1}),
		mutate(base, proc(a: ^Auth) {a.route += 1}),
		mutate(base, proc(a: ^Auth) {a.revision += 1}),
		mutate(base, proc(a: ^Auth) {a.grant_ref = 0}),
		mutate(base, proc(a: ^Auth) {a.charge_ref = a.grant_ref}),
		mutate(base, proc(a: ^Auth) {a.units = 0}),
		mutate(base, proc(a: ^Auth) {a.key.attempt += 1}),
	}
	for c in cases {
		res := rig_apply(r, c)
		testing.expect_value(t, res.status, Status.Denied)
		testing.expect_value(t, res.effect.kind, Effect_Kind.None)
		testing.expect_value(t, r.e.revision, snapshot.revision)
		testing.expect_value(t, r.e.receipt_n, snapshot.receipt_n)
		testing.expect_value(t, r.e.attempt_n, snapshot.attempt_n)
	}
	testing.expect_value(t, rig_apply(r, base).status, Status.Applied)
	// A grant or charge reference can never be spent twice.
	testing.expect_value(t, rig_start(r, key).status, Status.Applied)
	testing.expect_value(t, rig_done(r, key, .Failed).status, Status.Applied)
	fresh := rig_reserve(r)
	id = rig_id(r)
	retry := Request{id = id, op = .Retry, key = fresh, parent = key, input_rev = 2, final_bytes = 10}
	retry.auth = rig_auth(r, id, fresh, 2)
	retry.auth.grant_ref = base.auth.grant_ref
	res := rig_apply(r, retry)
	testing.expect_value(t, res.status, Status.Denied)
	testing.expect_value(t, res.reason, Reason.Auth_Reused)
}

@(test)
test_step_limit_requires_authorized_increase :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	r.sched.cause = .Step_Limit
	key := r.e.first
	res := rig_claim(r, key, 1, 10)
	testing.expect_value(t, res.status, Status.Denied)
	testing.expect_value(t, res.reason, Reason.Step_Limit)
	id := rig_id(r)
	req := Request{id = id, op = .Claim, key = key, input_rev = 1, final_bytes = 10}
	req.auth = rig_auth(r, id, key, 1)
	req.auth.limit = 201
	testing.expect_value(t, rig_apply(r, req).status, Status.Applied)
}

@(test)
test_stale_scope_and_duplicate_precedence :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := r.e.first
	id := rig_id(r)
	req := Request{id = id, op = .Claim, key = key, input_rev = 1, final_bytes = 10}
	req.auth = rig_auth(r, id, key, 1)
	v := rig_view(r)
	wrong := v
	wrong.identity.run_id = 8
	res := prepare(r.e, r.s, r.e.revision, &wrong, rs.Sample{now_ms = r.now}, req)
	testing.expect_value(t, res.status, Status.Stale_Identity)
	res = prepare(r.e, r.s, r.e.revision + 1, &v, rs.Sample{now_ms = r.now}, req)
	testing.expect_value(t, res.status, Status.Stale_Revision)
	stray := req
	stray.outcome = .Success
	res = prepare(r.e, r.s, r.e.revision, &v, rs.Sample{now_ms = r.now}, stray)
	testing.expect_value(t, res.status, Status.Invalid)
	testing.expect_value(t, rig_apply(r, req).status, Status.Applied)
	// Historical lookup precedes the revision check and is information only.
	res = prepare(r.e, r.s, 1, &v, rs.Sample{now_ms = r.now}, req)
	testing.expect_value(t, res.status, Status.Duplicate)
	testing.expect_value(t, res.prior_effect.kind, Effect_Kind.Launch)
	testing.expect_value(t, res.effect.kind, Effect_Kind.None)
	testing.expect(t, !res.committed)
	// A head older than the one already bound is stale.
	old := rig_view(r)
	old.head_revision = r.e.head - 1
	res = prepare(r.e, r.s, r.e.revision, &old, rs.Sample{now_ms = r.now}, Request{id = rig_id(r), op = .Tick})
	testing.expect_value(t, res.status, Status.Stale_Revision)
}

@(test)
test_wrong_key_is_not_authenticated :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	last := r.e.attempts[0].last_seq
	other := key
	other.attempt += 5
	res := rig_apply(r, Request{id = rig_id(r), op = .Heartbeat, key = other, seq = last + 1})
	testing.expect_value(t, res.status, Status.Stale_Key)
	forged := key
	forged.ticket.serial += 1
	res = rig_apply(r, Request{id = rig_id(r), op = .Heartbeat, key = forged, seq = last + 1})
	testing.expect_value(t, res.status, Status.Stale_Key)
	// Gaps and replays are rejected.
	res = rig_apply(r, Request{id = rig_id(r), op = .Heartbeat, key = key, seq = last + 2})
	testing.expect_value(t, res.status, Status.Bad_Sequence)
	res = rig_apply(r, Request{id = rig_id(r), op = .Heartbeat, key = key, seq = last})
	testing.expect_value(t, res.status, Status.Bad_Sequence)
	// The scheduler entry must agree with the committed phase.
	r.active[0].phase = .Reserved
	res = rig_apply(r, Request{id = rig_id(r), op = .Heartbeat, key = key, seq = last + 1})
	testing.expect_value(t, res.status, Status.Stale_Key)
	r.active[0].phase = .Dispatched
	r.sched.live_n = 0
	res = rig_apply(r, Request{id = rig_id(r), op = .Heartbeat, key = key, seq = last + 1})
	testing.expect_value(t, res.status, Status.Stale_Key)
}

@(test)
test_request_capacity_keeps_settlement :: proc(t: ^testing.T) {
	layers: [4]Layer
	layers[0].max_nudges = Field{true, 32}
	r := rig_new(layers)
	defer rig_free(r)
	key := rig_running(r)
	refused := false
	for i in 0 ..< 40 {
		r.now += 10_000
		res := rig_tick(r)
		if res.status == .Capacity {
			testing.expect_value(t, res.reason, Reason.Request_Capacity)
			testing.expect(t, !res.committed)
			refused = true
			break
		}
		testing.expect_value(t, res.effect.kind, Effect_Kind.Send_Nudge)
		testing.expect_value(t, rig_nudge(r, key, u32(i + 1), .Delivered).status, Status.Applied)
		testing.expect_value(t, rig_work(r, key).status, Status.Applied)
	}
	testing.expect(t, refused)
	testing.expect(t, r.e.receipt_n < MAX_REQUESTS)
	// Settlement remains possible.
	testing.expect_value(t, rig_done(r, key, .Success).status, Status.Applied)
	testing.expect(t, validate(r.e))
}

@(test)
test_attempt_capacity :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	limit := r.e.policy.final_limit
	key := r.e.first
	res := rig_claim(r, key, 1, limit + 100)
	testing.expect_value(t, res.reason, Reason.Local_Overflow)
	for i in 1 ..< MAX_ATTEMPTS {
		key = rig_reserve(r)
		res = rig_claim(r, key, u64(i + 1), limit + 100 - u64(i), .Retry)
		testing.expect_value(t, res.reason, Reason.Local_Overflow)
	}
	testing.expect_value(t, r.e.attempt_n, u32(MAX_ATTEMPTS))
	key = rig_reserve(r)
	res = rig_claim(r, key, 999, 10, .Retry)
	testing.expect_value(t, res.status, Status.Capacity)
	testing.expect_value(t, res.reason, Reason.Attempt_Capacity)
	testing.expect_value(t, inspect(r.e).totals.launches, u32(0))
	testing.expect(t, validate(r.e))
}

@(test)
test_review_gate_semantics :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	testing.expect_value(t, rig_done(r, key, .Refused).status, Status.Applied)
	r.use_gate = true
	r.prior_gate = fr.Review_Gate{bound = true}
	r.prior_sched = fr.Sched{admitted = true, run_id = 7, limit = 200, phase = .Terminal, cause = .Failed}
	fresh := rig_reserve(r)
	res := rig_claim(r, fresh, 2, 50, .Retry)
	testing.expect_value(t, res.status, Status.Denied)
	testing.expect_value(t, res.reason, Reason.Gate)
	// A joined failure makes the stop eligible.
	r.prior_gate.retry_eligible = true
	testing.expect_value(t, rig_claim(r, fresh, 2, 50, .Retry).status, Status.Applied)

	g := fr.Review_Gate{bound = true, steps = {0, 1, 2, 3}, pending = .Repair, revision = 3, verified = true, approved = true}
	ng, ok := restart_gate(&g)
	testing.expect(t, ok)
	testing.expect(t, !ng.verified && !ng.approved && ng.revision == 3 && ng.pending == .Repair)
	g.accepted = true
	_, ok = restart_gate(&g)
	testing.expect(t, !ok)
}

@(test)
test_retry_delay :: proc(t: ^testing.T) {
	r := rig_new(deadline_ms = 20_000)
	defer rig_free(r)
	key := rig_running(r)
	testing.expect_value(t, rig_done(r, key, .Failed).status, Status.Applied)
	fresh := rig_reserve(r)
	r.delay = 3_000
	res := rig_claim(r, fresh, 2, 50, .Retry)
	testing.expect_value(t, res.reason, Reason.Delay)
	testing.expect(t, !res.park && res.delay_ms == 3_000)
	r.delay = 20_000 // at least the whole remaining deadline: never wait
	res = rig_claim(r, fresh, 2, 50, .Retry)
	testing.expect(t, res.reason == .Delay && res.park)
	r.delay = 0
	testing.expect_value(t, rig_claim(r, fresh, 2, 50, .Retry).status, Status.Applied)
}

build_history :: proc(r: ^Rig) {
	key := r.e.first
	limit := r.e.policy.final_limit
	_ = rig_claim(r, key, 1, limit + 1)
	fresh := rig_reserve(r)
	_ = rig_claim(r, fresh, 2, 60, .Retry)
	_ = rig_start(r, fresh)
	r.now += 10_000
	_ = rig_tick(r)
	_ = rig_nudge(r, fresh, 1, .Delivered)
	r.now += 2_000
	_ = rig_work(r, fresh)
	_ = rig_usage(r, fresh, true, 7)
}

@(test)
test_projection_round_trip_stale_and_forged :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	build_history(r)
	testing.expect(t, validate(r.e))
	buf := make([]u8, IMAGE_MAX)
	defer delete(buf)
	n, commitment, ok := export(r.e, buf)
	testing.expect(t, ok && n > 0 && n < IMAGE_MAX)
	image := buf[:n]
	want := Restore_Expect{identity = rig_identity(), head_revision = r.e.head, commitment = commitment}
	dst, tmp := new(Engine), new(Engine)
	defer free(dst)
	defer free(tmp)
	testing.expect_value(t, restore(dst, tmp, image, want), Restore_Status.Ok)
	again := make([]u8, IMAGE_MAX)
	defer delete(again)
	n_again, c_again, ok_again := export(dst, again)
	testing.expect(t, ok_again && n_again == n && c_again == commitment)

	// Restart: the restored engine returns the original receipts and no effect.
	r.e^ = dst^
	dup := rig_apply(r, r.e.receipts[0].intent)
	testing.expect_value(t, dup.status, Status.Duplicate)
	testing.expect_value(t, dup.effect.kind, Effect_Kind.None)

	// Refusals never partially import.
	other := new(Engine)
	defer free(other)
	other.revision = 77
	before := other.revision
	stale := want
	stale.head_revision += 1
	testing.expect_value(t, restore(other, tmp, image, stale), Restore_Status.Stale)
	forged := want
	forged.commitment[0] ~= 1
	testing.expect_value(t, restore(other, tmp, image, forged), Restore_Status.Forged)
	ahead := want
	ahead.head_revision -= 1
	testing.expect_value(t, restore(other, tmp, image, ahead), Restore_Status.Forged)
	wrong := want
	wrong.identity.run_id += 1
	testing.expect_value(t, restore(other, tmp, image, wrong), Restore_Status.Wrong_Identity)
	testing.expect_value(t, restore(other, tmp, image[:n - 1], want), Restore_Status.Malformed)
	testing.expect_value(t, restore(other, tmp, nil, want), Restore_Status.Malformed)
	bent := make([]u8, n)
	defer delete(bent)
	copy(bent, image)
	bent[0] ~= 0xff
	testing.expect_value(t, restore(other, tmp, bent, want), Restore_Status.Malformed)
	testing.expect_value(t, restore(other, other, image, want), Restore_Status.Bad_Target)
	testing.expect_value(t, other.revision, before)

	// A self-consistent forged image still fails against the commitment.
	alt := new(Engine)
	defer free(alt)
	alt^ = r.e^
	alt.attempts[1].units += 1
	buf2 := make([]u8, IMAGE_MAX)
	defer delete(buf2)
	n2, _, ok2 := export(alt, buf2)
	testing.expect(t, ok2)
	testing.expect_value(t, restore(other, tmp, buf2[:n2], want), Restore_Status.Forged)
	testing.expect_value(t, other.revision, before)
}

@(test)
test_validate_rejects_inconsistent_state :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	build_history(r)
	bad := new(Engine)
	defer free(bad)
	mutate :: proc(bad: ^Engine, src: ^Engine, f: proc(e: ^Engine)) -> bool {
		bad^ = src^
		f(bad)
		return validate(bad)
	}
	testing.expect(t, !mutate(bad, r.e, proc(e: ^Engine) {e.allowance_used += 1}))
	testing.expect(t, !mutate(bad, r.e, proc(e: ^Engine) {e.attempts[1].grant_ref = e.attempts[1].charge_ref}))
	testing.expect(t, !mutate(bad, r.e, proc(e: ^Engine) {e.attempts[0].launches = 1}))
	testing.expect(t, !mutate(bad, r.e, proc(e: ^Engine) {e.receipts[0].id = e.receipts[1].id}))
	testing.expect(t, !mutate(bad, r.e, proc(e: ^Engine) {e.attempts[1].key.attempt = e.attempts[0].key.attempt}))
	testing.expect(t, !mutate(bad, r.e, proc(e: ^Engine) {e.nudges[1][0].ordinal = 5}))
	testing.expect(t, !mutate(bad, r.e, proc(e: ^Engine) {e.cause = .Succeeded}))
	testing.expect(t, !mutate(bad, r.e, proc(e: ^Engine) {e.last_ms = 0}))
	testing.expect(t, !mutate(bad, r.e, proc(e: ^Engine) {e.policy.max_nudges = 33}))
	testing.expect(t, !mutate(bad, r.e, proc(e: ^Engine) {e.nudges[5][3].state = .Claimed}))
}

@(test)
test_late_nudge_result_after_clock_regression_stays_exportable :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	r.now = RIG_START + 10_000
	testing.expect_value(t, rig_tick(r).effect.kind, Effect_Kind.Send_Nudge)
	// The clock regresses: the next request latches a timeout and fences.
	r.now = RIG_START + 9_000
	testing.expect_value(t, rig_beat(r, key).status, Status.Latched)
	testing.expect_value(t, r.e.attempts[0].phase, Phase.Stopping)
	// A late delivery is superseded and does not touch the claimed record.
	res := rig_nudge(r, key, 1, .Delivered)
	testing.expect_value(t, res.status, Status.Superseded)
	testing.expect(t, !res.committed)
	testing.expect_value(t, r.e.nudges[0][0].state, Nudge_State.Claimed)
	testing.expect_value(t, rig_nudge(r, key, 1, .Failed).status, Status.Superseded)
	testing.expect(t, validate(r.e))
	buf := make([]u8, IMAGE_MAX)
	defer delete(buf)
	_, _, ok := export(r.e, buf)
	testing.expect(t, ok)
}

@(test)
test_scenario_is_deterministic ::proc(t: ^testing.T) {
	a := rig_new()
	defer rig_free(a)
	b := rig_new()
	defer rig_free(b)
	build_history(a)
	build_history(b)
	buf_a, buf_b := make([]u8, IMAGE_MAX), make([]u8, IMAGE_MAX)
	defer delete(buf_a)
	defer delete(buf_b)
	na, ca, _ := export(a.e, buf_a)
	nb, cb, _ := export(b.e, buf_b)
	testing.expect(t, na == nb && ca == cb)
}

@(test)
test_closed_request_shape :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	v := rig_view(r)
	sample := rs.Sample{now_ms = r.now}
	key := r.e.first
	bad := [?]Request{
		{op = .Tick},
		{id = 1},
		{id = 1, op = .Tick, key = key},
		{id = 1, op = .Heartbeat, key = key},
		{id = 1, op = .Progress, key = key, seq = 1},
		{id = 1, op = .Complete, key = key, seq = 1},
		{id = 1, op = .Nudge_Result, key = key},
		{id = 1, op = .Usage, key = key, cost = Cost{false, 3}},
		{id = 1, op = .Stop_Confirmed, key = key, seq = 1},
	}
	for req in bad {
		res := prepare(r.e, r.s, r.e.revision, &v, sample, req)
		testing.expect_value(t, res.status, Status.Invalid)
		testing.expect(t, !res.committed)
	}
	testing.expect_value(t, prepare(nil, r.s, 1, &v, sample, Request{id = 1, op = .Tick}).status, Status.Invalid)
	testing.expect_value(t, prepare(r.e, r.e, 1, &v, sample, Request{id = 1, op = .Tick}).status, Status.Invalid)
}
