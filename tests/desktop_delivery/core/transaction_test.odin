package desktop_delivery_core_test

import "core:testing"
import delivery "../../../odin/desktopdelivery"

ROOT :: delivery.Root_ID{17, 99}
A :: delivery.Tree{{17, 100}, {{0 = 1}, {0 = 1}}}
B :: delivery.Tree{{17, 101}, {{0 = 2}, {0 = 2}}}
C :: delivery.Tree{{17, 102}, {{0 = 3}, {0 = 3}}}
TRANSACTION :: delivery.ID{0 = 7}

fixture_snapshot :: proc(current, previous: delivery.Tree) -> (snapshot: delivery.Snapshot) {
	snapshot.state.root = ROOT
	snapshot.caller, snapshot.run = {0 = 4}, {0 = 5}
	snapshot.now, snapshot.custody, snapshot.profile_compatible = 10, true, true
	if current != {} {
		snapshot.state.sequence = 6
		snapshot.state.current, snapshot.state.previous = current.pin, previous.pin
		snapshot.receipt_current, snapshot.receipt_previous = current.id, previous.id
		snapshot.receipt_transaction, snapshot.receipt_review = {0 = 8}, {0 = 9}
		snapshot.slots[.Current], snapshot.slots[.Previous] = current, previous
	}
	return
}

fixture_grant :: proc(r: delivery.Request, s: delivery.Snapshot, transaction: delivery.ID) -> delivery.Grant {
	desired := r.bundle
	nonce := delivery.ID{0 = 10}
	if r.verb == .Recover {
		desired = s.state.current
		nonce[0] = 11
	}
	return {
		caller = s.caller, run = s.run, nonce = nonce, root = s.state.root,
		verb = r.verb, sequence = r.expect.sequence, source = r.expect.current, desired = desired,
		transaction = transaction, review = r.review, deadline = 20, verified = true,
	}
}

// Drive the production policy with separately advanced observations. The
// Darwin lane must exercise the same calls with real descriptors and faults.
perform :: proc(t: ^testing.T, s: ^delivery.Snapshot, step: delivery.Step, candidate: delivery.Tree) {
	c := step.change
	#partial switch c.effect {
	case .Write_Intent:
		s.journal = step.intent
		s.active_transaction = step.transaction
	case .Copy_Candidate:
		testing.expect_value(t, c.before_source.pin, candidate.pin)
		testing.expect_value(t, s.slots[.Candidate], delivery.Tree{})
		s.journal.candidate = candidate
		s.slots[.Candidate] = candidate
	case .Move_Exclusive, .Swap:
		testing.expect_value(t, s.slots[c.source], c.before_source)
		testing.expect_value(t, s.slots[c.destination], c.before_destination)
		if c.effect == .Move_Exclusive do testing.expect_value(t, s.slots[c.destination], delivery.Tree{})
		s.slots[c.source], s.slots[c.destination] = s.slots[c.destination], s.slots[c.source]
	case .Publish_Receipt:
		testing.expect_value(t, s.slots[.Current].pin, step.next_state.current)
		testing.expect_value(t, s.slots[.Previous].pin, step.next_state.previous)
		s.state = step.next_state
		s.receipt_current, s.receipt_previous = step.next_current, step.next_previous
		s.receipt_review, s.receipt_transaction = step.review, step.transaction
		s.resolution = {}
	case .Start_Cleanup:
		testing.expect_value(t, s.slots[c.source], c.before_source)
		s.journal = step.intent
	case .Remove_Tree:
		testing.expect(t, c.source in s.journal.cleanup_started)
		testing.expect_value(t, s.slots[c.source], c.before_source)
		s.slots[c.source] = {}
		s.partial_cleanup -= {c.source}
		if c.source == .Candidate do s.incomplete_candidate = false
	case .Clear_Intent:
		s.journal = {}
		s.active_transaction = {}
		s.recovery_start = {}
		s.resolution = step.resolution
	case:
		testing.expect(t, false, "unexpected effect")
	}
}

prepare :: proc(t: ^testing.T, s: delivery.Snapshot, r: ^delivery.Request) -> (delivery.Step, delivery.Grant) {
	preview, decision := delivery.decide(r^, s, {})
	testing.expect_value(t, decision, delivery.Decision.Allow)
	testing.expect_value(t, preview.change.effect, delivery.Effect.Preview)
	r.review = preview.review
	return preview, fixture_grant(r^, s, TRANSACTION)
}

