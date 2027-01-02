#+test
package desktopimage

import "core:testing"

@(test)
release_receipts :: proc(t: ^testing.T) {
	for attempt in ([2]Attempt{.A, .B}) {
		for id in ([2]Submission_ID{.A, .B}) {
			m := prefix(t, .Receipt, attempt, id)
			row := snapshot(m)
			s := row.s
			final: Evidence = .Stapled_Image_A if attempt == .A else .Stapled_Image_B
			frozen: Evidence = .Frozen_App_A if attempt == .A else .Frozen_App_B
			other: Submission_ID = .B if id == .A else .A
			testing.expect_value(t, row.requested, Effect.None)
			_, issued := request(m)
			testing.expect(t, !issued)
			testing.expect_value(t, s.phase, Phase.Received)
			testing.expect_value(t, s.progress, Progress{62, .Receipt, .None, 0, true, 3})
			testing.expect_value(t, s.content, Content{
				.Stapled_App, frozen, .Archived_Zip, final, final, final, final, attempt, final,
			})
			testing.expect_value(t, s.app_result, Ticket{id, .Archived_Zip, true})
			testing.expect_value(t, s.dmg_result, Ticket{other, .Signed_Image, true})
			testing.expect_value(t, s.mounted, Mount{.Detached, frozen, 3})
			testing.expect_value(t, s.publication, Publication{.Moved, 1, attempt, .Destination_Binding, attempt})
			testing.expect(t, s.orig_stage == .Stage_Bytes && s.orig_install == .A && s.cleanup == .None)
		}
	}
}

@(test)
invalid_commands_are_disabled :: proc(t: ^testing.T) {
	empty: Machine
	testing.expect(t, !step(&empty, .Begin, {{.A, .None}, {}}))
	testing.expect(t, !step(nil, .Observe))
	m := prefix(t, .Produce_Grant)
	before := snapshot(m)
	Cases :: struct { op: Operation, input: Input }
	cases := [?]Cases{
		{.Init, {}},
		{Operation(255), {}},
		{.Begin, {}},
		{.Begin, {{Attempt(3), .None}, {}}},
		{.Begin, {{.A, .Private_Copy}, {}}},
		{.Complete, {{.A, Effect(63)}, {completion = .Clean}}},
		{.Complete, {{.A, .Build_Argv}, {completion = Completion(4)}}},
		{.Complete, {{.A, .Build_Argv}, {completion = .Clean, observed = Evidence(22)}}},
		{.Complete, {{.A, .Build_Argv}, {completion = .Clean, binding = Evidence(22)}}},
		{.Complete, {{.A, .Build_Argv}, {}}},
		{.Contain, {}},
		{.Contain, {{}, {completion = .Failed, explicit_keychain = true}}},
		{.Restart, {{.A, .None}, {}}},
		{.Cancel, {{}, {completion = .Failed}}},
		{.Observe, {{}, {observed = .Good}}},
	}
	for c in cases {
		testing.expectf(t, !step(&m, c.op, c.input), "malformed command %v", c)
		testing.expect_value(t, snapshot(m), before)
	}
}

@(test)
disabled_completions_record_refusals :: proc(t: ^testing.T) {
	m := prefix(t, .None)
	for r in ([?]Request{{.A, .None}, {.B, .Produce_Grant}, {.A, .Build_Argv}}) {
		pre := snapshot(m)
		outcome := Outcome{completion = .Unknown, observed = .Changed_Bytes}
		testing.expect(t, complete(&m, r, outcome))
		testing.expect_value(t, snapshot(m), Row{.Complete, {r, outcome}, pre.s, .Refused, .Produce_Grant})
	}
	m = prefix(t, .Sign_Outer)
	before := snapshot(m)
	duplicate := Input{{.A, .Sign_Outer}, callback(.Sign_Outer)}
	testing.expect(t, step(&m, .Complete, duplicate))
	testing.expect_value(t, snapshot(m), Row{.Complete, duplicate, before.s, .Refused, .Verify_Storage})
	testing.expect(t, step(&m, .Begin, {{.B, .None}, {}}))
	testing.expect_value(t, snapshot(m), Row{.Begin, {{.B, .None}, {}}, before.s, .Refused, .Verify_Storage})
}

