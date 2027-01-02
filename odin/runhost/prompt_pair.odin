package runhost

// The pairing of one runstate transition with its receipt. Live preflight and
// reopen call prompt_pair with the same prior history. Live passes observed
// facts. Replay passes the facts stored in the receipt and then requires the
// complete derived receipt to equal the stored one. Expected requests are
// rebuilt from the transition, the prior attempts and those facts only. No IO.

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import "core:crypto/sha2"

#assert(u8(rc.Op.None) == st.PROMPT_OP_NONE && u8(rc.Op.Claim) == st.PROMPT_OP_CLAIM)
#assert(u8(rc.Op.Retry) == st.PROMPT_OP_RETRY && u8(rc.Op.Start) == st.PROMPT_OP_START)
#assert(u8(rc.Op.Progress) == st.PROMPT_OP_PROGRESS && u8(rc.Op.Complete) == st.PROMPT_OP_COMPLETE)
#assert(u8(rc.Effects_State.Unknown) == st.PROMPT_EFFECTS_UNKNOWN)
#assert(u8(rc.Effects_State.None_Outstanding) == st.PROMPT_EFFECTS_NONE)
#assert(u8(rc.Effects_State.Reconciled) == st.PROMPT_EFFECTS_RECONCILED)
#assert(st.PROMPT_MAX_REVISION <= rs.MAX_REVISION)

PROMPT_INTENT_PREFIX :: "noko-prompt-admission-v1/intent"

Prompt_Deny :: enum u8 {None, Unsupported, Engine, Facts, Repair, Reference, Authority}

@(private)
prompt_hash_u64 :: proc(ctx: ^sha2.Context_256, v: u64) {
	buf: [8]u8
	put_le(buf[:], v)
	sha2.update(ctx, buf[:])
}

@(private)
prompt_hash_key :: proc(ctx: ^sha2.Context_256, key: rs.Key) {
	buf := result_hash_input(key, {})
	sha2.update(ctx, buf[:])
}

// One-use reference derived from a committed intent under its own domain.
@(private)
prompt_ref :: proc(domain: string, seed: st.Digest) -> u64 {
	value := seed
	d := sha256_parts(transmute([]u8)domain, value[:])
	return prompt_le(d[:8])
}

// Everything the one repair authorizes, frozen before any reference exists.
@(private)
prompt_intent :: proc(p: ^Prompt_Policy, record: ^rs.Record, chain: ^st.Prompt_Chain, successor: rs.Key, f: st.Prompt_Observed, limit: u32) -> (out: st.Digest) {
	body, assembly, frame, supplied := f.body, f.assembly, f.frame, f.supplied_grant
	grant := p.grant
	policy := rc.policy_digest(p.recovery)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string(PROMPT_INTENT_PREFIX))
	prompt_hash_u64(&ctx, p.header.identity.run_id)
	prompt_hash_u64(&ctx, f.retry_id)
	prompt_hash_u64(&ctx, record.expected)
	prompt_hash_key(&ctx, chain.parent)
	prompt_hash_key(&ctx, successor)
	prompt_hash_u64(&ctx, u64(chain.rejection))
	sha2.update(&ctx, body[:])
	sha2.update(&ctx, assembly[:])
	sha2.update(&ctx, frame[:])
	prompt_hash_u64(&ctx, f.input_rev)
	prompt_hash_u64(&ctx, f.frame_bytes)
	sha2.update(&ctx, grant[:])
	sha2.update(&ctx, supplied[:])
	prompt_hash_u64(&ctx, PROMPT_ROUTE)
	sha2.update(&ctx, policy[:])
	prompt_hash_u64(&ctx, f.consent ? 1 : 0)
	prompt_hash_u64(&ctx, u64(f.renewal))
	prompt_hash_u64(&ctx, u64(limit))
	sha2.final(&ctx, out[:])
	return
}

@(private)
prompt_attempt :: proc(e: ^rc.Engine, key: rs.Key) -> (attempt: rc.Attempt, ok: bool) {
	for i in 0 ..< int(e.attempt_n) {
		if e.attempts[i].key == key {return e.attempts[i], true}
	}
	return {}, false
}

@(private)
prompt_measured :: proc(f: st.Prompt_Observed) -> bool {
	return f.body != (st.Digest{}) && f.assembly != (st.Digest{}) && f.frame != (st.Digest{}) &&
	       f.input_rev != 0 && f.frame_bytes != 0
}

@(private)
prompt_copy_measure :: proc(r: ^st.Prompt_Receipt, f: st.Prompt_Observed) {
	r.body, r.assembly, r.frame = f.body, f.assembly, f.frame
	r.input_rev, r.frame_bytes = f.input_rev, f.frame_bytes
}

