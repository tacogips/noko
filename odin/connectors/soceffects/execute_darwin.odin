package soc_effects

import "core:mem"
import "core:sys/posix"
import store "../intentstore"
import phase "decide"
import transport "../transport"

execute :: proc(ctx: ^Context, plan: ^Plan, approval: Approval, launch: Digest,
                out: []u8, allocator: mem.Allocator) -> (int, Outcome) {
	when store.RACE_AUDIT {
		scope := store.race_begin(.Effects_Apply)
		defer store.race_end(scope, 0)
	}
	if plan == nil || len(plan.phases) < 1 || len(plan.phases) > MAX_PHASES ||
	   len(plan.files) > MAX_FILE_REFS || len(plan.pinned) > MAX_FILE_REFS ||
	   approval.id == {} || approval.confirm == {} {return show(out, {category = .Invalid})}
	when store.RACE_AUDIT {store.race_value(.Preview, plan.preview[:])}
	auth := Authorization{point = .Apply, access = plan.access, intent = approval.id, launch = launch}
	if !allowed(ctx, auth) || !journal_ready(ctx) || !race_predicate(1, (plan.preview == {}) == (launch == {})) {
		return show(out, {category = .Denied})
	}
	// The executor owns the accepted order. A materializer cannot modify it
	// by retaining a reference to the adapter's original phase storage.
	staged := plan^
	phases, phase_error := make([]Phase, len(plan.phases), allocator)
	if phase_error != nil {return show(out, {category = .Unsent})}
	defer delete(phases, allocator)
	copy(phases, plan.phases)
	staged.phases = phases
	steps: [4]Processing_Step
	if len(plan.processing) > len(steps) {return show(out, {category = .Invalid})}
	staged.processing = steps[:copy(steps[:], plan.processing)]
	refs: [MAX_FILE_REFS]File_Ref
	pinned: [MAX_FILE_REFS]^Checked_File
	staged.files = refs[:copy(refs[:], plan.files)]
	staged.pinned = pinned[:copy(pinned[:], plan.pinned)]
	sealed := &staged
	digest, valid := plan_digest(sealed)
	if !race_predicate(2, valid) {return show(out, {category = .Invalid})}
	when store.RACE_AUDIT {
		approval := approval
		store.race_point(.Apply_Coordinates, 0, {0 = approval.issued, 1 = approval.expires})
		store.race_value(.Intent, approval.id[:])
		store.race_value(.Tag, approval.confirm[:])
		store.race_value(.Plan, digest[:])
		launch_copy := launch
		store.race_value(.Launch, launch_copy[:])
	}
	preview, saved := record_read(ctx, record_leaf(approval.id, .Preview), .Preview)
	if saved != .Verified || !race_predicate(3, preview.id == approval.id) || !race_predicate(4, preview.plan == digest) ||
	   !race_predicate(5, equal_digest(preview.tag, approval.confirm)) || !race_predicate(6, i64(preview.issued) == approval.issued) ||
	   !race_predicate(7, i64(preview.expires) == approval.expires) {return show(out, {category = .Denied})}
	old, exists := record_read(ctx, record_leaf(approval.id, .Consumed), .Consumed)
	if exists != .Missing {
		if exists != .Verified || !race_predicate(8, related(&preview, &old)) || !race_predicate(9, old.parent == preview.tag) || !race_predicate(10, old.launch == launch) {
			return show(out, {category = .Unknown, intent = approval.id})
		}
		return status(ctx, sealed.access, approval.id, out, allocator)
	}
	lock := submission_lock(ctx, approval.id)
	if lock < 0 {return show(out, {category = .Unknown, intent = approval.id})}
	result := execute_locked(ctx, sealed, &preview, auth, allocator)
	if race_close(lock) != .OK {return show(out, {category = .Unknown, intent = approval.id})}
	return show(out, result)
}

@(private)
submission_lock :: proc(ctx: ^Context, id: Intent_ID) -> posix.FD {
	leaf := record_leaf(id, .Submission_Lock)
	return store.lock_submission(ctx.dir, cstring(&leaf[0]))
}

