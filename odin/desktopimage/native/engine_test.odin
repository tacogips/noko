#+test

#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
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

Engine_Record_Allocation_Fault :: struct {
	backing: mem.Allocator,
	fixture: ^Engine_Test,
	fail_at: di.Effect,
	failures: int,
}

engine_record_fail_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	fault := cast(^Engine_Record_Allocation_Fault)data
	if fault.fixture.step == fault.fail_at && (mode == .Alloc || mode == .Alloc_Non_Zeroed) {
		fault.failures += 1
		return nil, .Out_Of_Memory
	}
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
native_engine_allocation_failures_fence_publication :: proc(t: ^testing.T) {
	f: Engine_Test
	engine_test_init(&f, context.allocator)
	fx := engine_test_effects(&f)
	// Allow the earlier invocation copies so these faults still reach record generation.
	fault := Engine_Record_Allocation_Fault{backing = f.input.allocator, fixture = &f, fail_at = .Manifest}
	f.input.allocator = {engine_record_fail_alloc, &fault}
	p := engine_produce(&f.input, &fx)
	testing.expect_value(t, p.outcome.primary, .Allocation)
	testing.expect_value(t, p.row.s.progress.stopped_at, .Manifest)
	testing.expect_value(t, p.produced, Engine_Produced{})
	testing.expect_value(t, fault.failures, 1)

	f = {}
	engine_test_init(&f, context.allocator)
	fx = engine_test_effects(&f)
	if !engine_test_verified(t, &f, &fx) do return
	engine_test_next(&f, .Handoff, .Copy)
	fault = {backing = f.input.allocator, fixture = &f, fail_at = .Cask}
	f.input.allocator = {engine_record_fail_alloc, &fault}
	h := engine_handoff(&f.input, &fx, f.verified, f.approval)
	testing.expect_value(t, h.outcome.primary, .Allocation)
	testing.expect_value(t, h.row.s.progress.stopped_at, .Cask)
	testing.expect_value(t, f.moves, 0)
	testing.expect_value(t, fault.failures, 1)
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

@(test)
native_engine_launcher_rederives_reopened_records :: proc(t: ^testing.T) {
	cases := [?]struct {kind: Engine_Record_Kind, primary: dd.Error}{
		{.Cask, .Stale}, {.Checksum, .Record}, {.Manifest, .Stale},
	}
	for c in cases {
		f: Engine_Test
		engine_test_init(&f, context.allocator)
		fx := engine_test_effects(&f)
		if !engine_test_verified(t, &f, &fx) do return
		engine_test_next(&f, .Handoff, .Copy)
		h := engine_handoff(&f.input, &fx, f.verified, f.approval)
		testing.expect_value(t, h.outcome.status, .Complete)
		if h.outcome.status != .Complete do return
		f.moved = h.moved
		// Keep the byte digests, identities and retained issuance consistent so
		// the launcher must check the meaning of the records before reservation.
		switch c.kind {
		case .Cask:
			wrong := "cask \"wrong\" do\n  sha256 \"0000\"\nend\n"
			copy(f.cask[:], wrong)
			f.copy.cask.size = u64(len(wrong))
			f.copy.cask.digest = dd.digest_bytes(f.cask[:len(wrong)])
		case .Checksum:
			f.checksum[0] ~= 1
			digest := dd.digest_bytes(f.checksum[:int(f.copy.checksum.size)])
			f.copy.checksum.digest = digest
			f.moved.verified.set.checksum.digest = digest
			f.moved.verified.produced.set.checksum.digest = digest
		case .Manifest:
			parsed, decode_error := di.decode_image_manifest(f.manifest[:int(f.copy.manifest.size)],
				f.input.grant.manifest, f.input.authority, f.input.stage)
			testing.expect_value(t, decode_error, .None)
			if decode_error != .None do return
			// A valid, canonical manifest can still disagree with the measured image.
			parsed.observations.image.length += 1
			encoded, pin, encode_error := di.encode_image_manifest(&parsed, f.input.authority, f.input.stage, f.input.allocator)
			testing.expect_value(t, encode_error, .None)
			if encode_error != .None do return
			defer delete(encoded, f.input.allocator)
			if !testing.expect_value(t, copy(f.manifest[:], encoded), len(encoded)) do return
			f.copy.manifest.size, f.copy.manifest.digest = u64(len(encoded)), pin
			f.moved.verified.set.manifest.size, f.moved.verified.set.manifest.digest = u64(len(encoded)), pin
			f.moved.verified.produced.set.manifest = f.moved.verified.set.manifest
			f.input.grant.manifest, f.moved.grant.manifest = pin, pin
			f.moved.verified.grant.manifest, f.moved.approval.binding.manifest = pin, pin
		case .Invalid: testing.expect(t, false)
		}
		f.moved.set = f.copy
		launcher := engine_test_launcher(&f)
		r := engine_finish(&f.input, &launcher, f.moved)
		testing.expectf(t, r.outcome == (Engine_Outcome{.Unknown, c.primary, .None}), "%v reopen returned %v", c.kind, r.outcome)
		testing.expect_value(t, r.row.s.progress.last, .Child_Exit)
		testing.expect_value(t, r.row.s.progress.stopped_at, .Launcher_Reinspect)
		testing.expect_value(t, r.row.s.phase, .Recovery)
		testing.expect_value(t, r.row.s.cleanup, .Pending)
		testing.expect_value(t, r.row.s.publication.destination, .Moved)
		testing.expect_value(t, r.receipt, Engine_Receipt{})
		testing.expect(t, !f.consumed_receipt)
	}
}

@(test)
native_engine_post_mount_fence_fails_in_recovery :: proc(t: ^testing.T) {
	cases := [?]struct {attach, detach: di.Effect, op: Engine_Operation, prior_detaches: u8}{
		{.Attach_Production, .Detach_Production, .Produce, 0},
		{.Attach_Candidate, .Detach_Candidate, .Verify, 1},
		{.Attach_Copy, .Detach_Copy, .Handoff, 2},
	}
	for c in cases {
		for attach in ([2]bool{true, false}) {
			for cleanup_fails in ([2]bool{true, false}) {
				f: Engine_Test
				engine_test_init(&f, context.allocator)
				fx := engine_test_effects(&f)
				#partial switch c.op {
				case .Verify:
					if !engine_test_produced(t, &f, &fx) do return
					engine_test_next(&f, .Verify, .Candidate)
				case .Handoff:
					if !engine_test_verified(t, &f, &fx) do return
					engine_test_next(&f, .Handoff, .Copy)
				}
				at := c.attach if attach else c.detach
				f.mount_fence_at = at
				if cleanup_fails do f.cleanup_failure = {.Failed, .Busy, .None}
				r: Engine_Result
				#partial switch c.op {
				case .Produce: r = engine_produce(&f.input, &fx)
				case .Verify: r = engine_verify(&f.input, &fx, f.produced)
				case .Handoff: r = engine_handoff(&f.input, &fx, f.verified, f.approval)
				}
				testing.expectf(t, r.row.s.progress.stopped_at == at && r.row.s.phase == .Recovery,
					"fence at %v returned phase %v at %v", at, r.row.s.phase, r.row.s.progress.stopped_at)
				testing.expect_value(t, r.row.s.progress.last, di.Effect(u8(at)-1))
				testing.expect_value(t, r.outcome, Engine_Outcome{.Unknown, .IO, .Busy if cleanup_fails else .None})
				testing.expect_value(t, r.row.s.cleanup, di.Cleanup.Pending if cleanup_fails else .Contained)
				testing.expect_value(t, r.row.s.mounted.status, di.Mount_Status.Unknown if cleanup_fails else .Detached)
				testing.expect_value(t, r.row.s.mounted.detaches, c.prior_detaches)
				testing.expect_value(t, f.mount_effect_checks, 3)
				testing.expect_value(t, f.cleanups, 1)
				testing.expect_value(t, f.cleanup_request.boundary.step, at)
				testing.expect_value(t, f.cleanup_was_mounted, attach)
				testing.expect_value(t, f.cleanup_request.attachment != (Attachment{}), attach)
				testing.expect_value(t, f.mounted, attach && cleanup_fails)
				testing.expect_value(t, f.moves, 0)
				testing.expect_value(t, r.produced, Engine_Produced{})
				testing.expect_value(t, r.verified, Engine_Verified{})
				testing.expect_value(t, r.moved, Engine_Moved{})
			}
		}
	}
}

