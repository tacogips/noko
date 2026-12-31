package soc_effects

import "core:crypto"
import "core:crypto/hash"
import "core:fmt"
import "core:strings"
import "core:time"
import store "../intentstore"

// Compute the exact checked commitment used by issue and execute.
plan_digest :: proc(plan: ^Plan) -> (Digest, bool) {
	if plan == nil || !valid_access(plan.access) || plan.resource == {} || plan.action == {} ||
	   plan.operands == {} || len(plan.phases) < 1 || len(plan.phases) > MAX_PHASES || len(plan.files) > MAX_FILE_REFS ||
	   plan.match == nil || !processing_plan_valid(plan) {return {}, false}
	x_paths := len(plan.x_file_coordinates) != 0
	if x_paths && (plan.access.family != .X || len(plan.x_file_coordinates) != len(plan.files)) {return {}, false}
	h: hash.Context
	hash.init(&h, .SHA256)
	domain := "noko.social.plan.v2" if len(plan.processing) != 0 else "noko.social.plan.v1"
	if x_paths {domain = "noko.social.plan.x-files.v1"}
	text_frame(&h, domain)
	number_frame(&h, u64(plan.access.family))
	number_frame(&h, u64(plan.access.operation))
	frame(&h, plan.access.owner[:])
	frame(&h, plan.access.rights[:])
	frame(&h, plan.access.generation[:])
	frame(&h, plan.resource[:])
	frame(&h, plan.action[:])
	frame(&h, plan.operands[:])
	frame(&h, plan.preview[:])
	frame(&h, plan.previous[:])
	number_frame(&h, u64(len(plan.phases)))
	for &phase, i in plan.phases {
		if phase.mode != .Exact && (phase.mode != .From_Predecessor || i == 0) {return {}, false}
		if phase.wire == {} || phase.reply == {} {return {}, false}
		number_frame(&h, u64(i+1))
		number_frame(&h, u64(phase.mode))
		number_frame(&h, u64(phase.inspect))
		frame(&h, phase.wire[:])
		frame(&h, phase.reply[:])
	}
	number_frame(&h, u64(len(plan.files)))
	for &file, index in plan.files {
		if file.path == "" || len(file.path) > 4096 || file.length == 0 || file.digest == {} || file.identity == {} {
			return {}, false
		}
		if x_paths {
			path := plan.x_file_coordinates[index]
			if !x_plan_file_coordinate(path, file.path) {return {}, false}
			for previous in plan.x_file_coordinates[:index] {
				if previous == path {return {}, false}
			}
			text_frame(&h, path)
		}
		for previous in plan.files[:index] {
			if (!x_paths && previous.path == file.path) || previous.identity == file.identity {return {}, false}
		}
		text_frame(&h, file.path)
		number_frame(&h, file.length)
		frame(&h, file.digest[:])
		frame(&h, file.identity[:])
	}
	if len(plan.processing) != 0 {number_frame(&h, u64(plan.check_delay != nil))}
	for &step in plan.processing {
		number_frame(&h, u64(step.ordinal))
		frame(&h, step.status.owner[:])
		frame(&h, step.status.rights[:])
		frame(&h, step.status.generation[:])
		text_frame(&h, step.authority)
		number_frame(&h, u64(step.polls))
		number_frame(&h, u64(step.initial_delay))
		number_frame(&h, u64(step.max_delay))
	}
	return finish(&h), true
}

@(private)
x_plan_file_coordinate :: proc(path, relative: string) -> bool {
	if len(path) < 2 || len(path) > 4096 || path[0] != '/' ||
	   !strings.has_suffix(path, relative) || len(relative) >= len(path) ||
	   path[len(path)-len(relative)-1] != '/' {return false}
	for rest := path[1:]; true; {
		part, delimiter, next := strings.partition(rest, "/")
		if part == "" || part == "." || part == ".." || len(part) > 255 {return false}
		for b in transmute([]u8)part {if b < 32 || b == 127 || b == '\\' {return false}}
		if delimiter == "" {return true}
		rest = next
	}
	return false
}

