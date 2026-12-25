#+test
package definitionedit

import "core:testing"

@(test)
moves_select_the_adjacent_owned_entry :: proc(t: ^testing.T) {
	branch := []i64{1, 2, 3}
	d := decide(branch, 2, 3, .Undo, {3, 3})
	testing.expect_value(t, d, Decision{.Applied, 1, 3, 2, 4})
	d = decide(branch, 1, 4, .Redo, {2, 4})
	testing.expect_value(t, d, Decision{.Applied, 2, 3, 3, 5})
}

@(test)
ends_and_stale_fences_change_nothing :: proc(t: ^testing.T) {
	branch := []i64{1, 2}
	testing.expect_value(t, decide(branch, 0, 3, .Undo, {1, 3}), Decision{.Empty, 0, 2, 1, 3})
	testing.expect_value(t, decide(branch, 1, 2, .Redo, {2, 2}), Decision{.Empty, 1, 2, 2, 2})
	// Equal content at a returned version cannot defeat a stale revision.
	testing.expect_value(t, decide(branch, 0, 3, .Redo, {1, 1}).status, Status.Stale)
	testing.expect_value(t, decide(branch, 0, 3, .Redo, {2, 3}).status, Status.Stale)
}

@(test)
update_drops_the_redo_suffix :: proc(t: ^testing.T) {
	branch := []i64{1, 2, 3}
	d := decide(branch, 0, 5, .Update, {1, 5})
	testing.expect_value(t, d, Decision{.Applied, 1, 2, 6, 6})
}

@(test)
limits_refuse_before_overflow :: proc(t: ^testing.T) {
	branch := []i64{1}
	testing.expect_value(t, decide(branch, 0, MAX_REVISION - 1, .Update, {1, MAX_REVISION - 1}).status, Status.Applied)
	testing.expect_value(t, decide(branch, 0, MAX_REVISION, .Update, {1, MAX_REVISION}).status, Status.Full)
	testing.expect_value(t, decide(branch, 1, 1, .Undo, {1, 1}).status, Status.Invalid)
	testing.expect_value(t, decide(nil, 0, 1, .Undo, {1, 1}).status, Status.Invalid)
}
