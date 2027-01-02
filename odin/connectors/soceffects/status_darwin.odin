package soc_effects

import "core:fmt"
import "core:mem"
import store "../intentstore"
import "core:time"
import transport "../transport"

@(private)
Progress :: struct {
	out: Outcome,
	consumed, claim, receipt: Record,
	resolved, reconcilable: bool,
}

status :: proc(ctx: ^Context, access: Access, id: Intent_ID,
               out: []u8, allocator: mem.Allocator) -> (int, Outcome) {
	when store.RACE_AUDIT {
		scope := store.race_begin(.Effects_Status)
		defer store.race_end(scope, 0)
	}
	_ = allocator
	auth := Authorization{point = .Status, access = access, intent = id}
	if id == {} || !allowed(ctx, auth) {return show(out, {category = .Denied})}
	preview, valid := record_read(ctx, record_leaf(id, .Preview), .Preview)
	if valid != .Verified || !race_predicate(11, preview.id == id) || !race_predicate(12, belongs(&preview, access)) {return show(out, {category = .Denied})}
	progress := reopen(ctx, &preview)
	if !allowed(ctx, auth) {return show(out, {category = .Denied})}
	return show(out, progress.out)
}

@(private)
reopen :: proc(ctx: ^Context, preview: ^Record) -> Progress {
	when store.RACE_AUDIT {
		scope := store.race_begin(.Reopen)
		defer store.race_end(scope, 0)
		store.race_value(.Tag, preview.tag[:])
	}
	id := preview.id
	progress := Progress{out = {category = .Unknown, intent = id}}
	consumed, consumption := record_read(ctx, record_leaf(id, .Consumed), .Consumed)
	if consumption == .Missing {
		action, action_state := record_read(ctx, action_leaf(preview), .Action)
		if action_state == .Missing || (action_state == .Verified && action.id != id) {
			progress.out.category = .Unsent
		}
		return progress
	}
	if consumption != .Verified || !race_predicate(13, related(preview, &consumed)) || !race_predicate(14, consumed.parent == preview.tag) ||
	   !anchor(ctx, .Recover, &consumed) {return progress}
	action, action_state := record_read(ctx, action_leaf(&consumed), .Action)
	if action_state != .Verified || !race_predicate(15, related(&consumed, &action)) || !race_predicate(16, action.parent == consumed.tag) ||
	   !race_predicate(17, action.launch == consumed.launch) || !race_predicate(18, preview.phases != 0 && preview.phases <= MAX_PHASES) {return progress}

	progress.consumed = consumed
	parent := consumed.tag
	for ordinal in u32(1) ..= u32(preview.phases) {
		if !live(ctx) {
			if progress.out.category == .Complete {progress.out.category = .Partial}
			return progress
		}
		progress.out.phase = ordinal
		progress.out.category = .Unknown
		progress.out.durable = false
		progress.claim, progress.receipt = {}, {}
		progress.resolved, progress.reconcilable = false, false
		claim, claim_state := record_read(ctx, record_leaf(id, .Claim, ordinal), .Claim)
		if claim_state == .Missing {
			if ordinal > 1 {progress.out.category = .Partial}
			return progress
		}
		if claim_state != .Verified || !race_predicate(19, related(&consumed, &claim), ordinal) || !race_predicate(20, claim.launch == consumed.launch, ordinal) ||
		   !race_predicate(21, claim.ordinal == u32le(ordinal), ordinal) || !race_predicate(22, claim.parent == parent, ordinal) ||
		   !race_predicate(23, claim.wire != {}, ordinal) {return progress}
		progress.claim = claim
		progress.out.correlation, progress.out.correlation_len = claim.correlation, u16(claim.correlation_len)

		receipt, receipt_state := record_read(ctx, record_leaf(id, .Receipt, ordinal), .Receipt)
		if receipt_state == .Invalid {return progress}
		if receipt_state == .Verified {
			if !race_predicate(24, matches_child(&claim, &receipt, claim.tag), ordinal) ||
			   (processing_chain(&claim) &&
			    (receipt.category == .Pending && (!x_media_id(correlation(&receipt)) ||
			     u64(receipt.acknowledged) != progress.out.acknowledged) ||
			     receipt.category == .Complete && u64(receipt.acknowledged) < progress.out.acknowledged)) {return progress}
			if processing_chain(&claim) && receipt.category == .Complete {
				_, duplicate := record_read(ctx, record_leaf(id, .Resolution, ordinal), .Resolution)
				if duplicate != .Missing {return progress}
			}
			progress.receipt = receipt
			progress.out = receipt_progress(&receipt, progress.out)
			if receipt.category == .Complete {
				parent = receipt.tag
				continue
			}
			if receipt.category != .Pending && receipt.category != .Unknown && receipt.category != .Unsent {
				return progress
			}
		}
		resolution, resolution_state := record_read(ctx, record_leaf(id, .Resolution, ordinal), .Resolution)
		if resolution_state == .Missing {
			progress.reconcilable = true
			return progress
		}
		if resolution_state == .Verified && resolution_matches(&claim, &receipt, &resolution) {
			progress.resolved = true
			progress.out = receipt_progress(&resolution, progress.out)
			if resolution.category == .Complete && resolution_parent(&claim, &receipt) == receipt.tag {
				parent = resolution.tag
				continue
			}
			if resolution.category == .Complete && ordinal < u32(preview.phases) {progress.out.category = .Partial}
		} else if processing_chain(&claim) {
			progress.out.category = .Unknown
			progress.out.durable = false
		}
		return progress
	}
	return progress
}

