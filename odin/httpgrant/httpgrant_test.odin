#+test
package httpgrant

import "core:mem"
import "core:strings"
import "core:testing"
import "../adapter"
import policy "../agentpolicy"
import "../httpturns"
import "../turnprofile"
import agent "../../vendor/miko/agent"

// Synthetic fixtures only. No network, credential, file or provider is touched.
// The fake runner and broker stand where httpturns.run and a trusted broker go.

@(private = "file")
VENDORS :: [5]string{"cursor-api", "openai", "anthropic", "gemini", "openrouter"}

@(private = "file")
CAPS :: policy.Limits{10000, 8192, 4096, 20}

@(private = "file")
Fixture :: struct {
	l:           Ledger,
	now:         u64,
	revoked:     bool,
	lease:       Lease,
	lease_ok:    bool,
	redeems:     int,
	redeem_fail: bool,
	// Enter the use scope once, then report that the broker did not commit.
	use_then_fail: bool,
	// The fake runner's script and observations for this test only.
	fake:          Fake,
}

@(private = "file")
Fake :: struct {
	runs:          int,
	fail:          bool,
	emit:          bool,
	emit_ok:       bool,
	revoke_inside: bool,
	saw_revoked:   bool,
	set_now:       u64,
	bound:         bool,
}

@(private = "file")
Progress_Log :: struct {
	count: int,
	last:  Progress,
}

@(private = "file")
log_progress :: proc(ctx: rawptr, r: Progress) -> bool {
	l := (^Progress_Log)(ctx)
	l.count += 1
	l.last = r
	return true
}

@(private = "file")
clock_proc :: proc(ctx: rawptr) -> u64 {
	return (^Fixture)(ctx).now
}

@(private = "file")
probe_proc :: proc(ctx: rawptr) -> bool {
	return (^Fixture)(ctx).revoked
}

@(private = "file")
lease_proc :: proc(ctx: rawptr, _: Handle) -> (Lease, bool) {
	f := (^Fixture)(ctx)
	return f.lease, f.lease_ok
}

@(private = "file")
redeem_proc :: proc(ctx: rawptr, _: Handle, use: Redeem_Use, user: rawptr) -> bool {
	f := (^Fixture)(ctx)
	f.redeems += 1
	if f.redeem_fail {
		return false
	}
	use(user, "synthetic-credential")
	return !f.use_then_fail
}

@(private = "file")
ok_preflight :: proc(_: adapter.Route, _, _, _, _, _, _: string) -> httpturns.Verdict {
	return .Ok
}

@(private = "file")
model_preflight :: proc(_: adapter.Route, _, _, _, _, _, _: string) -> httpturns.Verdict {
	return .Model_Mismatch
}

@(private = "file")
fake_run :: proc(in_: httpturns.Run_Input, sink: agent.Event_Sink, _: agent.Cancel, a: mem.Allocator) -> (adapter.Step_Outcome, httpturns.Facts) {
	// The clock context is the fixture that the calling test owns on its stack.
	// dispatch_with calls the runner synchronously and the runner keeps nothing.
	f := (^Fixture)(in_.limits.clock.ctx)
	f.fake.runs += 1
	f.fake.bound = in_.credential == "synthetic-credential" && in_.mode == .Public && in_.grant.provider == in_.provider && in_.grant.model == in_.model && in_.grant.endpoint == in_.endpoint && in_.prompt == "hello" && in_.limits.absolute_deadline_ms == f.l.entries[0].end_ms
	if f.fake.emit && sink.emit != nil {
		f.fake.emit_ok = sink.emit(sink.ctx, agent.Event{kind = .TextDelta, text = "abc"})
	}
	if f.fake.revoke_inside {
		f.revoked = true
		f.fake.saw_revoked = in_.revoke.revoked(in_.revoke.ctx)
	}
	if f.fake.set_now != 0 {
		f.now = f.fake.set_now
	}
	if f.fake.fail {
		return adapter.Step_Outcome{reason = .Transport_Failed, turn_ran = true, miko_kind = .Transport, miko = {captured = true, attempts = 1, primary = .Transport, stop = .Absent}, counts = {opens = 1, prompts = 1}}, httpturns.Facts{latch = .Other, possible_write = true}
	}
	text, _ := strings.clone("answer text", a)
	return adapter.Step_Outcome{turn_ran = true, turn_completed = true, miko = {captured = true, published = true, attempts = 1, stop = .Completed}, evidence = adapter.ALL_EVIDENCE, stop = .Completed, counts = {opens = 1, prompts = 1, closes = 1}, result_text = text, usage = {present = {.Input, .Output}, input_tokens = 3, output_tokens = 4}}, httpturns.Facts{status = 200}
}

