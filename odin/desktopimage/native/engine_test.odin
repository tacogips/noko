#+test

#+build darwin
package imagenative

import di ".."
import "core:testing"
import "core:mem"

engine_test_next :: proc(f: ^Engine_Test, op: Engine_Operation, scope: Tool_Scope) {
	g := &f.input.grant
	g.operation, g.nonce = op, {0 = u8(op)}
	g.workspace, g.metadata_owner, g.network = {}, {}, {}
	g.manifest = f.produced.set.manifest.digest
	// Child evidence comes from the fixture owner, independently of the invocation.
	f.tools.authority.scope = scope
	if op == .Handoff {
		g.parent, g.destination, g.review = {9, 212}, {{9, 212}, "handoff"}, {0 = 41}
		f.approval = {
			{g.request, g.manifest, g.attempt, f.input.asset, engine_measurement(f.verified.set.image), g.destination},
			{0 = 42}, g.review, f.verified.grant.nonce,
		}
	}
}

engine_test_produced :: proc(t: ^testing.T, f: ^Engine_Test, fx: ^Engine_Effects) -> bool {
	p := engine_produce(&f.input, fx)
	testing.expect_value(t, p.outcome.status, .Complete)
	testing.expect_value(t, p.row.s.progress.last, .Candidate_Close)
	testing.expect_value(t, p.produced.submissions.app.id, FAKE_APP_UUID)
	testing.expect_value(t, p.produced.submissions.image.id, FAKE_DMG_UUID)
	testing.expect(t, p.produced.set.image.digest != p.produced.submissions.image.input.digest)
	if p.outcome.status != .Complete do return false
	f.produced = p.produced
	return true
}

engine_test_verified :: proc(t: ^testing.T, f: ^Engine_Test, fx: ^Engine_Effects) -> bool {
	if !engine_test_produced(t, f, fx) do return false
	engine_test_next(f, .Verify, .Candidate)
	v := engine_verify(&f.input, fx, f.produced)
	testing.expectf(t, v.outcome.status == .Complete, "verify stopped at %v with outcome %v and tool error %v",
		v.row.s.progress.stopped_at, v.outcome, v.tool)
	testing.expect_value(t, v.row.s.progress.last, .Candidate_Reopen)
	if v.outcome.status != .Complete do return false
	f.verified = v.verified
	return true
}

@(test)
native_engine_fixture_journey_and_single_receipt :: proc(t: ^testing.T) {
	f: Engine_Test
	engine_test_init(&f, context.allocator)
	fx := engine_test_effects(&f)
	if !engine_test_verified(t, &f, &fx) do return
	produce_order := [?]Tool_Intent{
		{.Sign, .Storage, false}, {.Sign, .CLI, false}, {.Sign, .Main, false}, {.Sign, .App, false},
		{.Verify_Signature, .Storage, false}, {.Verify_Signature, .CLI, false}, {.Verify_Signature, .Main, false},
		{.Verify_Signature, .App, false}, {.Zip, .App, false}, {.Submit, .App, false},
		{.Staple, .App, false}, {.Validate_Ticket, .App, false},
		{.Verify_Signature, .Storage, false}, {.Verify_Signature, .CLI, false}, {.Verify_Signature, .Main, false},
		{.Verify_Signature, .App, false}, {.Assess, .App, false}, {.Create_Image, .DMG, false},
		{.Sign, .DMG, false}, {.Verify_Signature, .DMG, false}, {.Submit, .DMG, false}, {.Staple, .DMG, false},
	}
	for expect, i in produce_order do testing.expect_value(t, f.trace[i], expect)
	engine_test_next(&f, .Handoff, .Copy)
	h := engine_handoff(&f.input, &fx, f.verified, f.approval)
	testing.expect_value(t, h.outcome.status, .Complete)
	testing.expect_value(t, h.row.s.progress.last, .Durable_Reopen)
	testing.expect_value(t, h.receipt, Engine_Receipt{})
	if h.outcome.status != .Complete do return
	f.moved = h.moved
	launcher := engine_test_launcher(&f)
	r := engine_finish(&f.input, &launcher, h.moved)
	testing.expect_value(t, r.outcome.status, .Complete)
	testing.expect_value(t, r.row.s.phase, .Received)
	testing.expect_value(t, r.row.s.mounted.detaches, 3)
	testing.expect_value(t, r.receipt.moved.grant.namespace, di.Manifest_Namespace.Fixture)
	testing.expect_value(t, f.moves, 1)
	testing.expect_value(t, f.cleanups, 0)
	testing.expect(t, !f.mounted)
	again := engine_finish(&f.input, &launcher, h.moved)
	testing.expect_value(t, again.receipt, Engine_Receipt{})
	testing.expect_value(t, again.outcome.status, .Unknown)
}