@(test)
upgrade_and_uninstall_recover_at_each_effect_boundary :: proc(t: ^testing.T) {
	for verb in ([3]delivery.Verb{.Install, .Rollback, .Uninstall}) {
		snapshot := fixture_snapshot(B, A)
		request := delivery.Request{verb = verb, expect = snapshot.state}
		if verb == .Install do request.bundle = C.pin
		if verb == .Rollback do request.bundle = A.pin
		preview, grant := prepare(t, snapshot, &request)
		original := snapshot
		for i in 0 ..< preview.preview_count {
			step, decision := delivery.decide(request, snapshot, grant)
			if !testing.expect_value(t, decision, delivery.Decision.Allow) do return
			testing.expect_value(t, step.change.effect, preview.preview[i].effect)
			perform(t, &snapshot, step, C)

			reopened := snapshot
			reopened.active_transaction = {}
			if reopened.journal == {} do continue
			committed := reopened.state.sequence != original.state.sequence
			recovery := delivery.Request{verb = .Recover, expect = reopened.state, transaction = TRANSACTION}
			plan, recover_decision := delivery.decide(recovery, reopened, {})
			if !testing.expect_value(t, recover_decision, delivery.Decision.Allow) do return
			testing.expect_value(t, plan.change.effect, delivery.Effect.Preview)
			recovery.review = plan.review
			_, absent_grant := delivery.decide(recovery, reopened, {})
			testing.expect_value(t, absent_grant, delivery.Decision.Unauthorized)
			recover_grant := fixture_grant(recovery, reopened, TRANSACTION)
			reopened.recovery_start = delivery.capture_recovery(reopened)
			for k in 0 ..< plan.preview_count {
				next, permitted := delivery.decide(recovery, reopened, recover_grant)
				if !testing.expect_value(t, permitted, delivery.Decision.Allow) do return
				testing.expect_value(t, next.change.effect, plan.preview[k].effect)
				if committed {
					testing.expect(t, next.change.effect != .Swap && next.change.effect != .Move_Exclusive)
				}
				perform(t, &reopened, next, C)
			}
			testing.expect_value(t, reopened.journal, delivery.Journal{})
			if !committed {
				testing.expect_value(t, reopened.state, original.state)
				testing.expect_value(t, reopened.slots, original.slots)
			} else {
				testing.expect_value(t, reopened.state, snapshot.state)
				testing.expect_value(t, reopened.slots[.Current], snapshot.slots[.Current])
				testing.expect_value(t, reopened.slots[.Previous], snapshot.slots[.Previous])
				testing.expect_value(t, reopened.slots[.Retired_Current], delivery.Tree{})
				testing.expect_value(t, reopened.slots[.Retired_Previous], delivery.Tree{})
			}
			reopened.custody = false
			ack, ack_decision := delivery.decide(recovery, reopened, {})
			testing.expect_value(t, ack_decision, delivery.Decision.Allow)
			testing.expect_value(t, ack.change.effect, delivery.Effect.Complete)
			testing.expect_value(t, ack.resolution.committed, committed)
		}
		testing.expect_value(t, snapshot.state.sequence, original.state.sequence + 1)
		ack, ack_decision := delivery.decide(request, snapshot, grant)
		testing.expect_value(t, ack_decision, delivery.Decision.Allow)
		testing.expect_value(t, ack.change.effect, delivery.Effect.Complete)
		stale := request
		stale.review = {}
		_, stale_decision := delivery.decide(stale, snapshot, {})
		testing.expect_value(t, stale_decision, delivery.Decision.Stale)
	}
}

