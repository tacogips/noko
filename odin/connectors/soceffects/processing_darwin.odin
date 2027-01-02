package soc_effects

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import transport "../transport"

@(private)
processing_plan_valid :: proc(plan: ^Plan) -> bool {
	if len(plan.processing) == 0 {
		return plan.materialize != nil && plan.materialize_prefix == nil &&
		       plan.build_check == nil && plan.match_check == nil && plan.check_delay == nil
	}
	if plan.access.family != .X || plan.materialize != nil || plan.materialize_prefix == nil ||
	   plan.build_check == nil || plan.match_check == nil || len(plan.processing) > 4 ||
	   plan.previous != {} {return false}
	// Only attached posts and DM creates use the X processing chain.
	dm := plan.access.operation == 44 || plan.access.operation == 45 || plan.access.operation == 46
	standalone := plan.access.operation == 54
	if standalone && (len(plan.phases) != 1 || len(plan.processing) != 1) {return false}
	if !standalone && !dm && plan.access.operation != 18 && plan.access.operation != 19 &&
	   plan.access.operation != 20 {return false}
	ceiling := (60 if dm else 5) * time.Second
	last: u32
	for step in plan.processing {
		if step.ordinal <= last ||
		   (!standalone && (step.ordinal < 3 || step.ordinal >= u32(len(plan.phases)))) ||
		   (standalone && step.ordinal != 1) || plan.phases[step.ordinal-1].inspect ||
		   (!standalone && plan.phases[step.ordinal-1].mode != .From_Predecessor) ||
		   !valid_access(step.status) || step.status.family != .X || step.status.operation != 78 ||
		   step.status.generation != plan.access.generation || step.polls == 0 || step.polls > 10 ||
		   step.initial_delay < time.Second || step.initial_delay > step.max_delay ||
		   step.max_delay > ceiling {return false}
		if !host_allowed(.X, step.authority) &&
		   (step.authority != X_LEGACY_UPLOAD_HOST || dm || standalone) {return false}
		last = step.ordinal
	}
	return true
}

@(private)
processing_step :: proc(plan: ^Plan, ordinal: u32) -> (Processing_Step, bool) {
	for step in plan.processing {
		if step.ordinal == ordinal {return step, true}
	}
	return {}, false
}

@(private)
resolution_parent :: proc(claim, receipt: ^Record) -> Digest {
	if processing_chain(claim) && receipt.tag != {} && receipt.category == .Pending {
		return receipt.tag
	}
	return claim.tag
}

@(private)
resolution_matches :: proc(claim, receipt, resolution: ^Record) -> bool {
	parent := resolution_parent(claim, receipt)
	return matches_child(claim, resolution, parent) &&
		(resolution.category == .Complete || resolution.category == .Unsent) &&
		resolution.evidence != {} &&
		(parent == claim.tag || correlation(receipt) != "" &&
		 correlation(resolution) == correlation(receipt) && resolution.acknowledged == receipt.acknowledged)
}

@(private)
write_resolution :: proc(ctx: ^Context, auth: Authorization, claim, receipt: ^Record,
                         matched: Receipt) -> (Record, Category) {
	if !safe_id(matched.correlation) {return {}, .Invalid}
	auth := auth
	auth.purpose, auth.point = auth.point, .Publish
	if !allowed(ctx, auth) {return {}, .Denied}
	if !cut_resolution(ctx, claim, .Before_Resolution) {return {}, .Unknown}
	record := child(claim, .Resolution, u32(claim.ordinal), resolution_parent(claim, receipt))
	record.wire = claim.wire
	put_receipt(&record, matched)
	if !resolution_matches(claim, receipt, &record) {return {}, .Invalid}
	authenticate(ctx, &record)
	if !anchor(ctx, .Reconcile, &record) ||
	   record_create(ctx, record_leaf(claim.id, .Resolution, u32(claim.ordinal)), &record) != .Durable ||
	   !cut_resolution(ctx, claim, .After_Resolution) {return {}, .Unknown}
	if !allowed(ctx, auth) {return {}, .Denied}
	return record, .Complete
}

@(private)
cut_resolution :: proc(ctx: ^Context, claim: ^Record, at: Fault) -> bool {
	return !processing_chain(claim) || cut(ctx, at, u32(claim.ordinal))
}