@(test)
native_engine_source_and_submission_fences :: proc(t: ^testing.T) {
	faults := [?]struct { fault: Engine_Test_Fault, at: di.Effect, count: int }{
		{.Source, .Build_Argv, 0},
		{.Notary_Unknown, .App_Accept, 10},
		{.Reused_ID, .Dmg_Accept, 21},
	}
	for c in faults {
		f: Engine_Test
		engine_test_init(&f, context.allocator)
		f.fault = c.fault
		fx := engine_test_effects(&f)
		r := engine_produce(&f.input, &fx)
		testing.expect_value(t, r.row.s.progress.stopped_at, c.at)
		testing.expect_value(t, f.trace_count, c.count)
		testing.expect_value(t, f.cleanups, 1)
		testing.expect_value(t, r.produced, Engine_Produced{})
		if c.fault == .Source {
			testing.expect_value(t, r.outcome.status, .Refused)
		} else {
			testing.expect_value(t, r.outcome.status, .Unknown)
			testing.expect_value(t, r.row.s.phase, .Recovery)
			slot := 1 if c.fault == .Reused_ID else 0
			testing.expect_value(t, r.notary_ids[slot], FAKE_APP_UUID)
		}
	}
}

@(test)
native_engine_mount_fences_and_owned_cleanup :: proc(t: ^testing.T) {
	faults := [?]Engine_Test_Fault{.Wrong_Mount, .Detach}
	for fault in faults {
		f: Engine_Test
		engine_test_init(&f, context.allocator)
		f.fault = fault
		fx := engine_test_effects(&f)
		r := engine_produce(&f.input, &fx)
		testing.expect_value(t, r.row.s.progress.stopped_at,
			di.Effect.Observe_Production if fault == .Wrong_Mount else di.Effect.Detach_Production)
		testing.expect_value(t, r.row.s.phase, .Recovery)
		testing.expect_value(t, r.outcome.status, .Unknown)
		testing.expect(t, f.cleanup_request.attachment != Attachment{})
		testing.expect_value(t, r.produced, Engine_Produced{})
		testing.expect(t, !f.mounted)
	}
}

@(test)
native_engine_approval_and_destination_fences :: proc(t: ^testing.T) {
	faults := [?]Engine_Test_Fault{.None, .Copy_Drift, .Occupied, .Lost_Move}
	for fault in faults {
		f: Engine_Test
		engine_test_init(&f, context.allocator)
		fx := engine_test_effects(&f)
		if !engine_test_verified(t, &f, &fx) do return
		engine_test_next(&f, .Handoff, .Copy)
		f.fault = fault
		approval := f.approval
		if fault == .None do approval.binding.manifest[0] ~= 1
		r := engine_handoff(&f.input, &fx, f.verified, approval)
		testing.expect_value(t, r.moved, Engine_Moved{})
		testing.expect_value(t, r.receipt, Engine_Receipt{})
		switch fault {
		case .None:
			testing.expect(t, !f.consumed[.Handoff])
			testing.expect_value(t, r.outcome.status, .Refused)
		case .Copy_Drift:
			testing.expect_value(t, r.row.s.progress.stopped_at, .Copy_Records)
			testing.expect_value(t, f.moves, 0)
		case .Occupied:
			testing.expect_value(t, r.row.s.publication.destination, .Occupied)
			testing.expect_value(t, f.moves, 0)
		case .Lost_Move:
			testing.expect_value(t, r.row.s.publication.destination, .Unknown)
			testing.expect_value(t, r.outcome.status, .Unknown)
			testing.expect_value(t, f.moves, 1)
		case .Source, .Reused_ID, .Notary_Unknown, .Wrong_Mount, .Detach, .Child:
			testing.expect(t, false)
		}
	}
}

@(test)
native_engine_unclean_child_withholds_receipt :: proc(t: ^testing.T) {
	f: Engine_Test
	engine_test_init(&f, context.allocator)
	fx := engine_test_effects(&f)
	if !engine_test_verified(t, &f, &fx) do return
	engine_test_next(&f, .Handoff, .Copy)
	h := engine_handoff(&f.input, &fx, f.verified, f.approval)
	testing.expect_value(t, h.outcome.status, .Complete)
	if h.outcome.status != .Complete do return
	f.moved, f.fault = h.moved, .Child
	launcher := engine_test_launcher(&f)
	r := engine_finish(&f.input, &launcher, f.moved)
	testing.expect_value(t, r.row.s.progress.stopped_at, .Child_Exit)
	testing.expect_value(t, r.outcome.status, .Unknown)
	testing.expect_value(t, r.receipt, Engine_Receipt{})
	testing.expect(t, !f.consumed_receipt)
}

