#+test
package searchindex_policy

import "core:testing"

@(private = "file")
vec :: proc(v0, v1: u64) -> Vector {
	return Vector{present = {true, true}, version = {v0, v1}, principal = 1, epoch = 1}
}

@(private = "file")
done :: proc() -> Publish_Check {
	return Publish_Check{literal_done = true, word_done = true, verified = true, pins_same = true, grant_same = true, base_same = true}
}

@(test)
publish_requires_every_guard :: proc(t: ^testing.T) {
	testing.expect_value(t, publish_verdict(done()), Publish_Verdict.Publish)
	c := done(); c.literal_done = false
	testing.expect_value(t, publish_verdict(c), Publish_Verdict.Incomplete)
	c = done(); c.word_done = false
	testing.expect_value(t, publish_verdict(c), Publish_Verdict.Incomplete)
	c = done(); c.verified = false
	testing.expect_value(t, publish_verdict(c), Publish_Verdict.Incomplete)
	c = done(); c.pins_same = false
	testing.expect_value(t, publish_verdict(c), Publish_Verdict.Pins)
	c = done(); c.grant_same = false
	testing.expect_value(t, publish_verdict(c), Publish_Verdict.Grant)
	c = done(); c.base_same = false
	testing.expect_value(t, publish_verdict(c), Publish_Verdict.Base)
	c = done(); c.cancelled = true
	testing.expect_value(t, publish_verdict(c), Publish_Verdict.Cancelled)
}

@(test)
only_a_publish_verdict_moves_the_head :: proc(t: ^testing.T) {
	base := Head{exists = true, generation = 3, vector = vec(2, 2)}
	target := vec(3, 2)
	for v in Publish_Verdict {
		got := next_head(base, 4, target, v)
		if v == .Publish {
			testing.expect_value(t, got.generation, u64(4))
			testing.expect(t, got.vector == target)
		} else {
			testing.expect_value(t, got, base)
		}
	}
	none := next_head({}, 1, target, .Incomplete)
	testing.expect(t, !none.exists)
}

@(test)
generation_ids_never_wrap :: proc(t: ^testing.T) {
	n, ok := next_generation(7)
	testing.expect(t, ok && n == 8)
	_, ok = next_generation(max(u64))
	testing.expect(t, !ok)
}

@(test)
sync_refuses_unsafe_bases :: proc(t: ^testing.T) {
	base := Head{exists = true, generation = 1, vector = vec(2, 2)}
	testing.expect_value(t, sync_verdict({}, true, true, vec(2, 2)), Sync_Verdict.Missing_Base)
	testing.expect_value(t, sync_verdict(base, false, true, vec(2, 2)), Sync_Verdict.Bad_Format)
	testing.expect_value(t, sync_verdict(base, true, false, vec(2, 2)), Sync_Verdict.Bad_Binding)
	testing.expect_value(t, sync_verdict(base, true, true, vec(3, 2)), Sync_Verdict.Apply)
	testing.expect_value(t, sync_verdict(base, true, true, vec(1, 2)), Sync_Verdict.Regression)
	changed := vec(2, 2)
	changed.image[0][0] = 9
	testing.expect_value(t, sync_verdict(base, true, true, changed), Sync_Verdict.Changed_Image)
	absent := vec(2, 2)
	absent.present[1] = false
	testing.expect_value(t, sync_verdict(base, true, true, absent), Sync_Verdict.Bad_Binding)
	older := vec(2, 2)
	base.vector.epoch = 5
	testing.expect_value(t, sync_verdict(base, true, true, older), Sync_Verdict.Regression)
}

@(test)
deleted_keys_are_not_live :: proc(t: ^testing.T) {
	testing.expect(t, !live_after(true, false))
	testing.expect(t, live_after(true, true))
	testing.expect(t, live_after(false, true))
	testing.expect(t, !live_after(false, false))
}

@(test)
reads_need_head_scope_authority_and_fresh_vector :: proc(t: ^testing.T) {
	head := Head{exists = true, generation = 1, vector = vec(2, 2)}
	both := [SOURCES]bool{true, true}
	testing.expect_value(t, read_verdict({}, vec(2, 2), both, true), Read_Verdict.Missing)
	testing.expect_value(t, read_verdict(head, vec(2, 2), both, true), Read_Verdict.Allow)
	testing.expect_value(t, read_verdict(head, vec(2, 2), both, false), Read_Verdict.Revoked)
	testing.expect_value(t, read_verdict(head, vec(3, 2), both, true), Read_Verdict.Stale)
	// A narrower request validates only its own component.
	testing.expect_value(t, read_verdict(head, vec(3, 2), {false, true}, true), Read_Verdict.Allow)
	testing.expect_value(t, read_verdict(head, vec(2, 2), {true, false}, true), Read_Verdict.Allow)
	regranted := vec(2, 2)
	regranted.epoch = 2
	testing.expect_value(t, read_verdict(head, regranted, {false, true}, true), Read_Verdict.Stale)
	other := vec(2, 2)
	other.principal = 2
	testing.expect_value(t, read_verdict(head, other, both, true), Read_Verdict.Stale)
	narrow := Head{exists = true, generation = 1, vector = vec(2, 2)}
	narrow.vector.present[1] = false
	testing.expect_value(t, read_verdict(narrow, vec(2, 2), both, true), Read_Verdict.Widening)
	testing.expect_value(t, read_verdict(narrow, vec(2, 2), {true, false}, true), Read_Verdict.Allow)
}

@(test)
hits_need_inventory_fingerprint_and_request :: proc(t: ^testing.T) {
	testing.expect(t, hit_allowed(true, true, true))
	testing.expect(t, !hit_allowed(false, true, true))
	testing.expect(t, !hit_allowed(true, false, true))
	testing.expect(t, !hit_allowed(true, true, false))
}

@(test)
cleanup_never_touches_head_pinned_or_foreign :: proc(t: ^testing.T) {
	testing.expect(t, retire_verdict(true, false, false))
	testing.expect(t, !retire_verdict(true, true, false))
	testing.expect(t, !retire_verdict(true, false, true))
	testing.expect(t, !retire_verdict(false, false, false))
}