@(private = "file")
test_hooks :: proc() -> Hooks {
	return Hooks{run = fake_run, preflight = ok_preflight}
}

@(private = "file")
setup :: proc(f: ^Fixture, vendor: string) -> (o: Offer, a: Authority) {
	f.fake = {}
	base := turnprofile.base_of(turnprofile.profile_of(vendor))
	id := Identity{run = 1, plan = 2, owner_epoch = 3, execution = 4, step = 5, node = 6, execution_index = 1, slot_generation = 7, attempt_ordinal = 1, dispatch_revision = 8, serial = 9}
	req := policy.Request{attempt = attempt_of(id), vendor = vendor, model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All, endpoint = base}
	permit := policy.Http_Permit{true, base}
	o = Offer {
		identity = id,
		names = {"exec-1", "step-1", "node-1"},
		request = req,
		limits = CAPS,
		launcher = {id = 20, revision = 3, vendor = vendor, model = req.model, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = CAPS, http = permit},
		workspace = {id = 10, revision = 4, launcher_id = 20, isolated = true, operations = {.Turn}, outputs = {.Text}, ceilings = CAPS, http = permit},
		authority = {consent = true, revision = 1, request = req, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, operations = {.Turn}, outputs = {.Text}, ceilings = CAPS, http = permit},
	}
	inited := ledger_init(&f.l, 1, 2, 3, 77, 100000)
	assert(inited)
	handle := Handle{5, 11, 1}
	f.now = 1000
	f.lease = {handle = handle, identity = id, provider = vendor, model = req.model, endpoint = base, clock_id = 77, end_ms = 50000}
	f.lease_ok = true
	a = Authority {
		broker = {ctx = f, issuer = 5, lease = lease_proc, redeem = redeem_proc},
		handle = handle,
		revoke = {f, probe_proc},
		clock = {f, clock_proc},
	}
	return
}

// Moves the whole binding of an offer and its lease to another identity.
@(private = "file")
retarget :: proc(f: ^Fixture, o: ^Offer, id: Identity) {
	o.identity = id
	o.request.attempt = attempt_of(id)
	o.authority.request = o.request
	f.lease.identity = id
}

// Pairs each denial with the passing control of the same fixture.
@(private = "file")
expect_denied :: proc(t: ^testing.T, f: ^Fixture, o: Offer, a: Authority, want: Result, label: string) {
	_, result, _ := issue(&f.l, o, a)
	testing.expectf(t, result == want, "%s: got %v want %v", label, result, want)
	testing.expectf(t, f.l.count == 0, "%s: the ledger changed", label)
	testing.expectf(t, f.redeems == 0 && f.fake.runs == 0, "%s: an effect happened", label)
}

@(test)
issue_binds_each_profile_once :: proc(t: ^testing.T) {
	for vendor in VENDORS {
		f: Fixture
		o, a := setup(&f, vendor)
		ticket, result, reason := issue(&f.l, o, a)
		testing.expect_value(t, result, Result.Ok)
		testing.expect_value(t, reason, policy.Reason.None)
		testing.expect_value(t, ticket, ticket_of(o.identity))
		testing.expect_value(t, state_of(&f.l, key_of(o.identity)), Entry_State.Issued)
		testing.expect_value(t, f.l.entries[0].grant.state, policy.Grant_State.Fresh)
		testing.expect_value(t, f.l.entries[0].grant.serial, u64(9))
		testing.expect_value(t, f.l.entries[0].start_ms, u64(1000))
		testing.expect_value(t, f.l.entries[0].end_ms, u64(11000))
		// The same offer never issues twice, not even into another empty grant.
		_, again, _ := issue(&f.l, o, a)
		testing.expect_value(t, again, Result.Duplicate)
		testing.expect_value(t, f.l.count, 1)
	}
}

