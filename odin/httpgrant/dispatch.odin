package httpgrant

import "core:mem"
import "core:sync"
import "../adapter"
import policy "../agentpolicy"
import "../httpturns"
import agent "../../vendor/miko/agent"

// Final result of one dispatch. `outcome` is a nonsecret copy of what the ledger
// keeps. `text` and `usage` exist only when the lifecycle published, and `text`
// is owned by the allocator given to dispatch. Release it with `release`.
Dispatch :: struct {
	result:  Result,
	reason:  policy.Reason,
	outcome: Outcome,
	text:    string,
	usage:   agent.Usage,
}

release :: proc(d: ^Dispatch, a: mem.Allocator) {
	if d == nil {
		return
	}
	if len(d.text) > 0 {
		delete(d.text, a)
	}
	d^ = {}
}

@(private)
Run_Proc :: #type proc(in_: httpturns.Run_Input, sink: agent.Event_Sink, cancel: agent.Cancel, a: mem.Allocator) -> (adapter.Step_Outcome, httpturns.Facts)

@(private)
Preflight_Proc :: #type proc(route: adapter.Route, provider, grant_provider, model, grant_model, endpoint, grant_endpoint: string) -> httpturns.Verdict

// The seam is private to this package. Production code fixes both procedures.
@(private)
Hooks :: struct {
	run:       Run_Proc,
	preflight: Preflight_Proc,
}

// The production binding check. Public transport stays closed until httpturns
// declares it ready, and then no charge happens for a refused binding.
@(private)
public_preflight :: proc(route: adapter.Route, provider, grant_provider, model, grant_model, endpoint, grant_endpoint: string) -> httpturns.Verdict {
	return httpturns.check_binding(route, provider, grant_provider, model, grant_model, endpoint, grant_endpoint, .Public)
}

// Samples, in the worker order, the revocation probe, the sticky flags and then
// the clock. A probe or clock fault revokes. Equality with the end expires.
@(private)
Live :: struct {
	e:      ^Entry,
	revoke: httpturns.Revoke,
	clock:  adapter.Clock,
}

@(private)
live_ok :: proc(v: ^Live) -> bool {
	e := v.e
	ticket := ticket_of(e.identity)
	if v.revoke.revoked == nil || v.clock.now_ms == nil || v.revoke.revoked(v.revoke.ctx) {
		policy.control_revoke(&e.control)
	}
	now := v.clock.now_ms(v.clock.ctx) if v.clock.now_ms != nil else max(u64)
	_, cause, accepted := policy.control_sample(&e.control, &e.life, ticket, now)
	return accepted && cause == .None
}

@(private)
revoked_proc :: proc(ctx: rawptr) -> bool {
	return !live_ok((^Live)(ctx))
}

@(private)
cancel_proc :: proc(ctx: rawptr) -> bool {
	return !live_ok((^Live)(ctx))
}

@(private)
Run_Ctx :: struct {
	live:      Live,
	progress:  Progress_Sink,
	hooks:     Hooks,
	alloc:     mem.Allocator,
	offer:     Offer,
	lease:     Lease,
	route:     adapter.Route,
	out:       adapter.Step_Outcome,
	facts:     httpturns.Facts,
	// Number of redemption scopes entered. Anything but one is a broker fault.
	used:      u32,
	ran:       bool,
}

@(private)
emit_proc :: proc(ctx: rawptr, event: agent.Event) -> bool {
	c := (^Run_Ctx)(ctx)
	if !live_ok(&c.live) {
		return false
	}
	e := c.live.e
	ticket := ticket_of(e.identity)
	// Keep the accepted event set closed if Miko adds another kind.
	invalid := true
	#partial switch event.kind {
	case .TextDelta, .ThinkingDelta, .ResponseSnapshot, .Warning, .Usage, .PermissionDenied:
		invalid = false
	}
	denied := event.kind == .PermissionDenied
	if !policy.lifecycle_observe(&e.life, ticket, u64(len(event.text)), denied, invalid, false) {
		return false
	}
	if e.life.phase != .Running {
		return false
	}
	if c.progress.emit != nil {
		note := Progress{ticket, e.life.events, event.kind, u64(len(event.text))}
		if !c.progress.emit(c.progress.ctx, note) {
			_ = policy.lifecycle_stop(&e.life, ticket, .Sink_Closed)
			return false
		}
	}
	return live_ok(&c.live)
}