@(test)
every_boundary_fences_failed_and_uncertain_invocations :: proc(t: ^testing.T) {
	for number in 1 ..= int(Effect.Receipt) {
		e := Effect(number)
		for result in ([2]Completion{.Failed, .Unknown}) {
			m := prefix(t, Effect(number - 1))
			pre := snapshot(m)
			r := Request{.A, e}
			o := callback(e)
			o.completion = result
			testing.expect(t, complete(&m, r, o))
			after := snapshot(m)
			want: Reply = .Failed if result == .Failed else .Unknown
			testing.expectf(t, after.reply == want && after.requested == .None &&
				after.input == {r, o} &&
				after.s.progress.last == pre.s.progress.last &&
				after.s.progress.cut == u8(number - 1) &&
				after.s.progress.stopped_at == e &&
				after.s.progress.consumed == pre.s.progress.consumed &&
				after.s.publication.receipt_attempt == .None &&
				after.s.publication.moves == pre.s.publication.moves,
				"cut at %v for %v: %v", e, result, after)
			o.completion = .Clean
			testing.expect(t, complete(&m, r, o))
			testing.expect_value(t, snapshot(m), Row{.Complete, {r, o}, after.s, .Refused, .None})
		}
	}
}

@(test)
source_and_keychain_disagreements_stop_before_later_effects :: proc(t: ^testing.T) {
	for n in 1 ..= int(Effect.Private_Copy) {
		e := Effect(n)
		for foreign_source in ([2]bool{false, true}) {
			m := prefix(t, Effect(n - 1))
			o := callback(e)
			if foreign_source {
				o.observed = .B
			} else {
				o.binding = .Absent
			}
			testing.expect(t, complete(&m, {.A, e}, o))
			row := snapshot(m)
			testing.expectf(t, row.reply == .Refused && row.requested == .None &&
				row.s.progress.stopped_at == e && row.s.progress.last == Effect(n - 1) &&
				row.s.publication.receipt_attempt == .None,
				"source observation at %v with foreign=%v", e, foreign_source)
		}
	}
	for e in ([?]Effect{.Sign_Storage, .Sign_Cli, .Sign_Main, .Sign_Outer, .App_Accept, .Sign_Dmg, .Dmg_Accept}) {
		m := prefix(t, Effect(u8(e) - 1))
		o := callback(e)
		o.explicit_keychain = false
		testing.expect(t, complete(&m, {.A, e}, o))
		row := snapshot(m)
		testing.expectf(t, row.reply == .Refused && row.s.progress.stopped_at == e &&
			row.requested == .None && row.s.publication.receipt_attempt == .None, "keychain at %v", e)
	}
	m := prefix(t, .Source_Custody)
	testing.expect(t, step(&m, .Custody_Lost))
	row := snapshot(m)
	testing.expect(t, row.reply == .Failed && !row.s.progress.custody &&
		row.s.progress.stopped_at == .Explicit_Keychain && row.requested == .None)
}

