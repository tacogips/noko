#+test
package soc_effects

import "core:mem"
import "core:sys/posix"
import "core:testing"
import "core:time"
import transport "../transport"
import secret "../secret"

@(private)
Processing_Fixture :: struct {
	ctx: Context,
	key: Digest,
	plan: Plan,
	steps: [1]Processing_Step,
	phases: [4]Phase,
	wire: Wire,
	token: secret.Secret,
	setup: transport.Test_Setup,
	resolve_count: int,
	deny_status: bool,
}

@(private)
processing_fixture :: proc(f: ^Processing_Fixture, dir: posix.FD) -> bool {
	f.key = {0 = 21}
	f.ctx = {
		user = f, dir = dir, key = &f.key, deadline = time.tick_add(time.tick_now(), 30*time.Second),
		live = proc(_: rawptr) -> bool {return true},
		authorize = proc(user: rawptr, check: Authorization) -> bool {
			f := (^Processing_Fixture)(user)
			if check.access == f.plan.access {return true}
			return !f.deny_status && check.access == f.steps[0].status &&
				(check.point == .Reconcile || check.point == .Before_Send || check.point == .Publish)
		},
		wall_seconds = proc(_: rawptr) -> i64 {return 1200},
		fault = proc(_: rawptr, at: Fault, ordinal: u32) -> bool {
			return at != .After_Phase_Claim || ordinal != 1
		},
	}
	f.wire = {
		method = .POST, authority = "api.x.com", target = "/2/media/upload/initialize",
		credential = Credential{"api.x.com", "Authorization", "Bearer ", f.token}, limits = {body = 1024},
	}
	seal, valid := wire_digest(&f.wire)
	if !valid {return false}
	f.phases = {{.Exact, false, seal, {0 = 11}}, {.From_Predecessor, false, {0 = 12}, {0 = 13}},
		{.From_Predecessor, false, {0 = 14}, {0 = 15}}, {.From_Predecessor, false, {0 = 16}, {0 = 17}}}
	f.steps[0] = {3, {.X, 78, {0 = 6}, {0 = 7}, {0 = 3}}, "api.x.com", 1, time.Second, 5*time.Second}
	f.plan = {
		access = {.X, 18, {0 = 1}, {0 = 2}, {0 = 3}}, resource = {0 = 8}, action = {0 = 9},
		operands = {0 = 10}, phases = f.phases[:], processing = f.steps[:], user = f,
		materialize_prefix = proc(user: rawptr, phase: u32, _: Phase, prefix: []Phase_Result,
		                          _: mem.Allocator) -> (Wire, bool) {
			return (^Processing_Fixture)(user).wire, phase == 1 && len(prefix) == 0
		},
		match = proc(_: rawptr, _: u32, _: Phase, _: ^Wire, _: ^Response, _: mem.Allocator) -> Receipt {return {}},
		build_check = proc(user: rawptr, step: Processing_Step, media_id: string, _: mem.Allocator) -> (Wire, bool) {
			f := (^Processing_Fixture)(user)
			return {method = .GET, authority = step.authority, target = "/2/media/upload?media_id=71", correlation = media_id,
			        credential = Credential{step.authority, "Authorization", "Bearer ", f.token}, limits = {body = 1024}}, true
		},
		match_check = proc(_: rawptr, _: ^Outcome, _: ^Response, _: mem.Allocator) -> (Verified_Verdict, Receipt, time.Duration) {
			return .Invalid, {}, 0
		},
	}
	f.setup = {
		ctx = f,
		resolve = proc(user: rawptr, _: string, _: []transport.Address) -> int {
			(^Processing_Fixture)(user).resolve_count += 1
			return 0
		},
	}
	f.ctx.test_transport = &f.setup
	return true
}

