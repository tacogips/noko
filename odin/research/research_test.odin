#+test
package research

import "core:testing"

general :: proc() -> Topic_ID {
	t, _ := topic_normalize("general")
	return t
}

@(test)
admission_compares_every_field_and_the_exact_bound :: proc(t: ^testing.T) {
	facts := Thread_Facts{owner = 7, topic = general(), status = .Open, revision = 3, last_seq = 0}
	ask := Admission{owner = 7, topic = general(), revision = 3, width = 2}
	testing.expect_value(t, admit_append(facts, ask), Admit_Result.Admitted)
	for width in u64(1) ..= 2 {
		f, a := facts, ask
		a.width = width
		f.last_seq = max(i64) - i64(width)
		testing.expect_value(t, admit_append(f, a), Admit_Result.Admitted)
		f.last_seq += 1
		testing.expect_value(t, admit_append(f, a), Admit_Result.Overflow)
	}
	stranger := ask
	stranger.owner = 8
	testing.expect_value(t, admit_append(facts, stranger), Admit_Result.Foreign)
	other := ask
	other.topic, _ = topic_normalize("other")
	testing.expect_value(t, admit_append(facts, other), Admit_Result.Not_Writable)
	closed := facts
	closed.status = .Closed
	testing.expect_value(t, admit_append(closed, ask), Admit_Result.Not_Writable)
	failed := facts
	failed.failed = true
	testing.expect_value(t, admit_append(failed, ask), Admit_Result.Not_Writable)
	archived := facts
	archived.archived = true
	testing.expect_value(t, admit_append(archived, ask), Admit_Result.Not_Writable)
	pending := facts
	pending.conflict = true
	testing.expect_value(t, admit_append(pending, ask), Admit_Result.Not_Writable)
	stale := ask
	stale.revision = 2
	testing.expect_value(t, admit_append(facts, stale), Admit_Result.Stale)
}

@(test)
promotion_recovery_covers_every_row :: proc(t: ^testing.T) {
	v := u64(9)
	testing.expect_value(t, recover_promotion(v, {version = 9}), Recovery.Apply)
	testing.expect_value(t, recover_promotion(v, {version = 8}), Recovery.Corrupt)
	testing.expect_value(t, recover_promotion(v, {version = 10}), Recovery.Replace)
	testing.expect_value(t, recover_promotion(v, {version = 12, present = true, edit_version = 10, content_match = true}), Recovery.Adopt)
	testing.expect_value(t, recover_promotion(v, {version = 12, present = true, edit_version = 10}), Recovery.Replace)
	testing.expect_value(t, recover_promotion(v, {version = 12, present = true, edit_version = 11, content_match = true}), Recovery.Indeterminate)
	testing.expect_value(t, recover_promotion(v, {version = 12, present = true, edit_version = 10, revision = 1, content_match = true}), Recovery.Indeterminate)
}

@(test)
archive_recovery_and_receipts_fail_closed :: proc(t: ^testing.T) {
	testing.expect_value(t, recover_archive({}), Archive_Recovery.Publish)
	testing.expect_value(t, recover_archive({live = true, match = true}), Archive_Recovery.Record)
	testing.expect_value(t, recover_archive({live = true}), Archive_Recovery.Replace)
	testing.expect_value(t, recover_archive({tombstone = true}), Archive_Recovery.Indeterminate)
	testing.expect_value(t, observe_receipt(.Done, true, false), Observation.Succeed)
	testing.expect_value(t, observe_receipt(.Done, false, false), Observation.Fail)
	testing.expect_value(t, observe_receipt(.Pending, true, true), Observation.Wait)
	testing.expect_value(t, observe_receipt(.Pending, true, false), Observation.Stopped)
	testing.expect_value(t, observe_receipt(.Missing, true, false), Observation.Not_Found)
	testing.expect_value(t, observe_receipt(.Failed, true, false), Observation.Fail)
	testing.expect(t, repeat_promotion(true) && !repeat_promotion(false))
	testing.expect(t, allow_hit("topic:a", "topic:a", false))
	testing.expect(t, allow_hit(GENERAL_TOPIC, "topic:a", true))
	testing.expect(t, !allow_hit(GENERAL_TOPIC, "topic:a", false))
	testing.expect(t, !allow_hit("topic:b", "topic:a", true))
}

@(test)
values_keep_the_native_text_shapes :: proc(t: ^testing.T) {
	ref, ok := thread_ref_parse("0190A1B2-c3d4-4e5f-8a9b-0c1d2e3f4a5b")
	testing.expect(t, ok)
	testing.expect_value(t, string(ref.bytes[:]), "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b")
	_, bad := thread_ref_parse("0190a1b2c3d44e5f8a9b0c1d2e3f4a5b")
	testing.expect(t, !bad)
	fresh := thread_ref_v7(0x0190a1b2c3d4, {0xff, 0, 0xff, 0, 0, 0, 0, 0, 0, 1})
	testing.expect_value(t, string(fresh.bytes[:]), "0190a1b2-c3d4-7f00-bf00-000000000001")
	a, aok := topic_normalize("ops")
	b, bok := topic_normalize("topic:ops")
	testing.expect(t, aok && bok && a == b)
	_, empty := topic_normalize("topic:")
	testing.expect(t, !empty)
	key := doc_key_make(.Item, 12)
	testing.expect_value(t, string(key.bytes[:]), "item:00000000000000000012")
	kind, id, kok := doc_key_parse("note:00000000000000000007")
	testing.expect(t, kok && kind == .Note && id == 7)
	_, _, short := doc_key_parse("note:7")
	testing.expect(t, !short)
	buf: [RFC3339_BYTES]u8
	testing.expect_value(t, rfc3339(0, &buf), "1970-01-01T00:00:00.000Z")
	testing.expect_value(t, rfc3339(951_782_400_123, &buf), "2000-02-29T00:00:00.123Z")
}