@(private)
execute_locked :: proc(ctx: ^Context, plan: ^Plan, preview: ^Record, auth: Authorization,
                       allocator: mem.Allocator) -> Outcome {
	auth := auth
	prior: []Phase_Result
	if processing_chain(preview) {
		results, err := make([]Phase_Result, len(plan.phases), allocator)
		if err != nil {return {category = .Unsent, intent = preview.id}}
		prior = results
	}
	defer delete(prior, allocator)
	if !race_predicate(26, files_ready(ctx, plan, auth)) {return {category = .Unsent, intent = preview.id}}
	if !fresh(ctx, preview) {
		return {category = .Denied if auth.access.family == .X else .Unsent, intent = preview.id}
	}
	if !cut(ctx, .Before_Consume, 0) {return {category = .Unsent, intent = preview.id}}
	consumed := child(preview, .Consumed, 0, preview.tag)
	consumed.launch = auth.launch
	if record_create(ctx, record_leaf(preview.id, .Consumed), &consumed) != .Durable ||
	   !cut(ctx, .After_Consume, 0) {return {category = .Unknown, intent = preview.id}}
	if !allowed(ctx, auth) {return {category = .Unsent, intent = preview.id}}
	if !action_claim(ctx, &consumed) || !cut(ctx, .After_Action_Claim, 0) {
		return {category = .Unknown, intent = preview.id}
	}
	parent := consumed.tag
	progress := Outcome{intent = preview.id}
	for recipe, index in plan.phases {
		auth.phase = u32(index + 1)
		if !allowed(ctx, auth) || (index == 0 && !fresh(ctx, preview)) {
			progress.category = .Unsent if index == 0 else .Partial
			return progress
		}
		ordered: []Phase_Result
		if prior != nil {ordered = prior[:index]}
		next, tag := execute_phase(ctx, plan, recipe, auth, &consumed, parent, &progress, ordered, allocator)
		progress = next
		if progress.category != .Complete || !progress.durable {return progress}
		if tag == {} {progress.category = .Unknown; return progress}
		if prior != nil {
			prior[index] = {progress.correlation, progress.correlation_len, progress.evidence, progress.acknowledged}
		}
		parent = tag
	}
	return progress
}

@(private)
execute_phase :: proc(ctx: ^Context, plan: ^Plan, recipe: Phase, auth: Authorization,
                      consumed: ^Record, previous: Digest, prefix: ^Outcome,
                      ordered: []Phase_Result, allocator: mem.Allocator) -> (Outcome, Digest) {
	progress := prefix^
	progress.phase = auth.phase
	progress.durable = false
	progress.category = .Unsent if prefix.confirmed == 0 else .Partial

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	wire: Wire
	built: bool
	if processing_chain(consumed) {
		wire, built = plan.materialize_prefix(plan.user, auth.phase, recipe, ordered, scratch)
	} else {
		wire, built = plan.materialize(plan.user, auth.phase, recipe, prefix, scratch)
	}
	if !built || !wire_host_allowed(auth.access.family, &wire) ||
	   (wire.x_upload != .Invalid && (!processing_chain(consumed) ||
	    auth.access.operation < 18 || auth.access.operation > 20 || wire.x_upload == .Status ||
	    auth.phase == u32(len(plan.phases)))) ||
	   (recipe.inspect && (!read_method(wire.method) || wire.file != nil)) ||
	   (!recipe.inspect && (wire.method == .GET || wire.method == .HEAD ||
	    (wire.credential == nil && wire.sealed_target == nil))) {return progress, {}}
	wire_seal, valid := wire_digest(&wire)
	if !race_predicate(34, valid, auth.phase) ||
	   (recipe.mode == .Exact && !race_predicate(35, wire_seal == recipe.wire, auth.phase)) ||
	   (wire.file != nil && !plan_file(plan, wire.file)) {return progress, {}}
	auth := auth
	auth.http_authority, auth.http_target = wire.authority, wire.target
	auth.method, auth.wire, auth.x_upload = wire.method, wire_seal, wire.x_upload
	if wire.file != nil {auth.file_path = wire.file.path}
	if recipe.inspect {auth.point = .Read}
	if !allowed(ctx, auth) || (auth.phase == 1 && !fresh(ctx, consumed)) {return progress, {}}

	claim := child(consumed, .Claim, auth.phase, previous)
	claim.wire = wire_seal
	put_receipt(&claim, {correlation = wire.correlation})
	state := phase.State{id = {claim.plan, auth.phase, claim.generation}, stage = .Ready}
	_, decision := phase.advance(state, {state.id, .Start, .Invalid})
	if decision != .Claim {return progress, {}}
	progress.category = .Unknown
	if record_create(ctx, record_leaf(claim.id, .Claim, auth.phase), &claim) != .Durable ||
	   !anchor(ctx, .Claim, &claim) || !cut(ctx, .After_Phase_Claim, auth.phase) {
		return progress, {}
	}
	if claim_projection_required(auth.access) &&
	   (ctx.post_claim == nil || !allowed(ctx, auth) || !ctx.post_claim(ctx.user, attempt_of(&claim))) {
		return progress, {}
	}
	state, decision = phase.advance(state, {state.id, .Durable_Claim, .Invalid})
	if decision != .Submit {return progress, {}}
	if !cut(ctx, .Before_Wire, auth.phase) {return progress, {}}

	client: Session
	defer transport.client_close(&client.client)
	reply, failure, entered := exchange_retry(ctx, auth, &wire, wire_seal, allocator, &client, consumed if auth.phase == 1 else nil)
	defer transport.response_destroy(&reply)
	if !cut(ctx, .After_Wire, auth.phase) {return progress, {}}
	result := Receipt{category = .Unknown, correlation = wire.correlation}
	if !entered {
		if failure.code != .Timeout || auth.access.family != .TikTok_Business {result.category = .Unsent}
	} else if failure.code == .None && allowed(ctx, auth) &&
	          (wire.file == nil || file_current(wire.file)) {
		matched := plan.match(plan.user, auth.phase, recipe, &wire, &reply, scratch)
		if race_predicate(25, valid_match(matched, wire.correlation, reply.status), auth.phase) {result = matched}
	}
	if processing_chain(consumed) && result.category == .Pending {
		step, opted := processing_step(plan, auth.phase)
		if !opted || !x_media_id(result.correlation) || step.authority != wire.authority ||
		   (wire.x_upload != .Invalid && wire.x_upload != .Finalize) ||
		   result.acknowledged > prefix.acknowledged {
			result = {category = .Unknown, correlation = wire.correlation}
		} else {
			result.acknowledged = prefix.acknowledged
		}
	}
	if result.acknowledged < prefix.acknowledged && result.category == .Complete {
		result = {category = .Unknown, correlation = wire.correlation}
	}
	state, decision = phase.advance(state, {state.id, .Wire_Observation, result.category})
	if decision != .Publish {return progress, {}}

	auth.purpose, auth.point = auth.point, .Publish
	if !allowed(ctx, auth) || !cut(ctx, .Before_Receipt, auth.phase) {return progress, {}}
	record := child(consumed, .Receipt, auth.phase, claim.tag)
	record.wire = claim.wire
	put_receipt(&record, result)
	authenticate(ctx, &record)
	if !anchor(ctx, .Receipt, &record) ||
	   record_create(ctx, record_leaf(record.id, .Receipt, auth.phase), &record) != .Durable ||
	   !cut(ctx, .After_Receipt, auth.phase) {return progress, {}}
	confirmed := prefix.confirmed
	_, decision = phase.advance(state, {state.id, .Durable_Receipt, record.category})
	if decision == .Next {confirmed += 1}
	progress = outcome(&record, confirmed, true)
	if progress.acknowledged < prefix.acknowledged {progress.acknowledged = prefix.acknowledged}
	if !allowed(ctx, auth) {
		return {category = .Denied, intent = progress.intent, phase = progress.phase}, {}
	}
	if processing_chain(consumed) && progress.category == .Pending && plan.access.operation != 54 {
		if plan.check_delay != nil {progress.poll_after = plan.check_delay(plan.user, auth.phase, &reply)}
		return processing_check(ctx, plan, auth.phase, consumed, &claim, &record, progress, allocator)
	}
	return progress, record.tag
}