@(test)
native_engine_cleanup_outcome_precedes_terminal_row :: proc(t: ^testing.T) {
	for cleanup_fails in ([2]bool{true, false}) {
		for refused in ([2]bool{true, false}) {
			f: Engine_Test
			engine_test_init(&f, context.allocator)
			fx := engine_test_effects(&f)
			primary := dd.Error.Pin if refused else .IO
			if refused { f.fault = .Source } else { f.outer_sign_failure = {.Failed, primary, .None} }
			if cleanup_fails do f.cleanup_failure = {.Failed, .Timeout, .Busy}
			r := engine_produce(&f.input, &fx)
			status := Engine_Status.Refused if refused else .Failed
			phase := di.Phase.Refused if refused else .Failed
			if cleanup_fails do status, phase = .Unknown, .Recovery
			testing.expect_value(t, r.outcome, Engine_Outcome{status, primary, .Busy if cleanup_fails else .None})
			testing.expect_value(t, r.row.s.phase, phase)
			testing.expect_value(t, r.row.s.cleanup, di.Cleanup.Pending if cleanup_fails else .None)
			testing.expect_value(t, r.row.s.progress.stopped_at, di.Effect.Build_Argv if refused else .Sign_Outer)
			testing.expect_value(t, r.row.s.progress.last, di.Effect.Produce_Grant if refused else .Sign_Main)
			testing.expect_value(t, r.row.requested, .None)
			testing.expect_value(t, f.cleanups, 1)
			testing.expect_value(t, r.produced, Engine_Produced{})
		}
	}

	f: Engine_Test
	engine_test_init(&f, context.allocator)
	fx := engine_test_effects(&f)
	f.consumed[.Produce] = true // The initial consume is refused as a replay.
	f.cleanup_failure = {.Failed, .Busy, .None}
	r := engine_produce(&f.input, &fx)
	testing.expect_value(t, r.outcome, engine_refuse(.Authority))
	testing.expect_value(t, r.row.s.phase, .Refused)
	testing.expect_value(t, r.row.s.progress.consumed, 0)
	testing.expect_value(t, f.cleanups, 0)

	f = {}
	engine_test_init(&f, context.allocator)
	f.fault = .Notary_Unknown
	f.cleanup_failure = {.Failed, .Busy, .None}
	r = engine_produce(&f.input, &fx)
	testing.expect_value(t, r.outcome, Engine_Outcome{.Unknown, .Timeout, .IO})
	testing.expect_value(t, r.row.s.phase, .Recovery)
	testing.expect_value(t, r.row.s.cleanup, .Pending)
	testing.expect_value(t, r.row.s.reconciliation.submission, .App_Accept)
	testing.expect_value(t, r.notary_ids[0], FAKE_APP_UUID)
	testing.expect_value(t, f.cleanups, 1)
}