@(test)
rounds_stop_at_three_turns_and_two_drones :: proc(t: ^testing.T) {
	// Typed out per round and drone count, from the design. Index 0 is -1.
	Row :: [5]Round // drones -1, 0, 1, 2, 3
	wanted := [5]Row{
		{.Limit, .Limit, .Limit, .Limit, .Limit}, // round -1
		{.Limit, .Launch, .Launch, .Limit, .Limit}, // round 0
		{.Limit, .Launch, .Launch, .Limit, .Limit}, // round 1
		{.Limit, .Limit, .Limit, .Limit, .Limit}, // round 2
		{.Limit, .Limit, .Limit, .Limit, .Limit}, // round 3
	}
	quiet := [5]Row{
		{.Limit, .Limit, .Limit, .Limit, .Limit},
		{.Limit, .Answer, .Answer, .Answer, .Answer},
		{.Limit, .Answer, .Answer, .Answer, .Answer},
		{.Limit, .Answer, .Answer, .Answer, .Answer},
		{.Limit, .Answer, .Answer, .Answer, .Answer},
	}
	for round in -1 ..= 3 {
		for drones in -1 ..= 3 {
			testing.expectf(t, decide_round(round, drones, true) == wanted[round + 1][drones + 1], "plan round %d drones %d", round, drones)
			testing.expectf(t, decide_round(round, drones, false) == quiet[round + 1][drones + 1], "answer round %d drones %d", round, drones)
		}
	}
}

@(test)
batches_of_one_to_four_turns_keep_the_exact_bound :: proc(t: ^testing.T) {
	facts := Thread_Facts{owner = 7, topic = general(), status = .Open, revision = 3, last_seq = 0}
	ask := Admission{owner = 7, topic = general(), revision = 3}
	for width in u64(1) ..= 4 {
		f, a := facts, ask
		a.width = width
		f.last_seq = max(i64) - i64(width)
		testing.expectf(t, admit_append(f, a) == .Admitted, "width %d at the bound", width)
		f.last_seq += 1
		testing.expectf(t, admit_append(f, a) == .Overflow, "width %d past the bound", width)
	}
	for width in ([]u64{0, 5}) {
		a := ask
		a.width = width
		testing.expectf(t, admit_append(facts, a) == .Overflow, "width %d is refused", width)
	}
}

@(test)
intent_writers_compare_before_they_write :: proc(t: ^testing.T) {
	testing.expect_value(t, claim_intent(false, true), Intent_Step.Write)
	testing.expect_value(t, claim_intent(false, false), Intent_Step.Stale)
	testing.expect_value(t, claim_intent(true, true), Intent_Step.Finished)
	testing.expect_value(t, claim_intent(true, false), Intent_Step.Finished)
	// recorded, intent, target, same
	rows := [?]struct {
		recorded, intent, target: u64,
		same:                     bool,
		want:                     Intent_Step,
	}{
		{0, 7, 7, true, .Write},
		{0, 7, 7, false, .Stale}, // another intent under the same target
		{0, 8, 7, false, .Stale},
		{0, 8, 7, true, .Stale},
		{0, 0, 7, false, .Stale},
		{7, 0, 7, false, .Finished},
		{8, 0, 7, false, .Stale},
		{8, 7, 7, true, .Stale},
		{0, 0, 0, true, .Stale},
	}
	for row in rows {
		testing.expect_value(t, complete_intent(row.recorded, row.intent, row.target, row.same), row.want)
	}
}

@(test)
the_transcript_is_sized_by_the_pieces_it_renders :: proc(t: ^testing.T) {
	REF :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b"
	want := "# Research conversation " + REF + "\n\nTopic: topic:ops\n\nUser: why\n\nDroneRef: d1\n\nBot: ok\n\nArtifact: d1\n"
	buf: [256]u8
	out := Transcript{out = buf[:]}
	transcript_header(&out, REF, "topic:ops")
	transcript_turn(&out, .User, "why")
	transcript_turn(&out, .DroneRef, "d1")
	transcript_turn(&out, .Bot, "ok")
	transcript_artifact(&out, "d1")
	testing.expect_value(t, string(buf[:out.n]), want)
	sized := transcript_header_bytes(len("topic:ops")) + transcript_turn_bytes(.User, 3) +
		transcript_turn_bytes(.DroneRef, 2) + transcript_turn_bytes(.Bot, 2)
	testing.expect_value(t, sized, u64(len(want)))

	// Counting fills nothing, and a short buffer is never overrun.
	short: [8]u8
	cut := Transcript{out = short[:4]}
	transcript_header(&cut, REF, "topic:ops")
	testing.expect_value(t, u64(cut.n), transcript_header_bytes(len("topic:ops")))
	testing.expect_value(t, short, [8]u8{'#', ' ', 'R', 'e', 0, 0, 0, 0})

	testing.expect(t, transcript_fits(TRANSCRIPT_MAX - 10, 10))
	testing.expect(t, !transcript_fits(TRANSCRIPT_MAX - 10, 11))
	testing.expect(t, !transcript_fits(0, max(u64)))
	testing.expect(t, !transcript_fits(max(u64), 1))
}