@(test)
issue_denials_change_nothing :: proc(t: ^testing.T) {
	{
		f: Fixture
		o, a := setup(&f, "openai")
		a.revoke.revoked = nil
		expect_denied(t, &f, o, a, .Missing_Authority, "no probe")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		a.broker.lease = nil
		expect_denied(t, &f, o, a, .Missing_Authority, "no lease proc")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		a.broker.redeem = nil
		expect_denied(t, &f, o, a, .Missing_Authority, "no redeem proc")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		a.clock.now_ms = nil
		expect_denied(t, &f, o, a, .Missing_Authority, "no clock")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		a.handle.issuer = 6
		expect_denied(t, &f, o, a, .Missing_Authority, "foreign issuer")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		f.lease_ok = false
		expect_denied(t, &f, o, a, .Missing_Authority, "unknown handle")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		f.revoked = true
		expect_denied(t, &f, o, a, .Revoked, "revoked")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		f.lease.identity.serial = 10
		expect_denied(t, &f, o, a, .Stale, "lease serial")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		f.lease.identity.dispatch_revision = 9
		expect_denied(t, &f, o, a, .Stale, "lease revision")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		f.lease.model = "model-2"
		expect_denied(t, &f, o, a, .Stale, "lease model")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		f.lease.endpoint = "https://api.openai.com/v2"
		expect_denied(t, &f, o, a, .Stale, "lease endpoint")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		f.lease.provider = "anthropic"
		expect_denied(t, &f, o, a, .Stale, "lease provider")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		f.lease.clock_id = 78
		expect_denied(t, &f, o, a, .Stale, "clock identity")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		a.handle.id = 12
		expect_denied(t, &f, o, a, .Stale, "swapped handle")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		o.request.attempt.run = 9
		expect_denied(t, &f, o, a, .Invalid, "request attempt")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		o.identity.dispatch_revision = 0
		expect_denied(t, &f, o, a, .Invalid, "zero revision")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		o.request.endpoint = ""
		expect_denied(t, &f, o, a, .Denied, "no endpoint")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		o.request.vendor = "codex"
		expect_denied(t, &f, o, a, .Denied, "local vendor")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		o.authority.consent = false
		expect_denied(t, &f, o, a, .Denied, "no consent")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		o.workspace.http.allow = false
		expect_denied(t, &f, o, a, .Denied, "workspace network permission")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		retarget(&f, &o, Identity{run = 1, plan = 2, owner_epoch = 4, execution = 4, step = 5, node = 6, execution_index = 1, slot_generation = 7, attempt_ordinal = 1, dispatch_revision = 8, serial = 9})
		expect_denied(t, &f, o, a, .Stale, "owner epoch")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		testing.expect_value(t, ledger_terminate(&f.l), 0)
		expect_denied(t, &f, o, a, .Closed, "closed ledger")
	}
}

@(test)
issue_denies_oversize_result_caps_with_zero_issues :: proc(t: ^testing.T) {
	wide := policy.Limits{10000, 65536, 65536, 20}
	for want in ([2]policy.Limits{{10000, 65536, 65536, 20}, {10000, 8194, 4097, 20}}) {
		f: Fixture
		o, a := setup(&f, "openai")
		o.launcher.ceilings, o.workspace.ceilings, o.authority.ceilings = wide, wide, wide
		o.limits = want
		_, result, reason := issue(&f.l, o, a)
		testing.expect_value(t, result, Result.Denied)
		testing.expect_value(t, reason, policy.Reason.Invalid_Input)
		testing.expect_value(t, f.l.count, 0)
	}
	// The control with a result cap of exactly 4096 passes.
	f: Fixture
	o, a := setup(&f, "openai")
	o.launcher.ceilings, o.workspace.ceilings, o.authority.ceilings = wide, wide, wide
	o.limits = {10000, 8192, 4096, 20}
	_, result, _ := issue(&f.l, o, a)
	testing.expect_value(t, result, Result.Ok)
}

@(test)
expiry_equality_is_expired_at_every_boundary :: proc(t: ^testing.T) {
	{
		f: Fixture
		o, a := setup(&f, "openai")
		f.now = 100000
		expect_denied(t, &f, o, a, .Expired, "now equals run end")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		f.lease.end_ms = f.now
		expect_denied(t, &f, o, a, .Expired, "now equals lease end")
	}
	{
		f: Fixture
		o, a := setup(&f, "openai")
		f.l.last_ms = 2000
		expect_denied(t, &f, o, a, .Expired, "clock moved backward")
	}
	{
		// One millisecond left on the lease is usable and fixes the end.
		f: Fixture
		o, a := setup(&f, "openai")
		f.now = 49999
		_, result, _ := issue(&f.l, o, a)
		testing.expect_value(t, result, Result.Ok)
		testing.expect_value(t, f.l.entries[0].end_ms, u64(50000))
	}
	{
		// The run end bounds the budget when it is earlier than the request.
		f: Fixture
		o, a := setup(&f, "openai")
		f.l.run_end_ms = 3000
		_, result, _ := issue(&f.l, o, a)
		testing.expect_value(t, result, Result.Ok)
		testing.expect_value(t, f.l.entries[0].end_ms, u64(3000))
	}
}