@(test)
native_engine_verify_rejects_unissued_and_changed_candidate :: proc(t: ^testing.T) {
	f: Engine_Test
	engine_test_init(&f, context.allocator)
	fx := engine_test_effects(&f)
	if !engine_test_produced(t, &f, &fx) do return
	engine_test_next(&f, .Verify, .Candidate)
	trace_count := f.trace_count
	unissued := f.produced
	unissued.grant.caller[0] += 1
	r := engine_verify(&f.input, &fx, unissued)
	testing.expect_value(t, r.outcome.status, .Refused)
	testing.expect(t, !f.consumed[.Verify])
	f.candidate.image.id.inode += 1
	r = engine_verify(&f.input, &fx, f.produced)
	testing.expect_value(t, r.row.s.progress.stopped_at, .Candidate_Records)
	testing.expect_value(t, r.outcome.status, .Refused)
	testing.expect_value(t, r.verified, Engine_Verified{})
	testing.expect_value(t, f.trace_count, trace_count)
}

@(test)
native_engine_verify_rejects_production_child_scope :: proc(t: ^testing.T) {
	f: Engine_Test
	engine_test_init(&f, context.allocator)
	fx := engine_test_effects(&f)
	if !engine_test_produced(t, &f, &fx) do return
	engine_test_next(&f, .Verify, .Production)
	r := engine_verify(&f.input, &fx, f.produced)
	testing.expect_value(t, r.row.s.progress.last, .Candidate_Records)
	testing.expect_value(t, r.row.s.progress.stopped_at, .Candidate_Image)
	testing.expect_value(t, r.tool, Tool_Error.Identity)
	testing.expect_value(t, r.outcome.status, .Unknown)
	testing.expect_value(t, r.verified, Engine_Verified{})
	testing.expect(t, !f.mounted)
}

@(test)
native_engine_reopen_rejects_replaced_identities :: proc(t: ^testing.T) {
	reopens := [?]di.Effect{.Candidate_Reopen, .Copy_Reopen}
	for replaced in Engine_Test_Replaced {
		for reopen in reopens {
			f: Engine_Test
			engine_test_init(&f, context.allocator)
			fx := engine_test_effects(&f)
			f.replaced = replaced
			r: Engine_Result
			if reopen == .Candidate_Reopen {
				if !engine_test_produced(t, &f, &fx) do return
				engine_test_next(&f, .Verify, .Candidate)
				f.replace_at = reopen
				r = engine_verify(&f.input, &fx, f.produced)
			} else {
				if !engine_test_verified(t, &f, &fx) do return
				engine_test_next(&f, .Handoff, .Copy)
				f.replace_at = reopen
				r = engine_handoff(&f.input, &fx, f.verified, f.approval)
			}
			testing.expectf(t, r.outcome == engine_refuse(.Stale) && r.row.s.progress.stopped_at == reopen,
				"%v replacement at %v stopped at %v with outcome %v", replaced, reopen, r.row.s.progress.stopped_at, r.outcome)
			last := di.Effect.Detach_Candidate if reopen == .Candidate_Reopen else di.Effect.Detach_Copy
			testing.expect_value(t, r.row.s.progress.last, last)
			testing.expect_value(t, r.verified, Engine_Verified{})
			testing.expect_value(t, r.moved, Engine_Moved{})
			testing.expect_value(t, r.receipt, Engine_Receipt{})
			testing.expect_value(t, f.moves, 0)
			testing.expect(t, !f.mounted)
		}
	}
}

engine_fail_alloc :: proc(_: rawptr, _: mem.Allocator_Mode, _, _: int, _: rawptr, _: int, _ := #caller_location) -> ([]u8, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
native_engine_allocation_failures_fence_publication :: proc(t: ^testing.T) {
	f: Engine_Test
	engine_test_init(&f, context.allocator)
	fx := engine_test_effects(&f)
	f.input.allocator = {engine_fail_alloc, nil}
	p := engine_produce(&f.input, &fx)
	testing.expect_value(t, p.outcome.primary, .Allocation)
	testing.expect_value(t, p.row.s.progress.stopped_at, .Manifest)
	testing.expect_value(t, p.produced, Engine_Produced{})

	f = {}
	engine_test_init(&f, context.allocator)
	if !engine_test_verified(t, &f, &fx) do return
	engine_test_next(&f, .Handoff, .Copy)
	f.input.allocator = {engine_fail_alloc, nil}
	h := engine_handoff(&f.input, &fx, f.verified, f.approval)
	testing.expect_value(t, h.outcome.primary, .Allocation)
	testing.expect_value(t, h.row.s.progress.stopped_at, .Cask)
	testing.expect_value(t, f.moves, 0)
}

@(test)
native_engine_cancellation_before_outer_signing :: proc(t: ^testing.T) {
	f: Engine_Test
	engine_test_init(&f, context.allocator)
	f.cancel_at = .Sign_Outer
	fx := engine_test_effects(&f)
	r := engine_produce(&f.input, &fx)
	testing.expect_value(t, r.row.op, di.Operation.Cancel)
	testing.expect_value(t, r.row.s.progress.stopped_at, .Sign_Outer)
	testing.expect_value(t, r.row.s.progress.last, .Sign_Main)
	testing.expect_value(t, r.outcome.primary, .Cancelled)
	testing.expect_value(t, f.trace_count, 3)
	testing.expect_value(t, f.cleanups, 1)
}
