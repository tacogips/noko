#+test
package definitionretention

import "core:testing"

@(private = "file")
same :: proc(left, right: []i64) -> bool {
	if len(left) != len(right) {
		return false
	}
	for value, i in left {
		if value != right[i] {
			return false
		}
	}
	return true
}

// Port of definition_retention_preserves_ordered_head_baseline_and_pins.
@(test)
retention_preserves_ordered_base_cursor_and_pins :: proc(t: ^testing.T) {
	branch := []i64{1, 2, 3, 4, 5}
	first := decide(branch, 4, 5, {5, 5}, {2}, 2, context.allocator)
	defer release(&first)
	testing.expect(t, first.status == .Applied && same(first.removed, {3}))
	testing.expect(t, same(first.survivors, {1, 2, 4, 5}) && first.index == 3 && first.revision == 6)
	purge := decide(first.survivors, first.index, first.revision, {5, 6}, {2}, 0, context.allocator)
	defer release(&purge)
	testing.expect(t, purge.status == .Applied && same(purge.removed, {4}))
	testing.expect(t, same(purge.survivors, {1, 2, 5}) && purge.index == 2 && purge.version == 5)
	again := decide(purge.survivors, purge.index, purge.revision, {5, 7}, {2}, 0, context.allocator)
	defer release(&again)
	testing.expect(t, again.status == .Unchanged && len(again.removed) == 0 && again.revision == 7)
}

@(test)
retention_protects_the_cursor_and_removes_redo :: proc(t: ^testing.T) {
	undone := decide({1, 2, 3}, 1, 4, {2, 4}, nil, 0, context.allocator)
	defer release(&undone)
	testing.expect(t, undone.status == .Applied && same(undone.removed, {3}))
	testing.expect(t, undone.index == 1 && undone.version == 2 && undone.revision == 5)
	recent := decide({1, 2, 3, 4}, 0, 6, {1, 6}, nil, 1, context.allocator)
	defer release(&recent)
	testing.expect(t, same(recent.removed, {2, 3}) && same(recent.survivors, {1, 4}))
	large := decide({1, 2, 3}, 2, 3, {3, 3}, nil, max(int), context.allocator)
	defer release(&large)
	testing.expect(t, large.status == .Unchanged)
}

@(test)
retention_refuses_stale_invalid_and_full_states :: proc(t: ^testing.T) {
	stale := decide({1, 2, 3}, 2, 3, {3, 2}, nil, 0, context.allocator)
	testing.expect(t, stale.status == .Stale && stale.storage == nil && stale.revision == 3)
	other := decide({1, 2, 3}, 2, 3, {2, 3}, nil, 0, context.allocator)
	testing.expect(t, other.status == .Stale)
	for bad in ([][]i64{{}, {0, 1}, {1, 1}, {2, 1}, {1, 9}}) {
		refused := decide(bad, 0, 3, {1, 3}, nil, 0, context.allocator)
		testing.expect(t, refused.status == .Invalid && refused.storage == nil)
	}
	foreign_pin := decide({1, 2}, 1, 2, {2, 2}, {7}, 0, context.allocator)
	testing.expect(t, foreign_pin.status == .Invalid)
	outside := decide({1, 2}, 2, 2, {2, 2}, nil, 0, context.allocator)
	testing.expect(t, outside.status == .Invalid)
	full := decide({1, 2, 3}, 2, MAX_REVISION, {3, MAX_REVISION}, nil, 0, context.allocator)
	testing.expect(t, full.status == .Full && full.storage == nil)
}

@(test)
retention_recorded_removal_is_exact_or_refused :: proc(t: ^testing.T) {
	branch := [5]i64{1, 2, 3, 4, 5}
	for removed in ([][]i64{{}, {1}, {3}, {9}, {4, 2}, {2, 2}}) {
		_, _, refused := remove(branch[:], 2, removed)
		testing.expect(t, !refused && branch == [5]i64{1, 2, 3, 4, 5})
	}
	count, cursor, ok := remove(branch[:], 2, {2, 4})
	testing.expect(t, ok && count == 3 && cursor == 1 && same(branch[:count], {1, 3, 5}))
}