@(test)
conflicting_owner_cannot_reopen_or_dispatch :: proc(t: ^testing.T) {
	f: Fixture
	o, a := setup(&f, "openai")
	_, first, _ := issue(&f.l, o, a)
	testing.expect_value(t, first, Result.Ok)

	// A fresh serial and a new slot cannot reopen the logical attempt.
	o2 := o
	id2 := o.identity
	id2.serial, id2.slot_generation = 10, 8
	retarget(&f, &o2, id2)
	_, second, _ := issue(&f.l, o2, a)
	testing.expect_value(t, second, Result.Duplicate)

	// Reusing a serial for another logical attempt is also refused.
	o3 := o
	id3 := o.identity
	id3.attempt_ordinal = 2
	retarget(&f, &o3, id3)
	_, third, _ := issue(&f.l, o3, a)
	testing.expect_value(t, third, Result.Duplicate)
	testing.expect_value(t, f.l.count, 1)

	// A newer owner supersedes the epoch. The epoch only grows.
	testing.expect(t, ledger_adopt(&f.l, 4))
	testing.expect(t, !ledger_adopt(&f.l, 4))
	testing.expect(t, !ledger_adopt(&f.l, 3))
	f.lease.identity = o.identity
	stale := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
	testing.expect_value(t, stale.result, Result.Stale)
	testing.expect_value(t, f.l.entries[0].grant.state, policy.Grant_State.Fresh)
	testing.expect_value(t, f.l.entries[0].life.phase, policy.Phase.Idle)

	// The new owner can neither issue the key again nor dispatch the old binding.
	o4 := o
	id4 := o.identity
	id4.owner_epoch, id4.serial = 4, 11
	retarget(&f, &o4, id4)
	_, fourth, _ := issue(&f.l, o4, a)
	testing.expect_value(t, fourth, Result.Duplicate)
	moved := dispatch_with(&f.l, o4, a, {}, context.allocator, test_hooks())
	testing.expect_value(t, moved.result, Result.Stale)
	testing.expect_value(t, f.l.entries[0].grant.state, policy.Grant_State.Fresh)
	testing.expect_value(t, f.fake.runs, 0)
	testing.expect_value(t, f.redeems, 0)
}

@(test)
dispatch_settles_once_and_never_launches_twice :: proc(t: ^testing.T) {
	f: Fixture
	o, a := setup(&f, "openai")
	f.fake.emit = true
	_, issued, _ := issue(&f.l, o, a)
	testing.expect_value(t, issued, Result.Ok)

	plog: Progress_Log
	d := dispatch_with(&f.l, o, a, Progress_Sink{&plog, log_progress}, context.allocator, test_hooks())
	defer release(&d, context.allocator)
	testing.expect_value(t, d.result, Result.Settled)
	testing.expect_value(t, d.text, "answer text")
	testing.expect_value(t, d.usage.input_tokens, 3)
	testing.expect_value(t, d.usage.output_tokens, 4)
	testing.expect_value(t, d.outcome.verdict, policy.Verdict.Ok)
	testing.expect(t, d.outcome.charged && d.outcome.published && d.outcome.usage_present)
	testing.expect(t, !d.outcome.unresolved && !d.outcome.uncertain)
	testing.expect_value(t, d.outcome.attempts, u32(1))
	testing.expect_value(t, d.outcome.redeems, u32(1))
	testing.expect_value(t, d.outcome.runs, u32(1))
	testing.expect(t, f.fake.bound)
	testing.expect(t, f.fake.emit_ok)
	testing.expect_value(t, plog.count, 1)
	testing.expect_value(t, plog.last.bytes, u64(3))
	testing.expect_value(t, plog.last.ordinal, u32(1))
	testing.expect_value(t, plog.last.ticket, ticket_of(o.identity))

	e := &f.l.entries[0]
	testing.expect_value(t, e.state, Entry_State.Settled)
	testing.expect_value(t, e.grant.state, policy.Grant_State.Spent)
	testing.expect_value(t, e.life.phase, policy.Phase.Done)
	testing.expect(t, e.life.owner_grant == nil && e.life.owner_control == nil)
	stored, ok := outcome_of(&f.l, key_of(o.identity))
	testing.expect(t, ok)
	testing.expect_value(t, stored, d.outcome)

	// A second dispatch, a new issue and another owner all stay inert.
	again := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
	testing.expect_value(t, again.result, Result.Duplicate)
	_, reissue, _ := issue(&f.l, o, a)
	testing.expect_value(t, reissue, Result.Duplicate)
	testing.expect_value(t, f.fake.runs, 1)
	testing.expect_value(t, f.redeems, 1)
}