// Stops real execute at its first durable Claim. Fixtures then materialize
// authenticated records representing the provider observations of a dead host.
@(private = "file")
processing_crash_prefix :: proc(t: ^testing.T, f: ^Processing_Fixture, observation: Category) -> (Record, Record, bool) {
	f.plan.action[1] += 1
	approval, issued := issue(&f.ctx, &f.plan)
	if !testing.expect_value(t, issued, Category.Complete) {return {}, {}, false}
	_, result := execute(&f.ctx, &f.plan, approval, {}, nil, context.allocator)
	if !testing.expect_value(t, result.category, Category.Unknown) {return {}, {}, false}
	claim, found := record_read(&f.ctx, record_leaf(approval.id, .Claim, 1), .Claim)
	if !testing.expect_value(t, found, Read_Record.Verified) {return {}, {}, false}
	for ordinal in u32(1) ..= 3 {
		receipt := child(&claim, .Receipt, ordinal, claim.tag)
		receipt.wire = claim.wire
		category := .Complete if ordinal < 3 else observation
		put_receipt(&receipt, {category, "71", {0 = 25}, 10 if ordinal >= 2 else 0})
		if ordinal < 3 || observation != .Invalid {
			if !testing.expect(t, record_create(&f.ctx, record_leaf(approval.id, .Receipt, ordinal), &receipt) == .Durable) {
				return {}, {}, false
			}
		}
		if ordinal == 3 {return claim, receipt, true}
		next := child(&claim, .Claim, ordinal+1, receipt.tag)
		next.wire = {0 = 31}
		put_receipt(&next, {correlation = "71"})
		if !testing.expect(t, record_create(&f.ctx, record_leaf(approval.id, .Claim, ordinal+1), &next) == .Durable) {
			return {}, {}, false
		}
		claim = next
	}
	return {}, {}, false
}

@(test)
x_processing_status_folds_only_verified_receipt_parented_resolution :: proc(t: ^testing.T) {
	with_claim_directory(t, proc(t: ^testing.T, dir: posix.FD) {
		f: Processing_Fixture
		if !testing.expect(t, processing_fixture(&f, dir)) {return}
		claim, receipt, ready := processing_crash_prefix(t, &f, .Pending)
		if !ready {return}
		_, pending := status(&f.ctx, f.plan.access, claim.id, nil, context.allocator)
		testing.expect(t, pending.category == .Pending && pending.confirmed == 2 && pending.acknowledged == 10)
		authorization := Authorization{point = .Reconcile, access = f.steps[0].status, intent = claim.id, phase = 3}
		lock := submission_lock(&f.ctx, claim.id)
		if !testing.expect(t, lock >= 0) {return}
		resolution, saved := write_resolution(&f.ctx, authorization, &claim, &receipt, {.Complete, "71", {0 = 27}, 10})
		closed := posix.close(lock) == .OK
		if !testing.expect(t, saved == .Complete && closed && resolution.parent == receipt.tag) {return}
		_, partial := status(&f.ctx, f.plan.access, claim.id, nil, context.allocator)
		testing.expect(t, partial.category == .Partial && partial.confirmed == 3 && partial.acknowledged == 10)
		publish := child(&claim, .Claim, 4, resolution.tag)
		publish.wire = {0 = 45}
		if !testing.expect(t, record_create(&f.ctx, record_leaf(claim.id, .Claim, 4), &publish) == .Durable) {return}
		answer := child(&publish, .Receipt, 4, publish.tag)
		answer.wire = publish.wire
		put_receipt(&answer, {.Complete, "81", {0 = 28}, 10})
		if !testing.expect(t, record_create(&f.ctx, record_leaf(claim.id, .Receipt, 4), &answer) == .Durable) {return}
		_, complete := status(&f.ctx, f.plan.access, claim.id, nil, context.allocator)
		testing.expect(t, complete.category == .Complete && complete.confirmed == 4 && complete.acknowledged == 10)
	})
}

@(test)
x_processing_reopen_rejects_wrong_resolution_and_keeps_terminal_semantics :: proc(t: ^testing.T) {
	with_claim_directory(t, proc(t: ^testing.T, dir: posix.FD) {
		f: Processing_Fixture
		if !testing.expect(t, processing_fixture(&f, dir)) {return}
		for mutation in 0 ..< 5 {
			claim, receipt, ready := processing_crash_prefix(t, &f, .Pending)
			if !ready {return}
			resolution := child(&claim, .Resolution, 3, receipt.tag)
			resolution.wire = claim.wire
			put_receipt(&resolution, {.Complete, "71", {0 = 28}, 10})
			switch mutation {
			case 0: resolution.parent = claim.tag
			case 1: resolution.ordinal = 2
			case 2: resolution.wire[0] += 1
			case 3: resolution.correlation[1] = '2'
			case 4: resolution.generation[0] += 1
			}
			if !testing.expect(t, record_create(&f.ctx, record_leaf(claim.id, .Resolution, 3), &resolution) == .Durable) {return}
			_, result := reconcile_processing(&f.ctx, &f.plan, claim.id, nil, context.allocator)
			testing.expect(t, result.category == .Unknown && result.confirmed == 2 && f.resolve_count == 0)
		}
		for category in ([?]Category{.Invalid, .Unknown, .Unsent}) {
			claim, _, ready := processing_crash_prefix(t, &f, category)
			if !ready {return}
			resolution := child(&claim, .Resolution, 3, claim.tag)
			resolution.wire = claim.wire
			put_receipt(&resolution, {.Complete, "71", {0 = 28}, 10})
			if !testing.expect(t, record_create(&f.ctx, record_leaf(claim.id, .Resolution, 3), &resolution) == .Durable) {return}
			_, result := status(&f.ctx, f.plan.access, claim.id, nil, context.allocator)
			testing.expect(t, result.category == .Partial && result.phase == 3 && result.confirmed == 3)
		}
	})
}

