#+test
package memory

import "core:testing"

@(private = "file")
dg :: proc(b: u8) -> Digest {
	d: Digest
	d[0] = b
	return d
}

@(test)
capture_binds_pair_to_manifest :: proc(t: ^testing.T) {
	testing.expect_value(t, decide_capture(false, {}, dg(1)), Capture.Create)
	testing.expect_value(t, decide_capture(true, dg(1), dg(1)), Capture.Replay)
	// A changed recapture never replaces the stored manifest.
	testing.expect_value(t, decide_capture(true, dg(1), dg(2)), Capture.Conflict)
}

@(test)
seal_is_scoped_ordered_and_length_delimited :: proc(t: ^testing.T) {
	m := Member{key = "k", version = 1, state = .Live, digest = dg(7)}
	a := seal_start("s", "i", 1)
	seal_member(&a, m)
	b := seal_start("s", "i", 1)
	seal_member(&b, m)
	sa, sb := frame_final(&a), frame_final(&b)
	testing.expect(t, sa == sb)
	// Scope and ID are inside the seal, and framing separates their boundary.
	c := seal_start("si", "", 1)
	seal_member(&c, m)
	d := seal_start("s", "i", 1)
	seal_member(&d, Member{key = "k", version = 2, state = .Live, digest = dg(7)})
	testing.expect(t, frame_final(&c) != sa)
	testing.expect(t, frame_final(&d) != sa)
	e := seal_start("s", "j", 1)
	seal_member(&e, m)
	testing.expect(t, frame_final(&e) != sa)
}

@(test)
staged_output_is_idempotent_and_never_reused :: proc(t: ^testing.T) {
	testing.expect_value(t, decide_stage({}, dg(1)), Stage.Publish)
	testing.expect_value(t, decide_stage(Output{.Active, dg(1)}, dg(1)), Stage.Replay)
	testing.expect_value(t, decide_stage(Output{.Active, dg(1)}, dg(2)), Stage.Conflict)
	testing.expect_value(t, decide_stage(Output{state = .Released}, dg(1)), Stage.Conflict)
}

@(test)
release_is_idempotent :: proc(t: ^testing.T) {
	testing.expect_value(t, decide_release({}), Release.Missing)
	testing.expect_value(t, decide_release(Output{.Active, dg(1)}), Release.End)
	testing.expect_value(t, decide_release(Output{state = .Released}), Release.Replay)
}

@(test)
fresh_needs_present_valid_equal_mark_and_rows :: proc(t: ^testing.T) {
	mark := Mark{3, dg(9)}
	ix := Index{present = true, valid = true, mark = mark}
	testing.expect(t, fresh(ix, mark, true))
	testing.expect(t, !fresh(ix, mark, false))
	testing.expect(t, !fresh(ix, Mark{3, dg(8)}, true))
	testing.expect(t, !fresh(ix, Mark{4, dg(9)}, true))
	ix.valid = false
	testing.expect(t, !fresh(ix, mark, true))
	testing.expect(t, !fresh(Index{valid = true, mark = mark}, mark, true))
}

@(test)
append_clears_validity :: proc(t: ^testing.T) {
	ix := Index{present = true, valid = true, mark = Mark{1, dg(1)}}
	out := after_append(ix)
	testing.expect(t, !out.valid)
	testing.expect(t, out.present)
	testing.expect(t, !fresh(out, ix.mark, true))
}

@(test)
every_root_kind_protects_in_every_scope_position :: proc(t: ^testing.T) {
	for root in Root {
		local := Evidence{local = {root}, verified = true, owned = true, complete = true, dated = true}
		others := Evidence{others = {root}, verified = true, owned = true, complete = true, dated = true}
		testing.expectf(t, protected(local), "local %v must protect", root)
		testing.expectf(t, protected(others), "other-scope %v must protect", root)
		testing.expectf(t, !collectable(local), "local %v must not be collectable", root)
		testing.expectf(t, !collectable(others), "other-scope %v must not be collectable", root)
	}
}

@(test)
collection_needs_verified_owned_complete_and_no_root :: proc(t: ^testing.T) {
	ok := Evidence{verified = true, owned = true, complete = true, dated = true}
	testing.expect(t, collectable(ok))
	undated := ok
	undated.dated = false
	testing.expect(t, !collectable(undated))
	bad := ok
	bad.verified = false
	testing.expect(t, !collectable(bad))
	bad = ok
	bad.owned = false
	testing.expect(t, !collectable(bad))
	bad = ok
	bad.complete = false
	testing.expect(t, !collectable(bad))
}

@(test)
stale_plan_is_not_admitted :: proc(t: ^testing.T) {
	testing.expect(t, admit(dg(1), dg(1)))
	testing.expect(t, !admit(dg(1), dg(2)))
}