@(test)
failed_attempt_stays_unresolved_and_fenced :: proc(t: ^testing.T) {
	f: Fixture
	o, a := setup(&f, "openai")
	f.fake.fail = true
	_, issued, _ := issue(&f.l, o, a)
	testing.expect_value(t, issued, Result.Ok)
	d := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
	defer release(&d, context.allocator)
	testing.expect_value(t, d.result, Result.Settled)
	testing.expect_value(t, d.text, "")
	testing.expect(t, d.outcome.charged && !d.outcome.published && !d.outcome.usage_present)
	testing.expect(t, d.outcome.unresolved && d.outcome.uncertain)
	testing.expect_value(t, d.outcome.verdict, policy.Verdict.Transport)
	testing.expect_value(t, d.outcome.reason, adapter.Reason.Transport_Failed)
	testing.expect_value(t, d.outcome.latch, httpturns.Latch.Other)

	// No retry for any caller: the key is fenced, so no second launch can happen.
	again := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
	testing.expect_value(t, again.result, Result.Fenced)
	_, reissue, _ := issue(&f.l, o, a)
	testing.expect_value(t, reissue, Result.Fenced)
	testing.expect(t, ledger_adopt(&f.l, 4))
	o2 := o
	id2 := o.identity
	id2.owner_epoch, id2.slot_generation, id2.serial = 4, 8, 12
	retarget(&f, &o2, id2)
	_, newer, _ := issue(&f.l, o2, a)
	testing.expect_value(t, newer, Result.Fenced)
	testing.expect_value(t, f.fake.runs, 1)
	testing.expect_value(t, f.redeems, 1)
}

@(test)
revocation_before_begin_and_during_run_blocks_effects :: proc(t: ^testing.T) {
	{
		// Lost authority before reservation consumes nothing.
		f: Fixture
		o, a := setup(&f, "openai")
		_, issued, _ := issue(&f.l, o, a)
		testing.expect_value(t, issued, Result.Ok)
		f.revoked = true
		d := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
		testing.expect_value(t, d.result, Result.Revoked)
		testing.expect_value(t, f.l.entries[0].grant.state, policy.Grant_State.Fresh)
		testing.expect_value(t, f.l.entries[0].state, Entry_State.Issued)
		f.revoked = false
		ok := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
		defer release(&ok, context.allocator)
		testing.expect_value(t, ok.result, Result.Settled)
		testing.expect_value(t, f.fake.runs, 1)
	}
	{
		// A latched live revocation spends the grant without charging.
		f: Fixture
		o, a := setup(&f, "openai")
		_, _, _ = issue(&f.l, o, a)
		testing.expect(t, ledger_revoke(&f.l, key_of(o.identity)))
		d := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
		testing.expect_value(t, d.result, Result.Settled)
		testing.expect(t, !d.outcome.charged && !d.outcome.published && !d.outcome.unresolved)
		testing.expect_value(t, d.outcome.verdict, policy.Verdict.Stopped)
		testing.expect_value(t, d.outcome.cause, policy.Stop_Cause.Revoked)
		testing.expect_value(t, f.l.entries[0].grant.state, policy.Grant_State.Spent)
		testing.expect_value(t, f.fake.runs, 0)
		testing.expect_value(t, f.redeems, 0)
		_, reissue, _ := issue(&f.l, o, a)
		testing.expect_value(t, reissue, Result.Duplicate)
	}
	{
		// A stop during the turn discards the output and fences the attempt.
		f: Fixture
		o, a := setup(&f, "openai")
		f.fake.revoke_inside = true
		_, _, _ = issue(&f.l, o, a)
		d := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
		defer release(&d, context.allocator)
		testing.expect(t, f.fake.saw_revoked)
		testing.expect_value(t, d.result, Result.Settled)
		testing.expect_value(t, d.text, "")
		testing.expect(t, d.outcome.charged && !d.outcome.published && d.outcome.unresolved)
		testing.expect_value(t, d.outcome.cause, policy.Stop_Cause.Revoked)
		again := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
		testing.expect_value(t, again.result, Result.Fenced)
		testing.expect_value(t, f.fake.runs, 1)
	}
}

@(test)
deadline_equality_expires_before_and_after_the_run :: proc(t: ^testing.T) {
	{
		// Equality with the absolute end refuses reservation and keeps the grant.
		f: Fixture
		o, a := setup(&f, "openai")
		_, _, _ = issue(&f.l, o, a)
		f.now = 11000
		d := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
		testing.expect_value(t, d.result, Result.Expired)
		testing.expect_value(t, f.l.entries[0].grant.state, policy.Grant_State.Fresh)
		testing.expect_value(t, f.fake.runs, 0)
	}
	{
		// One millisecond before the end still runs from the issue start. The
		// budget is not restarted at dispatch.
		f: Fixture
		o, a := setup(&f, "openai")
		_, _, _ = issue(&f.l, o, a)
		f.now = 10999
		f.fake.set_now = 11000
		d := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
		defer release(&d, context.allocator)
		testing.expect_value(t, d.result, Result.Settled)
		testing.expect_value(t, d.text, "")
		testing.expect(t, !d.outcome.published && d.outcome.unresolved)
		testing.expect_value(t, d.outcome.cause, policy.Stop_Cause.Timeout)
		testing.expect_value(t, f.l.entries[0].control.deadline.budget_ms, u64(10000))
		testing.expect_value(t, f.l.entries[0].control.deadline.start_ms, u64(1000))
	}
}

