package soc_effects

import "core:mem"
import "core:sys/posix"

@(private)
Single_Phase :: struct {
	consumed, action, claim, receipt, resolution: Record,
}

@(private)
read_single_phase :: proc(ctx: ^Context, preview: ^Record) -> (Single_Phase, bool) {
	if preview.phases != 1 || preview.ordinal != 0 || preview.parent != {} ||
	   preview.launch != {} || preview.wire != {} || !live(ctx) {return {}, false}
	id := preview.id
	consumed, consumption := record_read(ctx, record_leaf(id, .Consumed), .Consumed)
	action, action_state := record_read(ctx, action_leaf(preview), .Action)
	claim, claim_state := record_read(ctx, record_leaf(id, .Claim, 1), .Claim)
	receipt, receipt_state := record_read(ctx, record_leaf(id, .Receipt, 1), .Receipt)
	resolution, resolution_state := record_read(ctx, record_leaf(id, .Resolution, 1), .Resolution)
	if consumption == .Invalid || action_state == .Invalid || claim_state == .Invalid ||
	   receipt_state == .Invalid || resolution_state == .Invalid || !live(ctx) {return {}, false}

	no_claim := claim_state == .Missing && receipt_state == .Missing && resolution_state == .Missing
	if consumption == .Missing {
		return {}, no_claim && (action_state == .Missing || action.id != id)
	}
	if !related(preview, &consumed) || consumed.parent != preview.tag ||
	   consumed.ordinal != 0 || consumed.wire != {} {return {}, false}
	if action_state == .Missing || action.id != id {return {consumed = consumed}, no_claim}
	if !related(&consumed, &action) || action.parent != consumed.tag ||
	   action.launch != consumed.launch || action.ordinal != 0 || action.wire != {} {return {}, false}

	if claim_state == .Missing {return {consumed = consumed, action = action}, no_claim}
	if !related(&consumed, &claim) || claim.launch != consumed.launch ||
	   claim.ordinal != 1 || claim.parent != consumed.tag || claim.wire == {} ||
	   claim.category != .Invalid || claim.evidence != {} || claim.acknowledged != 0 {
		return {}, false
	}
	if receipt_state == .Verified && !matches_child(&claim, &receipt, claim.tag) {return {}, false}
	if receipt.category == .Unknown &&
	   (receipt.evidence != {} || receipt.acknowledged != 0 || correlation(&receipt) != correlation(&claim)) {
		return {}, false
	}
	if resolution_state == .Verified &&
	   (!matches_child(&claim, &resolution, claim.tag) || resolution.evidence == {} ||
	    correlation(&resolution) != correlation(&claim) ||
	    (receipt_state != .Missing && receipt.category != .Unknown) ||
	    (resolution.category != .Complete && resolution.category != .Unsent)) {return {}, false}

	return {consumed, action, claim, receipt, resolution}, true
}

@(private)
unresolved_claim :: proc(phase: ^Single_Phase) -> bool {
	return phase.claim.tag != {} && phase.resolution.tag == {} &&
		(phase.receipt.tag == {} || phase.receipt.category == .Unknown)
}

@(private)
same_preview :: proc(ctx: ^Context, preview: ^Record) -> bool {
	current, state := record_read(ctx, record_leaf(preview.id, .Preview), .Preview)
	return state == .Verified && current == preview^
}

// Inspect only a claimed, unresolved Instagram Upload. The synchronous
// inspector validates family sidecars and may retain a settled proof while
// the predecessor lock is held. Discard callback outputs on a false return.
inspect_upload :: proc(ctx: ^Context, access: Access, id: Intent_ID, user: rawptr,
                       inspect: Upload_Inspection, allocator: mem.Allocator) -> bool {
	auth := Authorization{point = .Status, access = access, intent = id}
	if !instagram_upload(access) || id == {} || inspect == nil || !allowed(ctx, auth) {return false}
	preview, state := record_read(ctx, record_leaf(id, .Preview), .Preview)
	if state != .Verified || preview.id != id || !belongs(&preview, access) {return false}
	// Every real claim is written with an existing submission lock.
	// Keep failed inspection of an unused approval free of lock creation.
	_, claimed := record_read(ctx, record_leaf(id, .Claim, 1), .Claim)
	if claimed != .Verified {return false}
	lock := submission_lock(ctx, id)
	if lock < 0 {return false}
	ok := inspect_upload_locked(ctx, auth, user, inspect, allocator)
	return (posix.close(lock) == .OK) && ok
}

@(private)
inspect_upload_locked :: proc(ctx: ^Context, auth: Authorization, user: rawptr,
                              inspect: Upload_Inspection, allocator: mem.Allocator) -> bool {
	auth := auth
	preview, state := record_read(ctx, record_leaf(auth.intent, .Preview), .Preview)
	if state != .Verified || preview.id != auth.intent || !belongs(&preview, auth.access) {return false}
	phase, intact := read_single_phase(ctx, &preview)
	if !intact || !unresolved_claim(&phase) || phase.claim.correlation_len == 0 {return false}
	auth.phase = 1
	if !allowed(ctx, auth) ||
	   !inspect(user, attempt_of(&phase.claim), correlation(&phase.claim), allocator) {return false}
	current, consistent := read_single_phase(ctx, &preview)
	return consistent && current == phase && same_preview(ctx, &preview) && allowed(ctx, auth)
}
