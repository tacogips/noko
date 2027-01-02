package soc_effects

import "core:fmt"
import "core:sys/posix"

// Broker-backed local adjudication for Meta Plan_Apply. The code is the
// review-specific exit status. The byte count is in result.out.written.
review :: proc(ctx: ^Context, access: Access, id: Intent_ID, proof: Proof_Source,
               out: []u8) -> (int, Review_Outcome) {
	if !meta_plan_apply(access) || id == {} || proof.bind == nil || proof.lookup == nil {
		return 2, {out = {category = .Invalid}}
	}
	auth := Authorization{point = .Reconcile, access = access, intent = id}
	if !allowed(ctx, auth) {return 3, {out = {category = .Denied}}}
	// Check ownership before creating a lock leaf. The locked path reads
	// the preview again before using any authenticated coordinates.
	preview, state := record_read(ctx, record_leaf(id, .Preview), .Preview)
	if state == .Missing || (state == .Verified && (preview.id != id || !belongs(&preview, access))) {
		return 3, {out = {category = .Denied}}
	}
	if state == .Invalid {return render_review(out, {out = {category = .Unknown, intent = id}})}
	lock := submission_lock(ctx, id)
	if lock < 0 {return render_review(out, {out = {category = .Unknown, intent = id}})}
	result := review_locked(ctx, auth, proof)
	if posix.close(lock) != .OK {return render_review(out, {out = {category = .Unknown, intent = id}})}
	return render_review(out, result)
}

@(private)
check_review_chain :: proc(ctx: ^Context, preview: ^Record, phase: ^Single_Phase) -> (Digest, bool) {
	if ctx.review_chain == nil || !live(ctx) {return {}, false}
	resolution, ok := ctx.review_chain(ctx.user, {
		intent = preview.id, plan = preview.plan, claim = phase.claim.tag,
		receipt = phase.receipt.tag, resolution = phase.resolution.tag,
	})
	if !ok || !live(ctx) ||
	   (phase.resolution.tag != {} && resolution != phase.resolution.tag) ||
	   (resolution != {} && phase.resolution.tag == {} && !unresolved_claim(phase)) {return {}, false}
	return resolution, true
}

@(private)
review_locked :: proc(ctx: ^Context, auth: Authorization, proof: Proof_Source) -> Review_Outcome {
	auth := auth
	denied := Review_Outcome{out = {category = .Denied}}
	unknown := Review_Outcome{out = {category = .Unknown, intent = auth.intent}}
	preview, state := record_read(ctx, record_leaf(auth.intent, .Preview), .Preview)
	if state == .Missing || (state == .Verified && (preview.id != auth.intent || !belongs(&preview, auth.access))) {
		return denied
	}
	if state != .Verified {return unknown}
	phase, intact := read_single_phase(ctx, &preview)
	if !intact {return unknown}
	if phase.claim.tag != {} {
		auth.phase, auth.launch, auth.wire = 1, phase.claim.launch, phase.claim.wire
		unknown.out.phase = 1
	}
	original := Access{preview.family, u16(preview.operation), preview.owner, preview.rights, preview.generation}
	if !allowed(ctx, auth) || !proof.bind(proof.user, original, preview.id, preview.plan, preview.previous) ||
	   !allowed(ctx, auth) {return denied}
	anchored, trusted := check_review_chain(ctx, &preview, &phase)
	if !allowed(ctx, auth) {return denied}
	if !trusted {return unknown}

	if !unresolved_claim(&phase) {return review_result(&preview, &phase)}

	attempt := attempt_of(&phase.claim)
	digest := attempt_digest(attempt)
	decision := proof.lookup(proof.user, attempt)
	if !allowed(ctx, auth) {return denied}
	evidence := decision_evidence(digest, decision.status, decision.audit)
	if decision.attempt != digest || evidence == {} || decision.evidence != evidence {
		return review_result(&preview, &phase) if anchored == {} else unknown
	}

	matched := Receipt{category = .Complete if decision.status == .Effect else .Unsent,
		correlation = correlation(&phase.claim), evidence = evidence}
	record := child(&phase.claim, .Resolution, 1, phase.claim.tag)
	record.wire = phase.claim.wire
	put_receipt(&record, matched)
	authenticate(ctx, &record)
	if anchored != {} && anchored != record.tag {return unknown}
	now, consistent := read_single_phase(ctx, &preview)
	if !consistent || now != phase || !same_preview(ctx, &preview) {return unknown}
	again, still_trusted := check_review_chain(ctx, &preview, &phase)
	if !still_trusted || again != anchored {return unknown}
	auth.purpose, auth.point = auth.point, .Publish
	if !allowed(ctx, auth) {return denied}
	if anchored == {} && !anchor(ctx, .Reconcile, &record) {return unknown}
	verified, proven := check_review_chain(ctx, &preview, &phase)
	if !allowed(ctx, auth) {return denied}
	if !proven || verified != record.tag {return unknown}
	if record_create(ctx, record_leaf(auth.intent, .Resolution, 1), &record) != .Durable {return unknown}

	phase.resolution = record
	reopened, complete := read_single_phase(ctx, &preview)
	if !complete || reopened != phase || !same_preview(ctx, &preview) {return unknown}
	_, durable := check_review_chain(ctx, &preview, &reopened)
	if !allowed(ctx, auth) {return denied}
	if !durable {return unknown}
	return review_result(&preview, &reopened)
}

@(private)
review_result :: proc(preview: ^Record, phase: ^Single_Phase) -> Review_Outcome {
	if phase.resolution.tag != {} {
		resolved := phase.resolution.category
		return {
			out = outcome(&phase.resolution, 1 if resolved == .Complete else 0, true),
			resolution = .Verified_Effect if resolved == .Complete else .Verified_No_Effect,
		}
	}
	if phase.receipt.tag != {} {
		return {out = outcome(&phase.receipt, 1 if phase.receipt.category == .Complete else 0, true)}
	}
	if phase.claim.tag != {} {
		return {out = {category = .Unknown, intent = preview.id, phase = 1,
			correlation = phase.claim.correlation, correlation_len = u16(phase.claim.correlation_len)}}
	}
	return {out = {category = .Unsent if phase.consumed.tag == {} else .Unknown, intent = preview.id}}
}

@(private)
render_review :: proc(out: []u8, result: Review_Outcome) -> (int, Review_Outcome) {
	if result.out.category == .Invalid {return 2, result}
	if result.out.category == .Denied {return 3, result}
	code := 4
	if result.resolution != .None || result.out.category == .Complete {code = 0}
	if result.resolution == .None && (result.out.category == .Unsent || result.out.category == .Rejected) {code = 1}
	if out == nil {return code, result}

	resolution := "none"
	switch result.resolution {
	case .None:
	case .Verified_Effect: resolution = "verifiedEffect"
	case .Verified_No_Effect: resolution = "verifiedNoEffect"
	}
	result := result
	id: [32]u8
	hex_write(id[:], result.out.intent[:])
	scratch: [256]u8
	line := fmt.bprintf(scratch[:], "{{\"intent\":\"%s\",\"phase\":%d,\"category\":\"%v\",\"confirmed\":%d,\"durable\":%v,\"resolution\":\"%s\"}}\n",
		string(id[:]), result.out.phase, result.out.category, result.out.confirmed, result.out.durable, resolution)
	if len(line) > len(out) {return 1, result}
	result.out.written = copy(out, line)
	return code, result
}