@(test)
binding_refusal_and_lost_redemption_never_send :: proc(t: ^testing.T) {
	{
		f: Fixture
		o, a := setup(&f, "openai")
		_, _, _ = issue(&f.l, o, a)
		d := dispatch_with(&f.l, o, a, {}, context.allocator, Hooks{run = fake_run, preflight = model_preflight})
		testing.expect_value(t, d.result, Result.Settled)
		testing.expect_value(t, d.outcome.binding, httpturns.Verdict.Model_Mismatch)
		testing.expect(t, !d.outcome.charged && !d.outcome.unresolved)
		testing.expect_value(t, f.l.entries[0].grant.state, policy.Grant_State.Spent)
		testing.expect_value(t, f.fake.runs, 0)
		testing.expect_value(t, f.redeems, 0)
	}
	{
		// A broker that cannot redeem leaves a charged, unresolved, fenced attempt.
		f: Fixture
		o, a := setup(&f, "openai")
		f.redeem_fail = true
		_, _, _ = issue(&f.l, o, a)
		d := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
		testing.expect_value(t, d.result, Result.Settled)
		testing.expect(t, d.outcome.charged && !d.outcome.published && d.outcome.unresolved)
		testing.expect_value(t, d.outcome.runs, u32(0))
		testing.expect_value(t, d.outcome.redeems, u32(1))
		testing.expect_value(t, f.fake.runs, 0)
		again := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
		testing.expect_value(t, again.result, Result.Fenced)
		testing.expect_value(t, f.redeems, 1)
	}
	{
		// A swapped handle that the broker attests is still not the issued one.
		f: Fixture
		o, a := setup(&f, "openai")
		_, _, _ = issue(&f.l, o, a)
		swapped := a
		swapped.handle.id += 1
		f.lease.handle = swapped.handle
		d := dispatch_with(&f.l, o, swapped, {}, context.allocator, test_hooks())
		testing.expect_value(t, d.result, Result.Stale)
		testing.expect_value(t, f.redeems, 0)
		testing.expect_value(t, f.fake.runs, 0)
		testing.expect_value(t, f.l.entries[0].grant.state, policy.Grant_State.Fresh)
		testing.expect_value(t, f.l.entries[0].state, Entry_State.Issued)
	}
	{
		// A broker that used the scope and then failed leaves nothing published.
		f: Fixture
		o, a := setup(&f, "openai")
		f.use_then_fail = true
		_, _, _ = issue(&f.l, o, a)
		d := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
		defer release(&d, context.allocator)
		testing.expect_value(t, d.result, Result.Settled)
		testing.expect(t, d.outcome.charged && !d.outcome.published && !d.outcome.usage_present && d.outcome.unresolved)
		testing.expect_value(t, d.text, "")
		testing.expect(t, f.l.quarantined)
		testing.expect_value(t, f.fake.runs, 1)
	}
}

@(test)
production_public_transport_stays_closed :: proc(t: ^testing.T) {
	// Once httpturns declares public transport ready this stage needs its own
	// reviewed test. Never dial from a unit test.
	if httpturns.PUBLIC_TRANSPORT_READY {
		return
	}
	f: Fixture
	o, a := setup(&f, "openai")
	_, issued, _ := issue(&f.l, o, a)
	testing.expect_value(t, issued, Result.Ok)
	d := dispatch(&f.l, o, a, {}, context.allocator)
	testing.expect_value(t, d.result, Result.Settled)
	testing.expect_value(t, d.outcome.binding, httpturns.Verdict.Public_Unavailable)
	testing.expect(t, !d.outcome.charged && !d.outcome.published)
	testing.expect_value(t, f.redeems, 0)
}

@(test)
terminate_revokes_live_attempts_and_closes_the_run :: proc(t: ^testing.T) {
	f: Fixture
	o, a := setup(&f, "openai")
	_, issued, _ := issue(&f.l, o, a)
	testing.expect_value(t, issued, Result.Ok)
	testing.expect_value(t, ledger_terminate(&f.l), 1)
	testing.expect(t, !ledger_open(&f.l))
	d := dispatch_with(&f.l, o, a, {}, context.allocator, test_hooks())
	testing.expect_value(t, d.result, Result.Closed)
	testing.expect_value(t, f.fake.runs, 0)
	testing.expect_value(t, f.redeems, 0)
}