@(private)
prompt_view_of :: proc(p: ^Prompt_Policy, w: ^rs.Workspace) -> rc.View {
	return {
		identity = p.header.identity, head_revision = w.revision, route = PROMPT_ROUTE,
		sched = &w.scheduler, active = w.active[:w.active_n],
	}
}

// Run one recovery request on scratch and record its exact outcome and image.
@(private)
prompt_engine_step :: proc(p: ^Prompt_Policy, cur, next: ^rc.Engine, image: []u8, prior: ^rs.Workspace, now_ms: u64, request: rc.Request, r: ^st.Prompt_Receipt) -> Prompt_Deny {
	if cur.revision != r.engine_before {return .Engine}
	view := prompt_view_of(p, prior)
	res := rc.prepare(cur, next, cur.revision, &view, {now_ms = now_ms}, request)
	if res.status != .Applied || !res.committed {return .Engine}
	n, commitment, exported := rc.export(next, image)
	if !exported {return .Engine}
	a := request.auth
	r.request = {
		id = request.id, op = u8(request.op), key = request.key, parent = request.parent, seq = request.seq,
		input_rev = request.input_rev, final_bytes = request.final_bytes, outcome = u8(request.outcome),
		progress = u8(request.progress),
		auth = {
			request = a.request, key = a.key, input_rev = a.input_rev, route = a.route, revision = a.revision,
			grant_ref = a.grant_ref, charge_ref = a.charge_ref, units = a.units, limit = a.limit,
		},
	}
	r.request_digest = st.prompt_request_digest(r.request)
	r.status, r.reason = u8(res.status), u8(res.reason)
	r.effect = {
		kind = u8(res.effect.kind), mode = u8(res.effect.mode), key = res.effect.key,
		input_rev = res.effect.input_rev, final_bytes = res.effect.final_bytes,
	}
	after, found := prompt_attempt(next, request.key)
	if !found {return .Engine}
	r.launches = after.launches
	r.engine_after = next.revision
	r.engine_head = next.head
	r.image = commitment
	r.image_size = u32(n)
	return .None
}

// The one repair: the pure admission decision, then a preflight of the Retry
// claim against the scratch reservation.
@(private)
prompt_pair_repair :: proc(p: ^Prompt_Policy, cur, next: ^rc.Engine, prior, after: ^rs.Workspace, record: ^rs.Record, chain: ^st.Prompt_Chain, f: st.Prompt_Observed, r: ^st.Prompt_Receipt) -> (Prompt_Deny, rp.Repair_Deny) {
	if !chain.parked || chain.retried || record.event.key != chain.parent || record.issued_count != 1 {
		return .Unsupported, .None
	}
	parent, found := prompt_attempt(cur, chain.parent)
	if !found {return .Engine, .None}
	if f.retry_id == 0 || f.retry_head != record.expected || f.boot != p.boot || f.frame == (st.Digest{}) {
		return .Facts, .None
	}
	refused := chain.rejection == .Provider_Refusal
	successor := record.issued[0]
	room := prior.revision + 2 + rc.SETTLE_RESERVE <= st.PROMPT_MAX_REVISION &&
	        cur.attempt_n < rc.MAX_ATTEMPTS && cur.receipt_n + rc.SETTLE_RESERVE <= rc.MAX_REQUESTS
	rejection := rp.Rejection.Local_Overflow
	if refused {rejection = .Provider_Refusal}
	decision := rp.admit_repair(
		{
			rejection = rejection, stop_refused = refused,
			launches = parent.launches, effects = .None_Outstanding, cleanup_done = refused,
			terminal_evidence = refused, body = chain.body, assembly = chain.assembly,
			input_rev = chain.input_rev, frame_bytes = chain.frame_bytes,
		},
		{body = f.body, assembly = f.assembly, input_rev = f.input_rev, frame_bytes = f.frame_bytes},
		{
			bound_grant = p.grant, supplied_grant = f.supplied_grant, consent = f.consent,
			owner_ok = f.owner_ok, revoked = f.revoked, cancelled = f.cancelled, expired = f.expired,
		},
		{
			final_limit = p.recovery.final_limit, scheduler_used = u64(prior.scheduler.used),
			monitor_charged = chain.charged, step_limit = p.header.limit,
			step_ceiling = p.anchor.step_ceiling, renewed_limit = f.renewal,
			scheduler_stopped = prior.scheduler.cause == .Step_Limit,
			allowance_used = cur.allowance_used, max_replacements = p.recovery.max_replacements,
			attempt = prior.highest_attempt, max_attempts = u64(p.header.limit) + rs.MAX_REPLACEMENTS,
			revision_room = room,
		},
	)
	if decision.deny != .None {return .Repair, decision.deny}
	intent := prompt_intent(p, record, chain, successor, f, decision.charge_limit)
	grant_ref := prompt_ref("grant-ref", intent)
	charge_ref := prompt_ref("charge-ref", intent)
	if grant_ref == 0 || charge_ref == 0 || grant_ref == charge_ref ||
	   grant_ref == chain.initial_grant_ref || grant_ref == chain.initial_charge_ref ||
	   charge_ref == chain.initial_grant_ref || charge_ref == chain.initial_charge_ref {
		return .Reference, .None
	}
	// Preflight only. The engine image of this record is the unchanged one.
	view := prompt_view_of(p, after)
	request := rc.Request{
		id = after.revision + 1, op = .Retry, key = successor, parent = chain.parent,
		input_rev = f.input_rev, final_bytes = f.frame_bytes,
		auth = {
			request = after.revision + 1, key = successor, input_rev = f.input_rev, route = PROMPT_ROUTE,
			revision = after.revision, grant_ref = grant_ref, charge_ref = charge_ref, units = 1,
			limit = decision.charge_limit,
		},
	}
	res := rc.prepare(cur, next, cur.revision, &view, {now_ms = record.now_ms}, request)
	if res.status != .Applied || res.effect.kind != .Launch {return .Engine, .None}

	r.kind = .Repair
	r.key = successor
	prompt_copy_measure(r, f)
	r.retry_id, r.retry_head = f.retry_id, f.retry_head
	r.consent, r.owner_ok, r.revoked, r.cancelled, r.expired = f.consent, f.owner_ok, f.revoked, f.cancelled, f.expired
	r.boot, r.supplied_grant, r.renewal = f.boot, f.supplied_grant, f.renewal
	r.parked_revision = chain.parked_revision
	r.parent, r.successor = chain.parent, successor
	r.intent = intent
	r.limit = decision.charge_limit
	r.scheduler_used, r.monitor_charged = u64(prior.scheduler.used), chain.charged
	r.grant_ref, r.charge_ref = grant_ref, charge_ref
	r.charge = 1
	return .None, .None
}

