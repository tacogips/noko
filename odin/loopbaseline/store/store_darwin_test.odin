#+test
#+build darwin
package loopbaselinestore

// Real private files. The gate passes one fresh private directory per case
// below LB_ROOT. A missing root fails closed.

import "core:strings"
import "core:sys/posix"
import "core:testing"
import lb ".."
import lv "../../loopviews"

ROOT :: #config(LB_ROOT, "")

@(private = "file")
case_root :: proc(t: ^testing.T, name: string) -> string {
	testing.expect(t, ROOT != "", "LB_ROOT is required")
	path := strings.concatenate({ROOT, "/", name}, context.temp_allocator)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	testing.expect(t, posix.mkdir(cpath, {.IRUSR, .IWUSR, .IXUSR}) == .OK, "case directory must be new")
	return path
}

@(private = "file")
proposed :: proc(id: u64) -> (row: lb.Row) {
	row.present, row.generation = true, 1
	e := &row.evidence
	e.id, e.revision, e.n_gates = id, 5, 1
	e.contract.definition[0] = 9
	e.gates[0] = {lv.Decision.Passed, 2, 1}
	_ = lb.note_set(&row.note, "kept")
	return
}

@(private = "file")
publish :: proc(t: ^testing.T, s: ^Store, expected: u64, row: ^lb.Row) {
	testing.expect_value(t, begin(s), Reason.None)
	changed, reason := stage(s, expected, row)
	testing.expect(t, changed == 1 && reason == .None)
	testing.expect_value(t, commit(s), Reason.None)
}

@(test)
competing_writers_commit_at_most_once :: proc(t: ^testing.T) {
	root := case_root(t, "writers")
	definition: [32]u8
	definition[0] = 9
	a, b: Store
	testing.expect_value(t, open(&a, root, definition, true), Reason.None)
	testing.expect_value(t, open(&b, root, definition, true), Reason.None)
	defer _ = close(&a)
	defer _ = close(&b)
	seen: lb.Row
	testing.expect_value(t, read(&b, &seen), Reason.None)
	testing.expect_value(t, seen, lb.Row{})
	testing.expect_value(t, create(&a), Reason.None)
	testing.expect_value(t, create(&b), Reason.None)
	first, second := proposed(1), proposed(2)
	testing.expect_value(t, begin(&a), Reason.None)
	testing.expect_value(t, begin(&b), Reason.Busy)
	changed, reason := stage(&a, 0, &first)
	testing.expect(t, changed == 1 && reason == .None)
	testing.expect_value(t, commit(&a), Reason.None)
	// The loser observed generation zero. Its conditional change affects no row.
	testing.expect_value(t, begin(&b), Reason.None)
	changed, reason = stage(&b, 0, &second)
	testing.expect(t, changed == 0 && reason == .None)
	testing.expect(t, rollback(&b))
	testing.expect_value(t, read(&b, &seen), Reason.None)
	testing.expect(t, seen == first)
}

@(test)
rollback_reopen_clear_and_other_definitions :: proc(t: ^testing.T) {
	root := case_root(t, "reopen")
	definition, other: [32]u8
	definition[0], other[0] = 9, 8
	s: Store
	testing.expect_value(t, open(&s, root, definition, true), Reason.None)
	testing.expect_value(t, create(&s), Reason.None)
	first := proposed(1)
	publish(t, &s, 0, &first)
	second := proposed(2)
	second.generation = 2
	testing.expect_value(t, begin(&s), Reason.None)
	_, _ = stage(&s, 1, &second)
	// Closing with an open transaction rolls back.
	testing.expect(t, close(&s))
	seen: lb.Row
	testing.expect_value(t, open(&s, root, other, false), Reason.None)
	testing.expect_value(t, read(&s, &seen), Reason.None)
	testing.expect_value(t, seen, lb.Row{})
	testing.expect(t, close(&s))
	testing.expect_value(t, open(&s, root, definition, true), Reason.None)
	testing.expect_value(t, read(&s, &seen), Reason.None)
	testing.expect(t, seen == first)
	cleared := lb.Row{generation = 2}
	publish(t, &s, 1, &cleared)
	testing.expect_value(t, read(&s, &seen), Reason.None)
	testing.expect(t, !seen.present && seen.generation == 2)
	testing.expect(t, close(&s))
}

@(test)
damaged_and_unsafe_files_are_never_absent :: proc(t: ^testing.T) {
	root := case_root(t, "damage")
	definition: [32]u8
	definition[0] = 9
	s: Store
	testing.expect_value(t, open(&s, root, definition, true), Reason.None)
	testing.expect_value(t, create(&s), Reason.None)
	first := proposed(1)
	publish(t, &s, 0, &first)
	testing.expect_value(t, execute(s.db, "UPDATE baselines SET generation=7"), Reason.None)
	seen: lb.Row
	testing.expect_value(t, read(&s, &seen), Reason.Corrupt)
	testing.expect_value(t, execute(s.db, "PRAGMA user_version=2"), Reason.None)
	testing.expect(t, close(&s))
	testing.expect_value(t, open(&s, root, definition, false), Reason.Version)
	path := strings.concatenate({root, "/", LEAF}, context.temp_allocator)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	testing.expect(t, posix.chmod(cpath, {.IRUSR, .IWUSR, .IRGRP}) == .OK)
	testing.expect_value(t, open(&s, root, definition, false), Reason.Unsafe)
	testing.expect(t, posix.chmod(cpath, {.IRUSR, .IWUSR}) == .OK)
	testing.expect(t, posix.truncate(cpath, 0) == .OK)
	testing.expect_value(t, open(&s, root, definition, false), Reason.Corrupt)
}