// Runs inside the one redemption scope. The credential is borrowed from the
// broker and never copied. A stop observed here prevents the send.
@(private)
redeem_use :: proc(user: rawptr, credential: string) {
	c := (^Run_Ctx)(user)
	c.used += 1
	if c.used != 1 || !live_ok(&c.live) {
		return
	}
	e := c.live.e
	req := c.offer.request
	lim := e.grant.route.limits
	in_ := httpturns.Run_Input {
		route = c.route,
		identity = step_identity(e.identity, c.offer.names),
		provider = req.vendor,
		model = req.model,
		endpoint = req.endpoint,
		grant = {provider = c.lease.provider, model = c.lease.model, endpoint = c.lease.endpoint},
		mode = .Public,
		prompt = req.prompt,
		credential = credential,
		revoke = {ctx = &c.live, revoked = revoked_proc},
		limits = adapter.Limits {
			absolute_deadline_ms = e.end_ms,
			clock = c.live.clock,
			deadline_ms = e.end_ms - e.start_ms,
			max_result_bytes = lim.result_bytes,
			max_stream_bytes = lim.stream_bytes,
			max_events = lim.events,
		},
	}
	c.ran = true
	c.out, c.facts = c.hooks.run(in_, {ctx = c, emit = emit_proc}, {ctx = &c.live, requested = cancel_proc}, c.alloc)
}

// Reserves the grant and starts the control under the ledger lock. Only pure
// agentpolicy transitions run here, with no callback. A failure leaves the
// entry, its grant and its lifecycle untouched.
@(private)
reserve :: proc(l: ^Ledger, o: Offer, id: Identity, handle: Handle, now: u64) -> (e: ^Entry, result: Result, reason: policy.Reason) {
	if l.closed || l.quarantined {
		return nil, .Closed, .None
	}
	if id.owner_epoch != l.epoch {
		return nil, .Stale, .None
	}
	e = find(l, key_of(id))
	if e == nil {
		return nil, .Invalid, .None
	}
	if e.state != .Issued {
		return nil, existing_result(e), .None
	}
	if e.identity != id || e.handle != handle {
		return nil, .Stale, .None
	}
	if now < e.start_ms || now >= e.end_ms {
		return nil, .Expired, .None
	}
	// The actual request is resolved again and must equal the issued route.
	route, why := policy.resolve(o.request, o.authority, o.launcher, o.workspace, e.grant.route.limits)
	if why != .None {
		return nil, .Denied, why
	}
	ticket := ticket_of(id)
	switch policy.controlled_begin(&e.grant, &e.life, &e.control, route, id.serial) {
	case .Ok:
	case .Duplicate:
		return nil, .Duplicate, .None
	case .Stale, .Invalid:
		return nil, .Stale, .None
	}
	if !policy.control_begin(&e.control, &e.life, &e.grant, ticket, now) {
		// Not reachable after a reservation. Settle and quarantine the owner.
		_ = policy.lifecycle_stop(&e.life, ticket, .Protocol)
		_ = policy.grant_finish(&e.grant, &e.life, ticket, {})
		e.outcome = outcome_from(e)
		e.outcome.unresolved = true
		e.state = .Settled
		l.quarantined = true
		return nil, .Invalid, .None
	}
	// One absolute end for the whole attempt. It starts at issue, never here.
	e.control.deadline = policy.Deadline_Sample{start_ms = e.start_ms, last_ms = now, budget_ms = e.end_ms - e.start_ms}
	e.state = .Held
	return e, .Ok, .None
}

@(private)
outcome_from :: proc(e: ^Entry) -> Outcome {
	s := &e.life
	return {verdict = s.verdict, cause = s.cause, charged = s.charged, published = s.published, usage_present = s.usage_committed, unresolved = s.unresolved, events = s.events, bytes = s.bytes}
}

@(private)
record :: proc(l: ^Ledger, e: ^Entry, out: Outcome, finished: bool) {
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	e.outcome = out
	e.state = .Settled
	if !finished {
		e.outcome.unresolved = true
		l.quarantined = true
	}
}

@(private)
set_state :: proc(l: ^Ledger, e: ^Entry, s: Entry_State) {
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	e.state = s
}

// Settles a held attempt that never charged. No external work was done.
@(private)
finish_early :: proc(l: ^Ledger, e: ^Entry, cause: policy.Stop_Cause, binding: httpturns.Verdict) -> Dispatch {
	ticket := ticket_of(e.identity)
	_ = policy.lifecycle_stop(&e.life, ticket, cause)
	finished := policy.grant_finish(&e.grant, &e.life, ticket, {})
	out := outcome_from(e)
	out.binding = binding
	record(l, e, out, finished)
	return {result = .Settled, outcome = out}
}