@(private)
matches_child :: proc(claim, reply: ^Record, parent: Digest) -> bool {
	return related(claim, reply) && reply.ordinal == claim.ordinal &&
		reply.wire == claim.wire && reply.launch == claim.launch && reply.parent == parent &&
		reply.category >= .Unsent && reply.category <= .Unknown &&
		(reply.category == .Unsent || reply.category == .Unknown || reply.evidence != {}) &&
		(claim.correlation_len == 0 || correlation(claim) == correlation(reply))
}

@(private)
receipt_progress :: proc(receipt: ^Record, previous: Outcome) -> Outcome {
	count := previous.confirmed
	if receipt.category == .Complete {count += 1}
	out := outcome(receipt, count, true)
	out.acknowledged = max(out.acknowledged, previous.acknowledged)
	return out
}

reconcile :: proc(ctx: ^Context, access: Access, id: Intent_ID, wire: ^Wire,
                  match: Reconcile_Match, out: []u8, allocator: mem.Allocator) -> (int, Outcome) {
	auth := Authorization{point = .Reconcile, access = access, intent = id}
	if id == {} || match == nil || wire == nil || wire.file != nil || !read_method(wire.method) ||
	   !allowed(ctx, auth) {return show(out, {category = .Denied})}
	preview, valid := record_read(ctx, record_leaf(id, .Preview), .Preview)
	if valid != .Verified || preview.id != id || !belongs(&preview, access) {
		return show(out, {category = .Denied})
	}
	// No verifier may certify an absence while this intent can still send.
	lock := submission_lock(ctx, id)
	if lock < 0 {return show(out, {category = .Unknown, intent = id})}
	result := reconcile_locked(ctx, auth, &preview, wire, match, allocator)
	if race_close(lock) != .OK {return show(out, {category = .Unknown, intent = id})}
	return show(out, result)
}

@(private)
reconcile_locked :: proc(ctx: ^Context, auth: Authorization, preview: ^Record, wire: ^Wire,
                         match: Reconcile_Match, allocator: mem.Allocator) -> Outcome {
	auth := auth
	progress := reopen(ctx, preview)
	if !progress.reconcilable || progress.claim.tag == {} || progress.resolved || progress.out.correlation_len == 0 ||
	   (processing_chain(preview) && (progress.out.category == .Pending ||
	    auth.access.rights != preview.rights || auth.access.generation != preview.generation ||
	    wire.method != .GET || wire.x_upload != .Invalid)) ||
	   (progress.out.category != .Pending && progress.out.category != .Unknown && progress.out.category != .Unsent) {
		return progress.out
	}
	correlation := string(progress.out.correlation[:progress.out.correlation_len])
	if wire.correlation != correlation {return {category = .Denied}}
	auth.phase = progress.out.phase
	if _, canonical := wire_digest(wire); !canonical {return {category = .Invalid}}
	client: Session
	defer transport.client_close(&client.client)
	reply: Response
	defer transport.response_destroy(&reply)
	checked, read := check_exchange(ctx, auth, wire, allocator, &client, &reply)
	if !read {
		return progress.out
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	verdict, matched := match(ctx.user, &progress.out, &reply, mem.dynamic_arena_allocator(&arena))
	if (verdict != .Effect && verdict != .No_Effect) || matched.evidence == {} ||
	   matched.correlation != correlation || !safe_id(matched.correlation) {return progress.out}
	matched.category = .Complete if verdict == .Effect else .Unsent
	if !processing_chain(preview) {checked = auth}
	_, saved := write_resolution(ctx, checked, &progress.claim, &progress.receipt, matched)
	if saved == .Denied {return {category = .Denied}}
	if saved != .Complete {return progress.out}
	return reopen(ctx, preview).out
}

@(private)
show :: proc(out: []u8, result: Outcome) -> (int, Outcome) {
	when store.RACE_AUDIT {
		store.race_point(.Show, i64(result.category), {
			0 = i64(result.phase), 1 = i64(result.confirmed),
			2 = i64(result.acknowledged), 3 = i64(result.durable),
		})
	}
	code := 1
	#partial switch result.category {
	case .Complete: code = 0
	case .Invalid, .Denied: code = 2
	}
	if out != nil {
		scratch: [256]u8
		text := fmt.bprintf(scratch[:], "{{\"category\":\"%v\",\"phase\":%d,\"confirmed\":%d,\"acknowledged\":%d,\"durable\":%v}}\n",
			result.category, result.phase, result.confirmed, result.acknowledged, result.durable)
		if len(text) > len(out) {return 1, result}
		result := result
		result.written = copy(out, text)
		return code, result
	}
	return code, result
}

// Polls through the same read-only reconciliation entry point with fresh
// status rights at every iteration. Exhaustion preserves pending or unknown.
poll_status :: proc(ctx: ^Context, access: Access, id: Intent_ID, wire: ^Wire,
                    match: Reconcile_Match, polls: int, delay: time.Duration,
                    out: []u8, allocator: mem.Allocator) -> (int, Outcome) {
	if polls < 1 || polls > 10 || delay < time.Second || delay > 60*time.Second {
		return show(out, {category = .Invalid})
	}
	_, result := status(ctx, access, id, nil, allocator)
	for _ in 0 ..< polls {
		if result.category != .Pending && result.category != .Unknown {break}
		if !wait_live(ctx, delay) {break}
		_, result = reconcile(ctx, access, id, wire, match, nil, allocator)
	}
	return show(out, result)
}