@(test)
grant_snapshot_and_cleanup_are_fenced :: proc(t: ^testing.T) {
	s := fixture_snapshot(B, A)
	r := delivery.Request{verb = .Install, expect = s.state, bundle = C.pin}
	_, g := prepare(t, s, &r)
	for i in 0 ..< 7 {
		bad := g
		switch i {
		case 0: bad.deadline = s.now
		case 1: bad.nonce = {}
		case 2: bad.run = {}
		case 3: bad.root.inode += 1
		case 4: bad.source = A.pin
		case 5: bad.desired = A.pin
		case 6: bad.verified = false
		}
		_, decision := delivery.decide(r, s, bad)
		testing.expect_value(t, decision, delivery.Decision.Unauthorized)
	}
	substituted := s
	substituted.slots[.Previous].id.inode += 1
	_, foreign_decision := delivery.decide(r, substituted, g)
	testing.expect_value(t, foreign_decision, delivery.Decision.Recovery_Required)
	stale_review := r
	stale_review.review[31] = 1
	_, stale := delivery.decide(stale_review, s, g)
	testing.expect_value(t, stale, delivery.Decision.Stale)

	// Reach the first post-commit clean-up. Reopen twice with the same
	// journal, and with a matching pin on a replacement inode.
	for _ in 0 ..< 9 {
		step, decision := delivery.decide(r, s, g)
		if !testing.expect_value(t, decision, delivery.Decision.Allow) do return
		perform(t, &s, step, C)
		if step.change.effect == .Start_Cleanup do break
	}
	testing.expect(t, .Retired_Previous in s.journal.cleanup_started)
	s.active_transaction = {}
	s.partial_cleanup = {.Retired_Previous}
	recover := delivery.Request{verb = .Recover, expect = s.state, transaction = TRANSACTION}
	preview, decision := delivery.decide(recover, s, {})
	if !testing.expect_value(t, decision, delivery.Decision.Allow) do return
	recover.review = preview.review
	grant := fixture_grant(recover, s, TRANSACTION)
	s.recovery_start = delivery.capture_recovery(s)
	replacement := s
	replacement.slots[.Retired_Previous].id.inode += 100
	_, replaced := delivery.decide(recover, replacement, grant)
	testing.expect_value(t, replaced, delivery.Decision.Recovery_Required)
	fenced := s
	fenced.fenced = true
	_, incomplete_observation := delivery.decide(recover, fenced, grant)
	testing.expect_value(t, incomplete_observation, delivery.Decision.Recovery_Required)
	remove, authorized := delivery.decide(recover, s, grant)
	testing.expect_value(t, authorized, delivery.Decision.Allow)
	testing.expect_value(t, remove.change.effect, delivery.Effect.Remove_Tree)
	perform(t, &s, remove, C)
	clear, after_remove := delivery.decide(recover, s, grant)
	testing.expect_value(t, after_remove, delivery.Decision.Allow)
	testing.expect_value(t, clear.change.effect, delivery.Effect.Clear_Intent)
}

@(test)
initial_install_and_journal_bytes :: proc(t: ^testing.T) {
	s := fixture_snapshot({}, {})
	r := delivery.Request{verb = .Install, expect = s.state, bundle = C.pin}
	preview, g := prepare(t, s, &r)
	for _ in 0 ..< preview.preview_count {
		step, decision := delivery.decide(r, s, g)
		if !testing.expect_value(t, decision, delivery.Decision.Allow) do return
		perform(t, &s, step, C)
		if s.journal != {} {
			bytes, err := delivery.encode_journal(s.journal, context.allocator)
			if !testing.expect_value(t, err, delivery.Error.None) do return
			defer delete(bytes)
			decoded, decode_error := delivery.decode_journal(bytes)
			testing.expect_value(t, decode_error, delivery.Error.None)
			testing.expect_value(t, decoded, s.journal)
			_, truncated := delivery.decode_journal(bytes[:len(bytes)-1])
			testing.expect_value(t, truncated, delivery.Error.Record)
		}
	}
	testing.expect_value(t, s.state, delivery.State{ROOT, 1, C.pin, {}})
	state_bytes, state_error := delivery.encode_state(s.state, context.allocator)
	if !testing.expect_value(t, state_error, delivery.Error.None) do return
	defer delete(state_bytes)
	state, decode_error := delivery.decode_state(state_bytes)
	testing.expect_value(t, decode_error, delivery.Error.None)
	testing.expect_value(t, state, s.state)
	receipt := delivery.Receipt{s.state, s.receipt_current, s.receipt_previous, s.receipt_transaction, s.receipt_review, {}}
	bytes, receipt_error := delivery.encode_receipt(receipt, context.allocator)
	if !testing.expect_value(t, receipt_error, delivery.Error.None) do return
	defer delete(bytes)
	decoded, record_error := delivery.decode_receipt(bytes)
	testing.expect_value(t, record_error, delivery.Error.None)
	testing.expect_value(t, decoded, receipt)
}