// Issue and dispatch are separate calls because the durable Dispatch revision
// commits between them. The owner presents the same offer and authorities. The
// call reserves, charges once, redeems the broker handle once, calls
// httpturns.run once and settles through grant_finish once.
dispatch :: proc(l: ^Ledger, o: Offer, a: Authority, progress: Progress_Sink, alloc: mem.Allocator) -> Dispatch {
	return dispatch_with(l, o, a, progress, alloc, Hooks{run = run_public, preflight = public_preflight})
}

@(private)
run_public :: proc(in_: httpturns.Run_Input, sink: agent.Event_Sink, cancel: agent.Cancel, a: mem.Allocator) -> (adapter.Step_Outcome, httpturns.Facts) {
	return httpturns.run(in_, sink, cancel, a)
}

@(private)
dispatch_with :: proc(l: ^Ledger, o: Offer, a: Authority, progress: Progress_Sink, alloc: mem.Allocator, hooks: Hooks) -> (d: Dispatch) {
	if !ledger_ok(l) {
		return {result = .Invalid}
	}
	id := o.identity
	if !identity_valid(id, o.names) || o.request.attempt != attempt_of(id) || id.run != l.run || id.plan != l.plan {
		return {result = .Invalid}
	}
	// Same class as issue: a request that is no HTTP profile is a denied transport.
	if !http_request_shape(o.request) {
		return {result = .Denied, reason = .Unsupported_Transport}
	}
	now, lease, checked := check_authority(l, id, o.request, a)
	if checked != .Ok {
		return {result = checked}
	}
	route, known := adapter.parse_http_provider(o.request.vendor)
	if !known || hooks.run == nil || hooks.preflight == nil {
		return {result = .Invalid}
	}
	e: ^Entry
	why: policy.Reason
	{
		sync.mutex_lock(&l.mu)
		defer sync.mutex_unlock(&l.mu)
		e, d.result, why = reserve(l, o, id, a.handle, now)
	}
	if d.result != .Ok {
		return {result = d.result, reason = why}
	}

	ticket := ticket_of(id)
	ctx := Run_Ctx{live = {e = e, revoke = a.revoke, clock = a.clock}, progress = progress, hooks = hooks, alloc = alloc, offer = o, lease = lease, route = route}
	defer adapter.free_step_outcome(&ctx.out, alloc)

	// Sample before any external effect. A stop here spends the grant uncharged.
	if !live_ok(&ctx.live) {
		return finish_early(l, e, .Revoked, .Ok)
	}
	verdict := hooks.preflight(route, o.request.vendor, lease.provider, o.request.model, lease.model, o.request.endpoint, lease.endpoint)
	if verdict != .Ok {
		return finish_early(l, e, .Permission_Denied, verdict)
	}
	if !policy.lifecycle_dispatch(&e.life, ticket) {
		return finish_early(l, e, .Protocol, .Ok)
	}
	set_state(l, e, .Dispatched)

	// Charged. From here every exit reaches grant_finish once with returned set.
	redeemed := a.broker.redeem(a.broker.ctx, a.handle, redeem_use, &ctx)
	_ = live_ok(&ctx.live)

	facts: policy.Finish_Facts
	usage: agent.Usage
	if ctx.ran {
		facts, usage = facts_of(&ctx.out, ctx.facts, e.grant.route.limits.result_bytes)
	} else {
		// Redemption failed or a stop was seen first. No send is proven, yet the
		// charge stands, so the attempt stays unresolved and is never retried.
		facts = {returned = true, primary = .Internal}
	}
	finished := policy.grant_finish(&e.grant, &e.life, ticket, facts)
	out := outcome_from(e)
	out.reason = ctx.out.reason
	out.category = ctx.out.category
	out.latch = ctx.facts.latch
	out.status = ctx.facts.status
	out.attempts = facts.attempts
	out.redeems = 1
	out.runs = 1 if ctx.ran else 0
	out.uncertain = facts.unknown_outcome
	// A repeated or missing redemption scope is a broker fault.
	// A scope entered but not committed by the broker is ambiguous.
	broker_fault := ctx.used > 1 || (!redeemed && ctx.used > 0)
	if broker_fault {
		out.unresolved = true
	}
	// A complete response whose result or usage failed validation is a conclusive
	// settlement: nothing is in flight and nothing is published. Any other failure
	// of a charged attempt stays unresolved.
	if (e.life.verdict == .Invalid_Result || e.life.verdict == .Invalid_Usage) && !facts.unknown_outcome && !broker_fault && finished {
		out.unresolved = false
	}
	published :=finished && e.life.published && ctx.used == 1 && redeemed
	if !published {
		out.published = false
		out.usage_present = false
	}
	record(l, e, out, finished && !broker_fault)
	d.result = .Settled
	d.outcome = out
	if published {
		d.text = ctx.out.result_text
		ctx.out.result_text = ""
		d.usage = usage
	}
	return d
}