@(private)
valid_match :: proc(receipt: Receipt, expected: string, status: int) -> bool {
	if receipt.evidence == {} || !safe_id(receipt.correlation) ||
	   (receipt.category == .Pending && receipt.correlation == "") ||
	   (expected != "" && expected != receipt.correlation) {return false}
	if status == 308 {return receipt.category == .Complete || receipt.category == .Pending}
	if status >= 200 && status < 300 {
		return receipt.category == .Complete || receipt.category == .Pending ||
			receipt.category == .Partial || receipt.category == .Rejected
	}
	return status >= 400 && status < 500 && receipt.category == .Rejected
}

@(private)
anchor :: proc(ctx: ^Context, at: Anchor_Point, record: ^Record) -> (admitted: bool) {
	when store.RACE_AUDIT {
		scope := store.race_begin(.Anchor, {0 = i64(at), 1 = i64(record.kind), 2 = i64(record.ordinal)})
		defer store.race_end(scope, i64(admitted))
		store.race_value(.Tag, record.tag[:])
	}
	if record.family != .Meta_Marketing {return true}
	return ctx.anchor != nil && ctx.anchor(ctx.user, at, record.id, u32(record.ordinal), record.plan, record.tag)
}

@(private)
files_ready :: proc(ctx: ^Context, plan: ^Plan, auth: Authorization) -> bool {
	if len(plan.files) != len(plan.pinned) {return false}
	auth := auth
	auth.purpose, auth.point = auth.point, .Read
	for ref, i in plan.files {
		f := plan.pinned[i]
		auth.file_path = ref.path
		if f == nil || !f.open || f.path != ref.path || f.length != ref.length || f.digest != ref.digest ||
		   f.identity != ref.identity || !allowed(ctx, auth) || !file_current(f) {return false}
	}
	return true
}

@(private)
plan_file :: proc(plan: ^Plan, file: ^Checked_File) -> bool {
	for pinned in plan.pinned {
		if pinned == file {return true}
	}
	return false
}
