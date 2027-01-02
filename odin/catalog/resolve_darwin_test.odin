#+test
package catalog

import "core:testing"
import "core:sys/posix"

@(private = "file")
DEMO :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
Stuck :: struct {
	stmt, db: rawptr,
}

// Leaves a statement unfinished so that the real close fails.
@(private = "file")
hold_statement :: proc(db: rawptr, data: rawptr) {
	held := (^Stuck)(data)
	held.db = db
	held.stmt, _ = sql_prepare(db, "SELECT 1")
}

@(private = "file")
seed :: proc(t: ^testing.T, root: Verified_Root) -> bool {
	owner, err := open(root, .Init, context.allocator)
	if err != .None { testing.expect(t, false); return false }
	items := [1]Change_Item{{id = "demo", bytes = transmute([]u8)string(DEMO)}}
	key: Request_ID; key[0] = 1
	receipt, e := apply(&owner, Caller{principal = "local", author = true}, key, Change{intent = .Import, items = items[:], reason = "seed"}, context.allocator)
	if e == .None { release_receipt(&receipt) }
	testing.expect(t, e == .None)
	closed := close(&owner)
	testing.expect(t, closed == .None)
	return e == .None && closed == .None
}

@(test)
resolve_reads_live_absent_and_deactivated_without_creating :: proc(t: ^testing.T) {
	store := binding_test_dir(); config := binding_test_dir()
	testing.expect(t, store >= 0 && config >= 0)
	if store < 0 || config < 0 { return }
	defer _ = test_close(store); defer _ = test_close(config)
	root := binding_test_root(store, config)
	ids := []string{"demo", "missing", "demo", "a/b"}
	states: [4]Reference_State

	// No fence exists yet and none may be created.
	testing.expect(t, resolve_references(root, ids, states[:], context.allocator) == .Missing)
	st: posix.stat_t
	testing.expect(t, posix.fstatat(posix.FD(store), "catalog.lock", &st, {.SYMLINK_NOFOLLOW}) != .OK)
	testing.expect(t, posix.fstatat(posix.FD(config), "catalog.authority.lock", &st, {.SYMLINK_NOFOLLOW}) != .OK)

	if !seed(t, root) { return }
	testing.expect(t, resolve_references(root, ids, states[:], context.allocator) == .None)
	testing.expect(t, states == [4]Reference_State{.Live, .Absent, .Live, .Absent})

	// A short result buffer is refused.
	testing.expect(t, resolve_references(root, ids, states[:2], context.allocator) == .Invalid_Input)

	// A journal means recovery, which a reader never performs.
	journal := posix.openat(posix.FD(store), "catalog.sqlite-journal", {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, i32(journal) >= 0)
	_ = posix.close(journal)
	testing.expect(t, resolve_references(root, ids, states[:], context.allocator) == .Busy)
	testing.expect(t, states == [4]Reference_State{})
	testing.expect(t, unlinkat(store, "catalog.sqlite-journal", 0) == 0)

	// A real failed close invalidates the whole batch.
	held: Stuck
	err := resolve_references_with(root, ids, states[:], context.allocator, {before_close = hold_statement, data = &held})
	testing.expect(t, err == .Write_Failed)
	testing.expect(t, states == [4]Reference_State{})
	testing.expect(t, sql_finish(held.stmt) == .None)
	testing.expect(t, sql_close(held.db) == .None)

	// The restored path succeeds again.
	testing.expect(t, resolve_references(root, ids, states[:], context.allocator) == .None)
	testing.expect(t, states[0] == .Live)

	// Delete the definition and read the tombstone.
	owner, oe := open(root, .Existing, context.allocator)
	testing.expect(t, oe == .None)
	if oe != .None { return }
	items := [1]Change_Item{{id = "demo", expected = Snapshot{authority = owner.root.authority, id = "demo", sequence = 1}}}
	key: Request_ID; key[0] = 2
	receipt, de := apply(&owner, Caller{principal = "local", delete = true}, key, Change{intent = .Delete, items = items[:], reason = "drop"}, context.allocator)
	testing.expect(t, de == .None)
	if de == .None { release_receipt(&receipt) }
	testing.expect(t, close(&owner) == .None)
	testing.expect(t, resolve_references(root, ids[:2], states[:2], context.allocator) == .None)
	testing.expect(t, states[0] == .Deactivated && states[1] == .Absent)

	// A wrong root binding reads nothing.
	wrong := root
	wrong.config_inode += 1
	testing.expect(t, resolve_references(wrong, ids, states[:], context.allocator) == .Invalid_Input)
}