@(private)
poll_leaf :: proc(receipt: ^Record, attempt: u8) -> Leaf {
	leaf := record_leaf(receipt.id, .Processing_Poll, u32(receipt.ordinal))
	leaf[52], leaf[53] = '-', '0' + attempt - 1
	return leaf
}

@(private)
poll_evidence :: proc(receipt: ^Record, attempt: u8) -> Digest {
	h: hash.Context
	hash.init(&h, .SHA256)
	text_frame(&h, "noko.social.x.processing-poll.v2")
	frame(&h, receipt.tag[:])
	number_frame(&h, u64(attempt))
	return finish(&h)
}

@(private)
charge_poll :: proc(ctx: ^Context, claim, receipt: ^Record, maximum: u8) -> (charged, intact: bool) {
	first_missing: u8
	for attempt in u8(1) ..= maximum {
		mark, seen := record_read(ctx, poll_leaf(receipt, attempt), .Processing_Poll)
		if seen == .Missing {
			if first_missing == 0 {first_missing = attempt}
			continue
		}
		if first_missing != 0 || seen != .Verified || !matches_child(claim, &mark, receipt.tag) ||
		   mark.category != .Pending || mark.evidence != poll_evidence(receipt, attempt) ||
		   mark.acknowledged != receipt.acknowledged || correlation(&mark) != correlation(receipt) {
			return false, false
		}
	}
	if first_missing == 0 {return false, true}
	record := child(claim, .Processing_Poll, u32(claim.ordinal), receipt.tag)
	record.wire = claim.wire
	put_receipt(&record, {.Pending, correlation(receipt), poll_evidence(receipt, first_missing), u64(receipt.acknowledged)})
	return record_create(ctx, poll_leaf(receipt, first_missing), &record) == .Durable, true
}

@(private)
check_exchange :: proc(ctx: ^Context, auth: Authorization, wire: ^Wire,
                        allocator: mem.Allocator, client: ^Session, reply: ^Response,
                        paired: ^Authorization = nil) -> (Authorization, bool) {
	digest, valid := wire_digest(wire)
	if !valid {return {}, false}
	failure: transport.Failure
	reply^, failure, _ = exchange(ctx, auth, wire, digest, allocator, client, paired = paired)
	auth := auth
	auth.http_authority, auth.http_target, auth.method, auth.wire = wire.authority, wire.target, wire.method, digest
	auth.x_upload = wire.x_upload
	return auth, failure.code == .None && allowed(ctx, auth) && reply.status >= 200 && reply.status < 300
}

// Called only with the original intent submission lock held. Recovery uses
// the same reader/writer but never receives a successor capability.
@(private)
processing_check :: proc(ctx: ^Context, plan: ^Plan, ordinal: u32,
                         consumed, claim, receipt: ^Record, pending: Outcome,
                         a: mem.Allocator) -> (Outcome, Digest) {
	return processing_locked(ctx, plan, ordinal, consumed, claim, receipt, pending, .Apply, a)
}