@(test)
fence_blocks_a_recovered_attempt_for_every_owner :: proc(t: ^testing.T) {
	f: Fixture
	o, a := setup(&f, "openai")
	testing.expect_value(t, ledger_fence(&f.l, o.identity), Result.Ok)
	testing.expect_value(t, ledger_fence(&f.l, o.identity), Result.Duplicate)
	stored, ok := outcome_of(&f.l, key_of(o.identity))
	testing.expect(t, ok && stored.unresolved && stored.uncertain && stored.charged)
	_, result, _ := issue(&f.l, o, a)
	testing.expect_value(t, result, Result.Fenced)
	testing.expect_value(t, f.l.count, 1)
	bad := o.identity
	bad.run = 9
	testing.expect_value(t, ledger_fence(&f.l, bad), Result.Invalid)
}

// Minimized from the seeded model run: a recovered record may not reuse the
// serial of another key, and a zero serial names nothing.
@(test)
fence_refuses_a_serial_of_another_key_and_a_zero_serial :: proc(t: ^testing.T) {
	f: Fixture
	o, _ := setup(&f, "openai")
	testing.expect_value(t, ledger_fence(&f.l, o.identity), Result.Ok)
	other := o.identity
	other.attempt_ordinal += 1
	testing.expect_value(t, ledger_fence(&f.l, other), Result.Duplicate)
	other.serial += 1000
	testing.expect_value(t, ledger_fence(&f.l, other), Result.Ok)
	zero := o.identity
	zero.attempt_ordinal += 2
	zero.serial = 0
	testing.expect_value(t, ledger_fence(&f.l, zero), Result.Invalid)
	testing.expect_value(t, f.l.count, 2)
}

@(test)
copied_or_uninitialized_ledger_is_refused :: proc(t: ^testing.T) {
	f: Fixture
	o, a := setup(&f, "openai")
	copied := f.l
	testing.expect(t, !ledger_ok(&copied))
	_, result, _ := issue(&copied, o, a)
	testing.expect_value(t, result, Result.Invalid)
	testing.expect(t, !ledger_init(&copied, 1, 2, 3, 77, 100000))
	blank: Ledger
	testing.expect(t, !ledger_ok(&blank))
	testing.expect(t, !ledger_init(nil, 1, 2, 3, 77, 100000))
	testing.expect(t, !ledger_init(&blank, 0, 2, 3, 77, 100000))
}

@(test)
identity_requires_every_id_and_bounded_names :: proc(t: ^testing.T) {
	names := Names{"exec-1", "step-1", "node-1"}
	base := Identity{run = 1, plan = 2, owner_epoch = 3, execution = 4, step = 5, node = 6, execution_index = 1, slot_generation = 7, attempt_ordinal = 8, dispatch_revision = 9, serial = 10}
	testing.expect(t, identity_valid(base, names))
	for i in 0 ..< 10 {
		id := base
		fields := [10]^u64{&id.run, &id.plan, &id.owner_epoch, &id.execution, &id.step, &id.node, &id.slot_generation, &id.attempt_ordinal, &id.dispatch_revision, &id.serial}
		fields[i]^ = 0
		testing.expectf(t, !identity_valid(id, names), "field %d zero", i)
	}
	id := base
	id.execution_index = 0
	testing.expect(t, !identity_valid(id, names))
	testing.expect(t, !identity_valid(base, Names{"", "step-1", "node-1"}))
	testing.expect(t, !identity_valid(base, Names{"exec-1", "st\x01ep", "node-1"}))
	testing.expect(t, !identity_valid(base, Names{"exec-1", "step-1", "n\x00"}))
	// The projections keep the same ids and never alias the serial.
	testing.expect_value(t, attempt_of(base), policy.Attempt{run = 1, generation = 7, owner = 3, execution = 4, step = 5, node = 6})
	testing.expect_value(t, ticket_of(base).serial, u64(10))
	other := base
	other.owner_epoch, other.serial, other.slot_generation = 99, 98, 97
	testing.expect_value(t, key_of(other), key_of(base))
}