// Derive the complete receipt of one prepared transition. cur is the engine of
// the prior history and is never changed. next and image are scratch: they hold
// the successor state when engine_after differs from engine_before.
@(private)
prompt_pair :: proc(p: ^Prompt_Policy, plan: ^fr.Plan, cur, next: ^rc.Engine, image: []u8, prior, after: ^rs.Workspace, record: ^rs.Record, chain: ^st.Prompt_Chain, f: st.Prompt_Observed) -> (r: st.Prompt_Receipt, deny: Prompt_Deny, repair: rp.Repair_Deny) {
	op := record.event.op
	#partial switch op {
	case .Park, .Answer_True, .Answer_False, .Replace_Reserve:
		return {}, .Unsupported, .None
	case .Recover:
		// A takeover never rotates the agent attempt of this mode.
		if record.issued_count != 0 {return {}, .Unsupported, .None}
	}
	current := chain.retried ? chain.successor : chain.first
	r.kind = .Carry
	r.op = op
	r.cancel = op == .Stop && record.event.reason == .Cancel
	r.now_ms = record.now_ms
	r.key = current
	r.engine_before, r.engine_after, r.engine_head = chain.engine, chain.engine, chain.engine_head
	r.image, r.image_size = chain.image, chain.image_size
	key := record.event.key
	id := record.revision

	#partial switch op {
	case .Reserve:
		if chain.engine != 0 || record.issued_count != 1 ||
		   fr.plan_node_kind(plan, record.issued[0].ticket.step) != .Agent {return r, .None, .None}
		if rc.init(next, p.header, p.recovery, record.issued[0], prior.revision, record.now_ms) != .Ok {
			return {}, .Engine, .None
		}
		n, commitment, exported := rc.export(next, image)
		if !exported {return {}, .Engine, .None}
		r.kind = .Init
		r.key = record.issued[0]
		r.engine_after, r.engine_head = 1, prior.revision
		r.image, r.image_size = commitment, u32(n)

	case .Dispatch:
		if chain.engine != 0 && key == chain.first && !chain.claimed {
			if !prompt_measured(f) {return {}, .Facts, .None}
			request := rc.Request{id = id, op = .Claim, key = key, input_rev = f.input_rev, final_bytes = f.frame_bytes}
			// Above B the engine records a local overflow. No reference is used.
			if f.frame_bytes <= p.recovery.final_limit {
				seed := p.grant
				ctx: sha2.Context_256
				sha2.init_256(&ctx)
				sha2.update(&ctx, seed[:])
				prompt_hash_u64(&ctx, p.header.identity.run_id)
				prompt_hash_u64(&ctx, id)
				sha2.final(&ctx, seed[:])
				request.auth = {
					request = id, key = key, input_rev = f.input_rev, route = PROMPT_ROUTE,
					revision = prior.revision, grant_ref = prompt_ref("initial-grant-ref", seed),
					charge_ref = prompt_ref("initial-charge-ref", seed), units = 1, limit = p.header.limit,
				}
			}
			r.kind = .Request
			r.key = key
			prompt_copy_measure(&r, f)
			if d := prompt_engine_step(p, cur, next, image, prior, record.now_ms, request, &r); d != .None {
				return {}, d, .None
			}
		} else if chain.retried && key == chain.successor {
			// The host measures again. Only the reserved input may be claimed.
			if !prompt_measured(f) || f.body != chain.retry_body || f.assembly != chain.retry_assembly ||
			   f.frame != chain.retry_frame || f.input_rev != chain.retry_input_rev ||
			   f.frame_bytes != chain.retry_frame_bytes || chain.dispatched {return {}, .Facts, .None}
			request := rc.Request{
				id = id, op = .Retry, key = key, parent = chain.parent,
				input_rev = f.input_rev, final_bytes = f.frame_bytes,
				auth = {
					request = id, key = key, input_rev = f.input_rev, route = PROMPT_ROUTE,
					revision = prior.revision, grant_ref = chain.retry_grant_ref,
					charge_ref = chain.retry_charge_ref, units = 1, limit = chain.retry_limit,
				},
			}
			r.kind = .Request
			r.key = key
			prompt_copy_measure(&r, f)
			if d := prompt_engine_step(p, cur, next, image, prior, record.now_ms, request, &r); d != .None {
				return {}, d, .None
			}
		}

	case .Progress:
		if chain.engine == 0 || key != current {return r, .None, .None}
		attempt, found := prompt_attempt(cur, key)
		if !found {return {}, .Engine, .None}
		request := rc.Request{id = id, key = key, seq = attempt.last_seq + 1}
		if attempt.launches == 0 {
			request.op = .Start
		} else {
			request.op = .Progress
			request.progress = .Output
		}
		r.kind = .Request
		r.key = key
		if d := prompt_engine_step(p, cur, next, image, prior, record.now_ms, request, &r); d != .None {
			return {}, d, .None
		}

	case .Complete:
		if chain.engine == 0 || key != current || !chain.claimed {return r, .None, .None}
		attempt, found := prompt_attempt(cur, key)
		if !found {return {}, .Engine, .None}
		success := record.event.outcome == .Success
		if attempt.launches == 0 || attempt.phase == .Closed {
			// A lost start or a local overflow can never be a success.
			if success {return {}, .Facts, .None}
			return r, .None, .None
		}
		outcome: rc.Outcome
		switch record.event.outcome {
		case .Success: outcome = .Success
		case .Failed:
			outcome = .Failed
			if f.stop_refused {outcome = .Refused}
		case .Internal, .Out_Of_Memory: outcome = .Internal
		case .Cancelled: outcome = .Cancelled
		case .Timeout: outcome = .Timeout
		case .Lost: return r, .None, .None
		case .None: return {}, .Unsupported, .None
		}
		r.kind = .Request
		r.key = key
		r.stop_refused = outcome == .Refused
		request := rc.Request{id = id, op = .Complete, key = key, seq = attempt.last_seq + 1, outcome = outcome}
		if d := prompt_engine_step(p, cur, next, image, prior, record.now_ms, request, &r); d != .None {
			return {}, d, .None
		}

	case .Prompt_Reject:
		if !chain.claimed || chain.parked || key != chain.first {return {}, .Unsupported, .None}
		attempt, found := prompt_attempt(cur, key)
		if !found {return {}, .Engine, .None}
		r.kind = .Park
		r.key = key
		if attempt.result == .Local_Overflow {
			r.rejection = .Local_Overflow
		} else {
			// Only a definitive, joined and cleaned refusal can park.
			if !f.stop_refused || !f.terminal_evidence || !f.exited || !f.joined || !f.retired ||
			   !f.cleanup_done || (f.effects != st.PROMPT_EFFECTS_NONE && f.effects != st.PROMPT_EFFECTS_RECONCILED) ||
			   attempt.launches != 1 {return {}, .Facts, .None}
			r.rejection = .Provider_Refusal
			r.stop_refused, r.terminal_evidence, r.exited = true, true, true
			r.joined, r.retired, r.cleanup_done = true, true, true
			r.effects = f.effects
			request := rc.Request{id = id, op = .Complete, key = key, seq = attempt.last_seq + 1, outcome = .Refused}
			if d := prompt_engine_step(p, cur, next, image, prior, record.now_ms, request, &r); d != .None {
				return {}, d, .None
			}
		}

	case .Prompt_Retry:
		d, why := prompt_pair_repair(p, cur, next, prior, after, record, chain, f, &r)
		if d != .None {return {}, d, why}
	}
	return r, .None, .None
}
