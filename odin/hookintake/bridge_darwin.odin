#+build darwin
package hookintake

// Typed bridge between the event store and the pure admission policy. It maps
// store facts to policy facts, calls the public policy decisions and maps the
// policy effects back to store mutations. It holds no admission rule. Replay
// calls the same policy decisions through the same fact mapping.
//
// Callback ownership. The store calls bridge_decide once, under its writer
// lock, with copies of the request and facts. The context is a Bridge_Context
// on the caller's stack. The store never keeps it and the callback keeps
// nothing from the borrowed fields.

import es "../eventstore"
import policy "./policy"

// Explicit positive store quotas. The store never lowers a stored quota.
Limits :: struct {
	key_quota:     i64,
	outcome_quota: i64,
}

// What one admission did. verdict is the policy verdict. committed is true
// when the store wrote the mutation. receipt is the intake sequence of the new
// or existing outcome, and zero for a refusal.
Admission :: struct {
	verdict:   policy.Admit_Verdict,
	decided:   bool,
	committed: bool,
	receipt:   i64,
	dead:      bool,
	position:  i64,
	repaired:  bool,
}

@(private)
Bridge_Context :: struct {
	req:       ^Admit_Request,
	cancelled: bool,
	calls:     int,
	verdict:   policy.Admit_Verdict,
}

@(private)
stored_row :: proc(r: es.Hook_Row) -> Stored_Row {
	return Stored_Row{found = r.found, dead = r.dead, kind = r.kind, time = r.time, digest = r.digest}
}

// Maps store facts to the policy input through the shared admit_facts.
@(private)
policy_facts :: proc(req: ^Admit_Request, f: es.Hook_Facts, cancelled: bool) -> policy.Admit_Facts {
	st := Stored_State {
		keys          = f.keys,
		key_quota     = f.key_quota,
		outcomes      = f.outcomes,
		outcome_quota = f.outcome_quota,
		cursor        = f.cursor,
		next_position = f.next_position,
		unsettled     = f.unsettled,
		intake_seq    = f.intake_seq,
	}
	return admit_facts(req, stored_row(f.replay), stored_row(f.relay), st, cancelled || f.cancelled)
}

// Maps a policy verdict to a store decision using only the policy effects.
// The store checks the result again against its own constraints.
@(private)
store_decision :: proc(v: policy.Admit_Verdict, f: es.Hook_Facts) -> es.Hook_Decision {
	d := es.Hook_Decision {
		code = u8(v),
	}
	fx := policy.admit_effects(v)
	switch {
	case fx.new_pending == 1:
		d.apply = true
		d.mutation = es.Hook_Mutation {
			bind_source = f.binding == .Unbound,
			key         = .Original,
			intake      = .Pending,
			seq         = f.intake_seq + 1,
			position    = f.next_position,
		}
	case fx.new_dead == 1:
		d.apply = true
		d.mutation = es.Hook_Mutation {
			bind_source = f.binding == .Unbound,
			key         = .Original,
			intake      = .Dead,
			seq         = f.intake_seq + 1,
		}
	case fx.new_keys == 1:
		d.apply = true
		d.mutation = es.Hook_Mutation {
			key = .Alias,
		}
	case:
		#partial switch v {
		case .Duplicate, .Duplicate_Dead:
			d.resolve = .Replay
		}
	}
	return d
}

// The one procedure handed to the store. It matches es.Hook_Decide.
@(private)
bridge_decide :: proc(ctx: rawptr, _: es.Hook_Request, facts: es.Hook_Facts) -> es.Hook_Decision {
	bc := (^Bridge_Context)(ctx)
	if bc == nil || bc.req == nil {
		return es.Hook_Decision{code = u8(policy.Admit_Verdict.Invalid)}
	}
	bc.calls += 1
	bc.verdict = policy.admit_decide(policy_facts(bc.req, facts, bc.cancelled))
	return store_decision(bc.verdict, facts)
}

@(private)
store_request :: proc(req: ^Admit_Request, instance: string, limits: Limits) -> es.Hook_Request {
	return es.Hook_Request {
		instance = instance,
		source = req.source,
		scope = req.scope,
		kind = req.kind,
		profile = u8(req.profile),
		fingerprint = req.fingerprint,
		replay_key = req.replay_key,
		relay_id = req.relay_id,
		time = req.time,
		digest = req.digest,
		supported = req.kind_supported,
		payload = req.payload,
		key_quota = limits.key_quota,
		outcome_quota = limits.outcome_quota,
	}
}

// Admits one verified record into the store at root. The Admit_Request comes
// from admit_request and borrows its Record, which the caller keeps alive and
// destroys after this call returns. The request instance is the store instance.
// cancelled is the host cancellation observed just before the call. The store
// also reads its own cancellation flag under the lock.
//
// budget is the host's exchange budget; the zero value is unbounded.
//
// A non nil error means the store refused or failed. Then no verdict outcome
// may be reported as committed. Use admission_status for the HTTP status.
store_admit :: proc(root: string, req: ^Admit_Request, limits: Limits, cancelled: bool, budget := es.Budget{}) -> (out: Admission, err: es.Error) {
	if req == nil || limits.key_quota < 1 || limits.outcome_quota < 1 {
		return {}, .Invalid_Input
	}
	bc := Bridge_Context {
		req       = req,
		cancelled = cancelled,
	}
	res, serr := es.hook_admit(root, store_request(req, req.instance, limits), bridge_decide, &bc, budget)
	if serr != .None {
		return {}, serr
	}
	// The store must have called the procedure exactly once on success.
	if bc.calls != 1 || u8(bc.verdict) != res.code {
		return {}, .Corrupt
	}
	return Admission {
			verdict = bc.verdict,
			decided = true,
			committed = res.applied,
			receipt = res.receipt,
			dead = res.dead,
			position = res.position,
			repaired = res.repaired,
		},
		.None
}

// HTTP status for one admission. A store error maps by cause. Conflict is a
// binding or key collision. Everything else is unavailable or uncertain
// storage, so the caller must expect a fresh authenticated retry to look up.
admission_status :: proc(out: Admission, err: es.Error) -> policy.Status {
	if err == .None {
		return policy.admit_status(out.verdict)
	}
	#partial switch err {
	case .Conflict:
		return .Conflict
	case .Expired:
		return .Timeout
	}
	return .Unavailable
}