@(test)
x_processing_recovery_charges_status_budget_before_dial :: proc(t: ^testing.T) {
	with_claim_directory(t, proc(t: ^testing.T, dir: posix.FD) {
		f: Processing_Fixture
		token, ok := secret.make_secret("synthetic-poll-credential")
		if !testing.expect(t, ok) {return}
		defer secret.destroy(&token)
		f.token = token
		if !testing.expect(t, processing_fixture(&f, dir)) {return}
		claim, receipt, ready := processing_crash_prefix(t, &f, .Pending)
		if !ready {return}
		f.deny_status = true
		_, denied := reconcile_processing(&f.ctx, &f.plan, claim.id, nil, context.allocator)
		_, uncharged := record_read(&f.ctx, poll_leaf(&receipt, 1), .Processing_Poll)
		testing.expect(t, denied.category == .Pending && uncharged == .Missing && f.resolve_count == 0)
		f.deny_status = false
		_, result := reconcile_processing(&f.ctx, &f.plan, claim.id, nil, context.allocator)
		testing.expect(t, result.category == .Pending && f.resolve_count == 1)
		mark, charged := record_read(&f.ctx, poll_leaf(&receipt, 1), .Processing_Poll)
		testing.expect(t, charged == .Verified && mark.parent == receipt.tag)
		reopened := f.ctx
		_, again := reconcile_processing(&reopened, &f.plan, claim.id, nil, context.allocator)
		testing.expect(t, again.category == .Pending && f.resolve_count == 1)
		_, missing := record_read(&reopened, record_leaf(claim.id, .Claim, 4), .Claim)
		testing.expect_value(t, missing, Read_Record.Missing)
	})
}

@(test)
x_processing_preserves_v1_claim_parented_stop_on_resolution :: proc(t: ^testing.T) {
	with_claim_directory(t, proc(t: ^testing.T, dir: posix.FD) {
		f: Processing_Fixture
		if !testing.expect(t, processing_fixture(&f, dir)) {return}
		f.plan.processing, f.plan.materialize_prefix, f.plan.build_check, f.plan.match_check = nil, nil, nil, nil
		f.plan.materialize = proc(user: rawptr, ordinal: u32, _: Phase, _: ^Outcome, _: mem.Allocator) -> (Wire, bool) {
			return (^Processing_Fixture)(user).wire, ordinal == 1
		}
		claim, _, ready := processing_crash_prefix(t, &f, .Pending)
		if !ready {return}
		resolution := child(&claim, .Resolution, 3, claim.tag)
		resolution.wire = claim.wire
		put_receipt(&resolution, {.Complete, "71", {0 = 28}, 10})
		if !testing.expect(t, record_create(&f.ctx, record_leaf(claim.id, .Resolution, 3), &resolution) == .Durable) {return}
		// A suffix after a v1 resolution would be suspicious. The legacy
		// scanner stops at the verified terminal resolution without using it.
		suffix := child(&claim, .Claim, 4, resolution.tag)
		suffix.wire = {0 = 47}
		if !testing.expect(t, record_create(&f.ctx, record_leaf(claim.id, .Claim, 4), &suffix) == .Durable) {return}
		_, reopened := status(&f.ctx, f.plan.access, claim.id, nil, context.allocator)
		testing.expect(t, reopened.category == .Partial && reopened.confirmed == 3 && reopened.phase == 3)
	})
}
