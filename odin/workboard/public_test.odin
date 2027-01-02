#+test
package workboard

import "core:testing"

@(private = "file")
topic :: proc() -> Topic_ID {
	id, _ := topic_make("topic:demo")
	return id
}

// Anchor 1, then items 2 and 3 under it.
@(private = "file")
seeded_board :: proc(t: ^testing.T) -> State {
	s := state_init()
	for title in ([]string{"a", "b"}) {
		r := public_apply(&s, Public_Create{topic = topic(), kind = .Task, title = title, status = .Backlog, anchor_title = "demo"})
		testing.expect_value(t, r.reason, Reason.None)
	}
	return s
}

@(test)
public_identifiers_round_trip :: proc(t: ^testing.T) {
	id := public_make(0x0102030405, {0xff, 1, 2, 3, 4, 5, 6, 7, 8, 9})
	local := id
	text := public_text(&local)
	testing.expect_value(t, text[:13], "00010203-0405")
	testing.expect_value(t, text[14], u8('7'))
	for spelled in ([]string{text, "urn:uuid:01890A5D-AC96-774B-BCCE-B302099A8057", "{01890a5d-ac96-774b-bcce-b302099a8057}", "01890a5dac96774bbcceb302099a8057"}) {
		_, ok := public_parse(spelled)
		testing.expectf(t, ok, "%s", spelled)
	}
	for bad in ([]string{"", "malformed", "01890a5d-ac96-774b-bcce-b302099a805", "01890a5d_ac96-774b-bcce-b302099a8057", "g1890a5dac96774bbcceb302099a8057"}) {
		_, ok := public_parse(bad)
		testing.expectf(t, !ok, "%s", bad)
	}
}

@(test)
public_create_sets_the_lane_and_anchor_title_in_one_edit :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	r := public_apply(&s, Public_Create{topic = topic(), kind = .Project, title = "p", status = .Done, anchor_title = "demo"})
	testing.expect(t, r.reason == .None && r.task == 2 && r.revision == 0 && s.version == 1)
	testing.expect(t, s.tasks[0].title == "demo" && s.tasks[0].status == .Backlog && s.tasks[1].status == .Done)
	r = public_apply(&s, Public_Create{topic = topic(), kind = .Task, title = "q", status = .Approved_For_Merge, anchor_title = "demo"})
	testing.expect(t, r.reason == .Illegal_Transition && s.version == 1 && len(s.tasks) == 2)
}

@(test)
public_placement_keeps_revision_and_elects_the_least :: proc(t: ^testing.T) {
	s := seeded_board(t)
	defer state_release(&s)
	r := public_apply(&s, Public_Locate{3, 2})
	testing.expect(t, r.changed && s.tasks[2].revision == 0 && s.tasks[2].count == 2)
	version := s.version
	r = public_apply(&s, Public_Locate{3, 2})
	testing.expect(t, r.reason == .None && !r.changed && s.version == version)
	r = public_apply(&s, Public_Locate{2, 3})
	testing.expect_value(t, r.reason, Reason.Cycle)
	// Positions: under anchor 1 is position 1, under item 2 is position 0.
	r = public_apply(&s, Public_Unlocate{3, 99})
	testing.expect(t, r.reason == .None && !r.changed)
	r = public_apply(&s, Public_Move{3, 0})
	testing.expect(t, r.changed && s.tasks[2].count == 1 && s.tasks[2].locations[0] == Location{2, 0, true})
	r = public_apply(&s, Public_Unlocate{3, 2})
	testing.expect(t, r.changed && s.tasks[2].count == 0 && s.tasks[2].revision == 0 && s.tasks[2].edit_version == 2)
}

// Items 3 and 4 both take position zero under their parents, so the parent
// identifier decides between the two survivors.
@(test)
public_root_move_elects_the_least_survivor :: proc(t: ^testing.T) {
	s := seeded_board(t)
	defer state_release(&s)
	r := public_apply(&s, Public_Create{topic = topic(), kind = .Task, title = "c", status = .Backlog, anchor_title = "demo"})
	testing.expect_value(t, r.reason, Reason.None)
	public_apply(&s, Public_Locate{4, 3})
	public_apply(&s, Public_Locate{4, 2})
	r = public_apply(&s, Public_Move{4, 0})
	testing.expect(t, r.changed && s.tasks[3].count == 2)
	testing.expect_value(t, s.tasks[3].locations[primary_index(&s.tasks[3])].parent, Task_ID(2))
}

@(test)
public_move_to_the_same_primary_appends_it_again :: proc(t: ^testing.T) {
	s := seeded_board(t)
	defer state_release(&s)
	r := public_apply(&s, Public_Move{2, 1})
	testing.expect(t, r.changed && s.tasks[1].locations[0] == Location{1, 2, true})
}

@(test)
public_status_repeats_and_refuses_approval :: proc(t: ^testing.T) {
	s := seeded_board(t)
	defer state_release(&s)
	for revision in u64(0) ..< 2 {
		r := public_apply(&s, Public_Status{2, .Proposed, revision})
		testing.expect(t, r.reason == .None && r.revision == revision + 1)
	}
	r := public_apply(&s, Public_Status{2, .Done, 0})
	testing.expect_value(t, r.reason, Reason.Stale_Revision)
	for lane in ([]Status{.Approved_For_Merge, .Verifying_Integration}) {
		r = public_apply(&s, Public_Status{2, lane, 2})
		testing.expect_value(t, r.reason, Reason.Illegal_Transition)
	}
	testing.expect_value(t, s.tasks[1].revision, u64(2))
}