@(test)
facts_require_complete_adapter_evidence :: proc(t: ^testing.T) {
	good := adapter.Step_Outcome{miko = {captured = true, published = true, attempts = 1, stop = .Completed}, evidence = adapter.ALL_EVIDENCE, stop = .Completed, counts = {opens = 1, prompts = 1, closes = 1}, result_text = "answer", usage = {present = {.Input}, input_tokens = 2}}
	facts, usage := facts_of(&good, {}, 4096)
	testing.expect(t, facts.returned && facts.output_valid && facts.usage_valid && facts.usage_present)
	testing.expect_value(t, facts.attempts, u32(1))
	testing.expect_value(t, facts.primary, agent.Error_Kind.None)
	testing.expect_value(t, facts.close, agent.Error_Kind.None)
	testing.expect_value(t, facts.stop_class, policy.Stop_Class.End_Turn)
	testing.expect_value(t, facts.final_stop, policy.Stop_Cause.None)
	testing.expect(t, !facts.unknown_outcome)
	testing.expect_value(t, usage.input_tokens, 2)

	// Possible write alone does not make a complete turn uncertain.
	complete_write, _ := facts_of(&good, httpturns.Facts{possible_write = true}, 4096)
	testing.expect(t, !complete_write.unknown_outcome)

	bad := good
	bad.evidence = {}
	facts, _ = facts_of(&bad, {}, 4096)
	testing.expect(t, !facts.output_valid)
	testing.expect_value(t, facts.stop_class, policy.Stop_Class.Unknown)

	bad = good
	bad.counts.prompts = 2
	bad.miko.attempts = 2
	facts, _ = facts_of(&bad, {}, 4096)
	testing.expect(t, !facts.output_valid)
	testing.expect_value(t, facts.attempts, u32(2))

	for text in ([]string{"a\x00b", "   ", "", "\xff\xfe"}) {
		bad = good
		bad.result_text = text
		facts, _ = facts_of(&bad, {}, 4096)
		testing.expectf(t, !facts.output_valid, "text %q", text)
	}
	bad = good
	facts, _ = facts_of(&bad, {}, 5)
	testing.expect(t, !facts.output_valid)

	bad = good
	bad.cleanup_failed = true
	facts, _ = facts_of(&bad, {}, 4096)
	testing.expect(t, !facts.output_valid)
	testing.expect_value(t, facts.close, agent.Error_Kind.Internal)

	bad = good
	bad.reason, bad.stop = .Truncated, .Truncated
	bad.miko.stop = .Truncated
	facts, _ = facts_of(&bad, {}, 4096)
	testing.expect_value(t, facts.stop_class, policy.Stop_Class.Max_Tokens)
	testing.expect_value(t, facts.primary, agent.Error_Kind.None)
	testing.expect(t, !facts.output_valid)

	bad = good
	bad.reason = .Transport_Failed
	bad.miko.primary = .Transport
	facts, _ = facts_of(&bad, httpturns.Facts{possible_write = true}, 4096)
	testing.expect_value(t, facts.primary, agent.Error_Kind.Transport)
	testing.expect(t, facts.unknown_outcome)

	bad = good
	bad.reason = .Timed_Out
	facts, _ = facts_of(&bad, {}, 4096)
	testing.expect_value(t, facts.final_stop, policy.Stop_Cause.Timeout)

	// An uncertain outcome never classifies as a complete turn.
	bad = good
	bad.unknown_outcome = true
	facts, _ = facts_of(&bad, {}, 4096)
	testing.expect(t, facts.unknown_outcome && !facts.output_valid)
	testing.expect_value(t, facts.stop_class, policy.Stop_Class.Unknown)

	// Missing actual Miko facts never fall back to the other evidence.
	bad = good
	bad.miko = {}
	facts, _ = facts_of(&bad, {}, 4096)
	testing.expect(t, !facts.output_valid)
	testing.expect(t, facts.unknown_outcome)
	testing.expect_value(t, facts.stop_class, policy.Stop_Class.Unknown)
	testing.expect_value(t, facts.attempts, u32(1))

	// Invalid usage is reported even when nothing else failed.
	bad = good
	bad.usage = {present = {.Cost_USD}, cost_usd = -1}
	facts, _ = facts_of(&bad, {}, 4096)
	testing.expect(t, !facts.usage_valid)
}

// A broker whose handle names a node sees the identity and is asked through
// attest, never through lease.
@(private = "file")
attest_proc :: proc(ctx: rawptr, _: Handle, id: Identity) -> (Lease, bool) {
	f := (^Fixture)(ctx)
	lease := f.lease
	lease.identity = id
	if f.redeem_fail {
		lease.identity.run += 1
	}
	return lease, true
}

@(private = "file")
refusing_lease :: proc(ctx: rawptr, _: Handle) -> (Lease, bool) {
	assert(false, "lease called although attest is set")
	return {}, false
}

@(test)
attest_answers_instead_of_lease :: proc(t: ^testing.T) {
	f: Fixture
	o, a := setup(&f, "openai")
	a.broker.lease = refusing_lease
	a.broker.attest = attest_proc
	_, result, _ := issue(&f.l, o, a)
	testing.expect_value(t, result, Result.Ok)

	g: Fixture
	p, b := setup(&g, "openai")
	g.redeem_fail = true // only makes the fixture attest another run here
	b.broker.lease = refusing_lease
	b.broker.attest = attest_proc
	expect_denied(t, &g, p, b, .Stale, "attested lease of another run")
}
