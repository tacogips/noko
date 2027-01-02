package httpgrant

import "core:sync"
import "../adapter"
import policy "../agentpolicy"
import "../httpturns"
import "../turnprofile"

// The borrowed, immutable inputs of one attempt. The host builds the request
// from its own reviewed plan, never from authored provider configuration. The
// same values must be presented again at dispatch.
Offer :: struct {
	identity:  Identity,
	names:     Names,
	request:   policy.Request,
	authority: policy.Policy,
	launcher:  policy.Launcher,
	workspace: policy.Workspace,
	// Requested limits. The deadline is clamped to the run and the lease.
	limits:    policy.Limits,
}

// The trusted authorities of the owner. None of them carries a credential.
Authority :: struct {
	broker: Broker,
	handle: Handle,
	// Live revocation source. A missing probe is a missing authority.
	revoke: httpturns.Revoke,
	// The monotonic clock of run admission. Its identity is in the ledger.
	clock:  adapter.Clock,
}

// Checks every authority against the whole binding without mutating anything
// except the monotonic clock mark. The first failing check decides.
@(private)
check_authority :: proc(l: ^Ledger, id: Identity, req: policy.Request, a: Authority) -> (now: u64, lease: Lease, result: Result) {
	if a.broker.lease == nil || a.broker.redeem == nil || a.broker.issuer == 0 || a.revoke.revoked == nil || a.clock.now_ms == nil {
		return 0, {}, .Missing_Authority
	}
	if a.handle.issuer != a.broker.issuer || a.handle.id == 0 || a.handle.generation == 0 {
		return 0, {}, .Missing_Authority
	}
	ok: bool
	now, ok = sample_clock(l, a.clock)
	if !ok || now >= l.run_end_ms {
		return 0, {}, .Expired
	}
	if a.revoke.revoked(a.revoke.ctx) {
		// A latched stop must not hide that this key was already used or fenced.
		// The prior attempt answers Fenced or Duplicate, never a fresh Revoked.
		sync.mutex_lock(&l.mu)
		defer sync.mutex_unlock(&l.mu)
		if prior := find(l, key_of(id)); prior != nil && prior.state != .Issued {
			return 0, {}, existing_result(prior)
		}
		return 0, {}, .Revoked
	}
	if a.broker.attest != nil {
		lease, ok = a.broker.attest(a.broker.ctx, a.handle, id)
	} else {
		lease, ok = a.broker.lease(a.broker.ctx, a.handle)
	}
	if !ok {
		return 0, {}, .Missing_Authority
	}
	// Bound every comparison before comparing contents.
	if len(lease.provider) > turnprofile.MAX_ENDPOINT_BYTES || len(lease.model) > turnprofile.MAX_MODEL_BYTES || len(lease.endpoint) > turnprofile.MAX_ENDPOINT_BYTES {
		return 0, {}, .Stale
	}
	if lease.handle != a.handle || lease.identity != id || lease.clock_id != l.clock_id || lease.provider != req.vendor || lease.model != req.model || lease.endpoint != req.endpoint {
		return 0, {}, .Stale
	}
	if lease.end_ms <= now {
		return 0, {}, .Expired
	}
	return now, lease, .Ok
}

// True for one of the five HTTP profiles with its exact public base. Anything
// else is never admitted here, so a local request cannot ride this bridge.
@(private)
http_request_shape :: proc(r: policy.Request) -> bool {
	profile := turnprofile.profile_of(r.vendor)
	if profile == .None || r.endpoint != turnprofile.base_of(profile) {
		return false
	}
	_, known := adapter.parse_http_provider(r.vendor)
	return known
}

// Issues the one grant of a logical attempt. Missing or stale authority, an
// existing key, an expired budget or a denied route issue nothing and reserve
// nothing. The ticket is only a name. It confers no authority by itself.
issue :: proc(l: ^Ledger, o: Offer, a: Authority) -> (ticket: policy.Ticket, result: Result, reason: policy.Reason) {
	if !ledger_ok(l) {
		return {}, .Invalid, .None
	}
	id := o.identity
	if !identity_valid(id, o.names) || o.request.attempt != attempt_of(id) || id.run != l.run || id.plan != l.plan {
		return {}, .Invalid, .None
	}
	if !http_request_shape(o.request) {
		return {}, .Denied, .Unsupported_Transport
	}
	now, lease, checked := check_authority(l, id, o.request, a)
	if checked != .Ok {
		return {}, checked, .None
	}
	// The deadline is the earliest of the request, the run and the lease. The
	// absolute end is checked for overflow and never restarts later. Both
	// remainders are positive, because check_authority refused equality.
	limits := o.limits
	if limits.deadline_ms != 0 {
		limits.deadline_ms = min(limits.deadline_ms, l.run_end_ms - now, lease.end_ms - now)
	}
	if limits.deadline_ms > max(u64) - now {
		return {}, .Invalid, .None
	}
	route, why := policy.resolve(o.request, o.authority, o.launcher, o.workspace, limits)
	if why != .None {
		return {}, .Denied, why
	}
	end := now + limits.deadline_ms

	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	if l.closed || l.quarantined {
		return {}, .Closed, .None
	}
	if id.owner_epoch != l.epoch {
		return {}, .Stale, .None
	}
	if existing := find(l, key_of(id)); existing != nil {
		return {}, existing_result(existing), .None
	}
	if serial_used(l, id.serial) {
		return {}, .Duplicate, .None
	}
	if l.count >= MAX_ATTEMPTS {
		return {}, .Ledger_Full, .None
	}
	e := &l.entries[l.count]
	e^ = {}
	if policy.grant_issue(&e.grant, route, id.serial) != .Ok {
		e^ = {}
		return {}, .Denied, .Denied
	}
	e.state = .Issued
	e.key = key_of(id)
	e.identity = id
	e.control.ticket = ticket_of(id)
	e.handle = a.handle
	e.start_ms = now
	e.end_ms = end
	l.count += 1
	return ticket_of(id), .Ok, .None
}