@(private)
fresh :: proc(ctx: ^Context, preview: ^Record) -> bool {
	when store.RACE_AUDIT {scope := store.race_begin(.Freshness)}
	if ctx.wall_seconds == nil {
		when store.RACE_AUDIT {store.race_end(scope, 0)}
		return false
	}
	now := ctx.wall_seconds(ctx.user)
	tick := time.tick_now()._nsec
	start := i64(preview.issued_tick)
	valid := start > 0 && tick >= start && tick - start < APPROVAL_SECONDS * i64(time.Second) && i64(preview.issued) > 0 && i64(preview.expires) - i64(preview.issued) == APPROVAL_SECONDS &&
		now >= i64(preview.issued) && now < i64(preview.expires)
	when store.RACE_AUDIT {
		store.race_end(scope, i64(valid), {now, tick, i64(preview.issued), i64(preview.expires), start, 1})
	}
	return valid
}

issue :: proc(ctx: ^Context, plan: ^Plan) -> (Approval, Category) {
	digest, valid := plan_digest(plan)
	if !valid {return {}, .Invalid}
	if !allowed(ctx, {point = .Preview, access = plan.access}) ||
	   !journal_ready(ctx) || ctx.wall_seconds == nil {return {}, .Denied}
	issued := ctx.wall_seconds(ctx.user)
	if issued <= 0 || issued > max(i64) - APPROVAL_SECONDS {return {}, .Invalid}
	expiry := issued + APPROVAL_SECONDS
	id: Intent_ID
	crypto.rand_bytes(id[:])
	if id == {} {return {}, .Unsent}
	record := Record{
		kind = .Preview, family = plan.access.family, operation = u16le(plan.access.operation),
		id = id, previous = plan.previous, owner = plan.access.owner, rights = plan.access.rights,
		generation = plan.access.generation, resource = plan.resource, action = plan.action, plan = digest,
		issued = i64le(issued), expires = i64le(expiry), issued_tick = i64le(time.tick_now()._nsec), phases = u32le(len(plan.phases)),
	}
	if len(plan.processing) != 0 {record.magic = journal_magic(PROCESSING_VERSION)}
	if record_create(ctx, record_leaf(id, .Preview), &record) != .Durable {return {}, .Unsent}
	return {id, record.tag, issued, expiry}, .Complete
}

@(private)
action_claim :: proc(ctx: ^Context, consumed: ^Record) -> bool {
	if !live(ctx) {return false}
	// The previous attempt's authenticated resolution and unique successor
	// slot form the retry chain. A different preview gets the same slot.
	if consumed.previous != {} {
		old, state := record_read(ctx, record_leaf(consumed.previous, .Preview), .Preview)
		if state != .Verified || old.id != consumed.previous || old.action != consumed.action ||
		   old.resource != consumed.resource || old.family != consumed.family || old.owner != consumed.owner || old.operation != consumed.operation {
			return false
		}
		if meta_plan_apply({family = old.family, operation = u16(old.operation)}) {
			// Require the durable resolution's exact broker anchor before
			// creating the same unique successor slot used by other families.
			prior_lock := submission_lock(ctx, old.id)
			if prior_lock < 0 {return false}
			prior, intact := read_single_phase(ctx, &old)
			verified := false
			if intact && prior.resolution.tag != {} && prior.resolution.category == .Unsent && same_preview(ctx, &old) {
				_, verified = check_review_chain(ctx, &old, &prior)
			}
			if race_close(prior_lock) != .OK || !verified {return false}
		} else {
			progress := reopen(ctx, &old)
			if progress.out.category != .Unsent || !progress.resolved || progress.out.confirmed != 0 {return false}
		}
	}
	lock_name := resource_leaf(consumed)
	lock := store.lock_private(ctx.dir, cstring(&lock_name[0]))
	if lock < 0 {return false}
	action := child(consumed, .Action, 0, consumed.tag)
	saved := record_create(ctx, action_leaf(&action), &action)
	closed := race_close(lock) == .OK
	return saved == .Durable && closed
}