@(test)
mount_recovery_and_move_quarantine :: proc(t: ^testing.T) {
	m := prefix(t, .Verify_Image)
	o := callback(.Attach_Production)
	o.binding = .Absent
	testing.expect(t, complete(&m, {.A, .Attach_Production}, o))
	row := snapshot(m)
	testing.expect(t, row.reply == .Refused && row.s.phase == .Recovery && row.s.mounted.status == .Unknown)

	for e in ([?]Effect{.Observe_Production, .Observe_Candidate, .Observe_Copy}) {
		m = prefix(t, Effect(u8(e) - 1))
		o = callback(e)
		o.observed = .Frozen_App_B
		testing.expect(t, complete(&m, {.A, e}, o))
		row = snapshot(m)
		testing.expect(t, row.reply == .Refused && row.s.phase == .Recovery &&
			row.s.progress.stopped_at == e && row.s.mounted.status == .Open && row.requested == .None)
	}

	m = prefix(t, .Observe_Production)
	o = callback(.Detach_Production)
	o.completion = .Failed
	testing.expect(t, complete(&m, {.A, .Detach_Production}, o))
	row = snapshot(m)
	testing.expect(t, row.reply == .Failed && row.s.phase == .Recovery &&
		row.s.cleanup == .Pending && row.s.mounted == {.Checked, .Frozen_App_A, 0})
	testing.expect(t, step(&m, .Contain, {outcome = {completion = .Unknown}}))
	testing.expect_value(t, snapshot(m).s, row.s)
	testing.expect(t, step(&m, .Contain, {outcome = {completion = .Clean}}))
	contained := snapshot(m)
	testing.expect(t, contained.reply == .Contained && contained.s.cleanup == .Contained &&
		contained.s.mounted == {.Detached, .Frozen_App_A, 0} && contained.requested == .None &&
		contained.s.progress == row.s.progress)

	m = prefix(t, .App_Zip)
	o = callback(.App_Accept)
	o.completion = .Unknown
	testing.expect(t, complete(&m, {.A, .App_Accept}, o))
	row = snapshot(m)
	testing.expect(t, row.s.reconciliation == {.App_Accept, .A, .None} &&
		row.s.app_result == {} && row.s.phase == .Recovery && row.requested == .None)

	m = prefix(t, .Seal_Set)
	o = callback(.Move)
	o.observed = .Occupied
	testing.expect(t, complete(&m, {.A, .Move}, o))
	testing.expect(t, snapshot(m).reply == .Refused && snapshot(m).s.publication.destination == .Occupied)
	m = prefix(t, .Seal_Set)
	o = callback(.Move)
	o.completion = .Unknown
	testing.expect(t, complete(&m, {.A, .Move}, o))
	testing.expect(t, snapshot(m).reply == .Unknown && snapshot(m).s.publication.destination == .Unknown &&
		snapshot(m).s.publication.moves == 0)
	m = prefix(t, .Move)
	testing.expect(t, step(&m, .Restart))
	row = snapshot(m)
	testing.expect(t, row.op == .Crash && row.input == {} && row.reply == .Recovery &&
		row.s.progress.stopped_at == .Parent_Sync && !row.s.progress.custody &&
		row.s.publication.destination == .Moved && row.s.publication.moves == 1 && row.requested == .None)
	testing.expect(t, step(&m, .Begin, {{.B, .None}, {}}))
	testing.expect_value(t, snapshot(m).s, row.s)

	m = prefix(t, .Launcher_Reinspect)
	testing.expect(t, step(&m, .Lost_Acknowledgement))
	row = snapshot(m)
	testing.expect(t, row.reply == .Recovery && row.s.progress.stopped_at == .Receipt &&
		row.s.publication.moves == 1 && row.s.publication.receipt_attempt == .None)
	testing.expect(t, complete(&m, {.A, .Receipt}, callback(.Receipt)))
	testing.expect_value(t, snapshot(m).s, row.s)
	testing.expect_value(t, snapshot(m).reply, Reply.Refused)
}

@(test)
post_staple_bytes_and_review_remain_bound :: proc(t: ^testing.T) {
	Case :: struct { e: Effect, wrong_observed, wrong_binding: Evidence }
	for c in ([?]Case{
		{.Measure_Final, .Signed_Image, .Absent},
		{.Checksum, .Signed_Image, .A},
		{.Candidate_Reopen, .Changed_Bytes, .A},
		{.Review_Approval, .B, .Destination_Binding},
		{.Handoff_Grant, .B, .Destination_Binding},
		{.Copy_Records, .A, .Changed_Bytes},
		{.Cask, .Signed_Image, .A},
		{.Durable_Reopen, .Stapled_Image_A, .B},
		{.Launcher_Reinspect, .Signed_Image, .A},
	}) {
		m := prefix(t, Effect(u8(c.e) - 1))
		pre := snapshot(m).s
		outcome := Outcome{.Clean, c.wrong_observed, c.wrong_binding, false}
		testing.expect(t, complete(&m, {.A, c.e}, outcome))
		row := snapshot(m)
		testing.expectf(t, row.reply == .Refused && row.s.progress.stopped_at == c.e &&
			row.requested == .None && row.s.content == pre.content &&
			row.s.publication == pre.publication && row.s.publication.receipt_attempt == .None,
			"stale or foreign evidence at %v", c.e)
		if c.e == .Candidate_Reopen do testing.expect_value(t, row.s.reconciliation.drift, c.e)
	}
}