@(private)
processing_locked :: proc(ctx: ^Context, plan: ^Plan, ordinal: u32,
                          consumed, claim, receipt: ^Record, pending: Outcome,
                          primary_point: Point, a: mem.Allocator) -> (Outcome, Digest) {
	pending := pending
	step, found := processing_step(plan, ordinal)
	digest, sealed := plan_digest(plan)
	if !found || !sealed || digest != consumed.plan || !processing_chain(consumed) ||
	   !related(consumed, claim) || consumed.launch != claim.launch || claim.ordinal != u32le(ordinal) ||
	   !matches_child(claim, receipt, claim.tag) || receipt.category != .Pending ||
	   pending.category != .Pending || !pending.durable || pending.intent != consumed.id ||
	   pending.phase != ordinal || pending.confirmed != ordinal-1 ||
	   !x_media_id(correlation(receipt)) {
		pending.category, pending.durable = .Unknown, false
		return pending, {}
	}

	primary := Authorization{point = primary_point, access = plan.access, intent = claim.id,
	                         phase = ordinal, launch = claim.launch}
	auth := primary
	auth.point, auth.access = .Reconcile, step.status
	delay := step.initial_delay
	if pending.poll_after != 0 {delay = clamp(pending.poll_after, time.Second, step.max_delay)}
	for _ in 0 ..< step.polls {
		if !allowed(ctx, primary) || !allowed(ctx, auth) || !wait_live(ctx, delay) {break}
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, a, a)
		defer mem.dynamic_arena_destroy(&arena)
		scratch := mem.dynamic_arena_allocator(&arena)
		id := correlation(receipt)
		wire, built := plan.build_check(plan.user, step, id, scratch)
		if !built || !processing_wire(&wire, step.authority, id) || !allowed(ctx, primary) ||
		   !allowed(ctx, auth) {break}
		charged, intact := charge_poll(ctx, claim, receipt, step.polls)
		if !intact {pending.category = .Unknown; pending.durable = false; return pending, {}}
		if !charged {break}
		client: Session
		defer transport.client_close(&client.client)
		reply: Response
		defer transport.response_destroy(&reply)
		checked, read := check_exchange(ctx, auth, &wire, a, &client, &reply, &primary)
		if !read || !allowed(ctx, primary) {break}
		verdict, matched, next := plan.match_check(plan.user, &pending, &reply, scratch)
		if matched.correlation != id || matched.evidence == {} {break}
		if verdict == .Pending {
			delay = clamp(next, time.Second, step.max_delay) if next != 0 else time.Second
			continue
		}
		if verdict != .Effect && verdict != .No_Effect {break}
		matched.category = .Complete if verdict == .Effect else .Unsent
		matched.acknowledged = pending.acknowledged
		resolution, saved := write_resolution(ctx, checked, claim, receipt, matched)
		if saved != .Complete || !allowed(ctx, primary) {break}
		out := receipt_progress(&resolution, pending)
		return out, resolution.tag if out.category == .Complete && primary_point == .Apply else {}
	}
	return pending, {}
}

@(private)
processing_wire :: proc(wire: ^Wire, authority, id: string) -> bool {
	if wire.method != .GET || wire.authority != authority || wire.correlation != id ||
	   wire.file != nil || len(wire.body) != 0 || wire.streamed || wire.sealed_target != nil ||
	   wire.transient_attempts > 1 || wire.credential == nil ||
	   wire.limits.body == 0 || wire.limits.body > 1024*1024 {return false}
	if authority == X_LEGACY_UPLOAD_HOST {
		return wire.x_upload == .Status && x_legacy_upload_shape(wire)
	}
	prefix :: "/2/media/upload?media_id="
	return strings.has_prefix(wire.target, prefix) && wire.target[len(prefix):] == id && wire.x_upload == .Invalid
}

// Explicit read-only recovery. The caller rebuilds the exact committed plan
// and original bindings. This path can resolve an ordinal, never submit one.
reconcile_processing :: proc(ctx: ^Context, plan: ^Plan, id: Intent_ID,
                             out: []u8, allocator: mem.Allocator) -> (int, Outcome) {
	digest, valid := plan_digest(plan)
	if !valid || len(plan.processing) == 0 || id == {} ||
	   !allowed(ctx, {point = .Reconcile, access = plan.access, intent = id}) {
		return show(out, {category = .Denied})
	}
	preview, seen := record_read(ctx, record_leaf(id, .Preview), .Preview)
	if seen != .Verified || preview.id != id || !processing_chain(&preview) || preview.plan != digest ||
	   !belongs(&preview, plan.access) {return show(out, {category = .Denied})}
	lock := submission_lock(ctx, id)
	if lock < 0 {return show(out, {category = .Unknown, intent = id})}
	progress := reopen(ctx, &preview)
	result := progress.out
	if progress.reconcilable && result.category == .Pending {
		checked, _ := processing_locked(ctx, plan, result.phase, &progress.consumed,
		                                &progress.claim, &progress.receipt, result, .Reconcile, allocator)
		result = reopen(ctx, &preview).out
		if checked.category == .Unknown {result = checked}
	}
	if posix.close(lock) != .OK {return show(out, {category = .Unknown, intent = id})}
	if !allowed(ctx, {point = .Reconcile, access = plan.access, intent = id}) {
		return show(out, {category = .Denied})
	}
	return show(out, result)
}