// The adapter adds its typed redacted preview to these approval coordinates.
// Size-check the whole block before writing it to the caller's buffer.
render_approval :: proc(out: []u8, approval: Approval) -> (int, bool) {
	if approval.id == {} || approval.confirm == {} || approval.issued <= 0 ||
	   approval.expires <= approval.issued || approval.expires - approval.issued != APPROVAL_SECONDS {
		return 0, false
	}
	approval := approval
	id: [32]u8
	confirm: [64]u8
	hex_write(id[:], approval.id[:])
	hex_write(confirm[:], approval.confirm[:])
	local: [256]u8
	text := fmt.bprintf(local[:], "{{\"intent\":\"%s\",\"confirm\":\"%s\",\"issued\":%d,\"expires\":%d}}\n",
		string(id[:]), string(confirm[:]), approval.issued, approval.expires)
	if len(text) > len(out) {return 0, false}
	return copy(out, text), true
}

// Inspects the sealed preview for a workflow binding. Fresh admission requires
// a still-unused approval. Resume can use consumed identity only and must
// supply the original nonzero launch commitment.
check_approval :: proc(ctx: ^Context, plan: ^Plan, approval: Approval,
                       launch: Digest, unused: bool) -> (Digest, bool) {
	digest, valid := plan_digest(plan)
	if !valid || approval.id == {} || approval.confirm == {} ||
	   (!unused && (plan.preview == {} || launch == {})) {return {}, false}
	if !allowed(ctx, {point = .Apply, access = plan.access, intent = approval.id, launch = launch}) {
		return {}, false
	}
	preview, seen := record_read(ctx, record_leaf(approval.id, .Preview), .Preview)
	if seen != .Verified || preview.id != approval.id || preview.plan != digest ||
	   !equal_digest(preview.tag, approval.confirm) || i64(preview.issued) != approval.issued ||
	   i64(preview.expires) != approval.expires {return {}, false}
	used, use := record_read(ctx, record_leaf(approval.id, .Consumed), .Consumed)
	if unused {
		if use != .Missing || !fresh(ctx, &preview) {return {}, false}
		return digest, true
	}
	if use != .Verified || !related(&preview, &used) || used.parent != preview.tag || used.launch != launch {return {}, false}
	return digest, true
}

// Sample a saved binding before or after consumption. Recovering a launch
// here authenticates the binding for inspection only. The executor still
// requires the physical dispatch's launch to match before reopening.
check_workflow_binding :: proc(ctx: ^Context, plan: ^Plan, approval: Approval,
                               expected_launch: Digest, unused: bool) -> (Digest, bool) {
	if digest, ok := check_approval(ctx, plan, approval, expected_launch, true); ok || unused {
		return digest, ok
	}
	launch := expected_launch
	if launch == {} {launch = workflow_consumed_launch(ctx, plan, approval)}
	return check_approval(ctx, plan, approval, launch, false)
}

// Recover a sealed launch coordinate for metadata inspection. Call
// check_approval with this coordinate to authenticate the current plan.
workflow_consumed_launch :: proc(ctx: ^Context, plan: ^Plan, approval: Approval) -> Digest {
	if plan == nil || plan.preview == {} || approval.id == {} || approval.confirm == {} ||
	   !allowed(ctx, {point = .Apply, access = plan.access, intent = approval.id}) {return {}}
	used, found := record_read(ctx, record_leaf(approval.id, .Consumed), .Consumed)
	if found != .Verified || used.id != approval.id || !equal_digest(used.parent, approval.confirm) {return {}}
	return used.launch
}
