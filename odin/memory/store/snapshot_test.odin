#+test
#+build darwin
package memorystore

import memory ".."
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
make_root :: proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil && len(string(base)) > 0)
	buf: [512]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/memory-snap.XXXXXX", string(base)))
	if base == nil || n == 0 || posix.mkdtemp(raw_data(buf[:])) == nil {
		testing.fail_now(t, "cannot create the private test directory")
	}
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

@(private = "file")
drop_root :: proc(root: string) {
	for name in ([]string{"memory.sqlite", "memory.sqlite-journal"}) {
		posix.unlink(strings.clone_to_cstring(fmt.tprintf("%s/%s", root, name), context.temp_allocator))
	}
	posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator))
}

@(private = "file")
write :: proc(root, scope, key: string, verb: memory.Verb, expected: u64, delivery, value: string) -> Error {
	_, _, err := mutate(root, memory.Request{scope = scope, key = key, delivery = delivery, verb = verb, expected = expected}, transmute([]u8)value)
	return err
}

@(private = "file")
soon :: proc(secs: u64) -> u64 {
	now, _ := wall_now()
	return now + secs
}

@(private = "file")
read_value :: proc(t: ^testing.T, root, scope, key: string, version: u64) -> string {
	v, err := get(root, scope, key, version, context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	return string(v)
}

@(private = "file")
epoch_of :: proc(t: ^testing.T, root, scope: string) -> u64 {
	e, rows, err := snapshot_list(root, scope, "", 32, context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	_ = rows
	return e
}

@(test)
capture_restore_appends_and_never_rolls_back :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	testing.expect_value(t, write(root, "a", "k", .Put, 0, "d1", "alpha"), Error.None)
	// A version 1 store lists its computed epoch without migration.
	testing.expect_value(t, epoch_of(t, root, "a"), u64(1))
	h, err := snapshot_capture(root, "a", "s1", 1, "c1", soon(3600), context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, h.epoch, u64(1))
	testing.expect_value(t, h.count, u64(1))
	testing.expect_value(t, epoch_of(t, root, "a"), u64(1))
	testing.expect_value(t, write(root, "a", "k", .Update, 1, "d2", "beta"), Error.None)
	testing.expect_value(t, write(root, "a", "j", .Put, 0, "d3", "extra"), Error.None)
	testing.expect_value(t, epoch_of(t, root, "a"), u64(3))
	res, rerr := snapshot_restore(root, "a", "s1", 3, "r1", context.temp_allocator)
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, res.expected, u64(3))
	testing.expect_value(t, res.committed, u64(4))
	testing.expect_value(t, res.changed, u64(2))
	testing.expect_value(t, read_value(t, root, "a", "k", 0), "alpha")
	testing.expect_value(t, read_value(t, root, "a", "k", 2), "beta")
	_, gerr := get(root, "a", "j", 0, context.temp_allocator)
	testing.expect_value(t, gerr, Error.Not_Found)
	rows, herr := history(root, "a", "k", 0, 10, context.temp_allocator)
	testing.expect_value(t, herr, Error.None)
	testing.expect_value(t, len(rows), 3)
	testing.expect_value(t, epoch_of(t, root, "a"), u64(4))
}

@(test)
exact_retry_returns_the_first_answer_after_later_writes :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
	exp := soon(3600)
	h1, _ := snapshot_capture(root, "a", "s1", 1, "c1", exp, context.temp_allocator)
	_ = write(root, "a", "k", .Update, 1, "d2", "beta")
	h2, err := snapshot_capture(root, "a", "s1", 1, "c1", exp, context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, h2, h1)
	// A changed tuple under the same delivery conflicts.
	_, err = snapshot_capture(root, "a", "s2", 1, "c1", exp, context.temp_allocator)
	testing.expect_value(t, err, Error.Conflict)
	_, err = snapshot_capture(root, "a", "s1", 1, "c1", exp + 1, context.temp_allocator)
	testing.expect_value(t, err, Error.Conflict)
	r1, rerr := snapshot_restore(root, "a", "s1", 2, "r1", context.temp_allocator)
	testing.expect_value(t, rerr, Error.None)
	_ = write(root, "a", "k", .Update, 3, "d3", "gamma")
	again, rerr2 := snapshot_restore(root, "a", "s1", 2, "r1", context.temp_allocator)
	testing.expect_value(t, rerr2, Error.None)
	testing.expect_value(t, again, r1)
	testing.expect_value(t, read_value(t, root, "a", "k", 0), "gamma")
	// Same delivery with another snapshot or epoch conflicts.
	_, rerr3 := snapshot_restore(root, "a", "s1", 3, "r1", context.temp_allocator)
	testing.expect_value(t, rerr3, Error.Conflict)
}

@(test)
stale_restore_conflicts_even_after_aba :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
	_, _ = snapshot_capture(root, "a", "s1", 1, "c1", soon(3600), context.temp_allocator)
	_ = write(root, "a", "k", .Update, 1, "d2", "beta")
	_ = write(root, "a", "k", .Update, 2, "d3", "alpha")
	_, err := snapshot_restore(root, "a", "s1", 1, "r1", context.temp_allocator)
	testing.expect_value(t, err, Error.Conflict)
	// The current epoch restores. Equal bytes change nothing yet invalidate once.
	res, err2 := snapshot_restore(root, "a", "s1", 3, "r2", context.temp_allocator)
	testing.expect_value(t, err2, Error.None)
	testing.expect_value(t, res.changed, u64(0))
	testing.expect_value(t, res.committed, u64(4))
}

@(test)
empty_capture_binary_and_empty_values_and_recreation :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_ = write(root, "a", "seed", .Put, 0, "d0", "x")
	_ = write(root, "a", "seed", .Delete, 1, "d00", "")
	// Capture in a scope with no keys is valid in an existing store.
	h, err := snapshot_capture(root, "b", "empty", 0, "c0", soon(60), context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, h.count, u64(0))
	_ = write(root, "b", "k", .Put, 0, "e1", "")
	res, rerr := snapshot_restore(root, "b", "empty", 1, "r0", context.temp_allocator)
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, res.changed, u64(1))
	_, gerr := get(root, "b", "k", 0, context.temp_allocator)
	testing.expect_value(t, gerr, Error.Not_Found)
	// A deleted key at capture and a live key now delete. Empty live bytes recreate.
	_ = write(root, "a", "e", .Put, 0, "f1", "")
	_, err = snapshot_capture(root, "a", "full", 3, "c2", soon(60), context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	_ = write(root, "a", "e", .Delete, 1, "f2", "")
	res2, rerr2 := snapshot_restore(root, "a", "full", 4, "r2", context.temp_allocator)
	testing.expect_value(t, rerr2, Error.None)
	testing.expect_value(t, res2.changed, u64(1))
	v, verr := get(root, "a", "e", 0, context.temp_allocator)
	testing.expect_value(t, verr, Error.None)
	testing.expect_value(t, len(v), 0)
	// Recreation continues versions.
	rows, _ := history(root, "a", "e", 0, 10, context.temp_allocator)
	testing.expect_value(t, len(rows), 3)
}

@(test)
scopes_are_isolated :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
	_ = write(root, "b", "k", .Put, 0, "d2", "other")
	_, err := snapshot_capture(root, "a", "s1", 1, "c1", soon(3600), context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	// The same ID is free in another scope and the foreign ID looks missing.
	_, _, ierr := snapshot_inspect(root, "b", "s1", context.temp_allocator)
	testing.expect_value(t, ierr, Error.Not_Found)
	_, rerr := snapshot_restore(root, "b", "s1", 1, "r1", context.temp_allocator)
	testing.expect_value(t, rerr, Error.Not_Found)
	_, err = snapshot_capture(root, "b", "s1", 1, "c1", soon(3600), context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	_ = write(root, "a", "k", .Update, 1, "d3", "alpha2")
	testing.expect_value(t, epoch_of(t, root, "b"), u64(1))
	res, rerr2 := snapshot_restore(root, "a", "s1", 2, "r1", context.temp_allocator)
	testing.expect_value(t, rerr2, Error.None)
	testing.expect_value(t, res.committed, u64(3))
	testing.expect_value(t, epoch_of(t, root, "b"), u64(1))
	testing.expect_value(t, read_value(t, root, "b", "k", 0), "other")
}

@(test)
list_pages_in_binary_id_order_and_inspect_is_sorted :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_ = write(root, "a", "z", .Put, 0, "d1", "1")
	_ = write(root, "a", "m", .Put, 0, "d2", "2")
	for id, i in ([]string{"b", "B", "a", "_"}) {
		_, err := snapshot_capture(root, "a", id, 2, fmt.tprintf("c%d", i), soon(3600), context.temp_allocator)
		testing.expect_value(t, err, Error.None)
	}
	_, rows, err := snapshot_list(root, "a", "", 2, context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(rows), 2)
	if len(rows) == 2 {
		testing.expect_value(t, header_id(&rows[0]), "B")
		testing.expect_value(t, header_id(&rows[1]), "_")
		_, next, err2 := snapshot_list(root, "a", header_id(&rows[1]), 10, context.temp_allocator)
		testing.expect_value(t, err2, Error.None)
		testing.expect_value(t, len(next), 2)
		if len(next) == 2 {
			testing.expect_value(t, header_id(&next[0]), "a")
			testing.expect_value(t, header_id(&next[1]), "b")
		}
	}
	h, members, ierr := snapshot_inspect(root, "a", "a", context.temp_allocator)
	testing.expect_value(t, ierr, Error.None)
	testing.expect_value(t, h.count, u64(2))
	if len(members) == 2 {
		testing.expect_value(t, memory.entry_key(&members[0]), "m")
		testing.expect_value(t, memory.entry_key(&members[1]), "z")
	}
	// A reused ID conflicts.
	_, uerr := snapshot_capture(root, "a", "a", 2, "c9", soon(3600), context.temp_allocator)
	testing.expect_value(t, uerr, Error.Conflict)
}

@(test)
bad_expiry_and_stale_capture_are_rejected :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
	_, err := snapshot_capture(root, "a", "s1", 1, "c1", soon(0), context.temp_allocator)
	testing.expect_value(t, err, Error.Invalid)
	_, err = snapshot_capture(root, "a", "s1", 1, "c1", soon(memory.MAX_TTL + 10), context.temp_allocator)
	testing.expect_value(t, err, Error.Invalid)
	_, err = snapshot_capture(root, "a", "s1", 0, "c1", soon(60), context.temp_allocator)
	testing.expect_value(t, err, Error.Conflict)
	// Nothing was written and a v1 store stays v1.
	testing.expect_value(t, epoch_of(t, root, "a"), u64(1))
	ver, _ := user_version(root)
	testing.expect_value(t, ver, i64(1))
}

@(private = "file")
user_version :: proc(root: string) -> (i64, Error) {
	c, err := open_conn(root, .Read)
	if err != .None {
		return 0, err
	}
	defer close_conn(&c)
	return c.version, .None
}

@(test)
upgrade_is_one_way_and_keeps_revisions :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
	_ = write(root, "a", "k", .Delete, 1, "d2", "")
	_ = write(root, "a", "k", .Put, 2, "d3", "again")
	_, err := snapshot_capture(root, "a", "s1", 3, "c1", soon(60), context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	ver, _ := user_version(root)
	testing.expect_value(t, ver, i64(2))
	// The revisions table is unmodified and old history still reads.
	testing.expect_value(t, read_value(t, root, "a", "k", 1), "alpha")
	testing.expect_value(t, epoch_of(t, root, "a"), u64(3))
	// An ordinary write advances the epoch once, a replay advances nothing.
	testing.expect_value(t, write(root, "a", "k", .Update, 3, "d4", "x"), Error.None)
	testing.expect_value(t, epoch_of(t, root, "a"), u64(4))
	testing.expect_value(t, write(root, "a", "k", .Update, 3, "d4", "x"), Error.None)
	testing.expect_value(t, epoch_of(t, root, "a"), u64(4))
	// A stale write fails and advances nothing.
	testing.expect_value(t, write(root, "a", "k", .Update, 3, "d5", "y"), Error.Conflict)
	testing.expect_value(t, epoch_of(t, root, "a"), u64(4))
}

@(test)
corrupt_history_is_detected_before_use :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
	_, err := snapshot_capture(root, "a", "s1", 1, "c1", soon(3600), context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	// A bad manifest count is corruption, never a shorter history.
	testing.expect(t, raw_sql(root, "PRAGMA foreign_keys=OFF", "UPDATE snapshots SET manifest=zeroblob(32)"))
	_, _, ierr := snapshot_inspect(root, "a", "s1", context.temp_allocator)
	testing.expect_value(t, ierr, Error.Corrupt)
	_, rerr := snapshot_restore(root, "a", "s1", 1, "r1", context.temp_allocator)
	testing.expect_value(t, rerr, Error.Corrupt)
	// A dropped member row is corruption.
	root2 := make_root(t)
	defer drop_root(root2)
	_ = write(root2, "a", "k", .Put, 0, "d1", "alpha")
	_, _ = snapshot_capture(root2, "a", "s1", 1, "c1", soon(3600), context.temp_allocator)
	testing.expect(t, raw_sql(root2, "DELETE FROM members"))
	_, _, ierr2 := snapshot_inspect(root2, "a", "s1", context.temp_allocator)
	testing.expect_value(t, ierr2, Error.Corrupt)
	// A malformed schema fails closed.
	root3 := make_root(t)
	defer drop_root(root3)
	_ = write(root3, "a", "k", .Put, 0, "d1", "alpha")
	_, _ = snapshot_capture(root3, "a", "s1", 1, "c1", soon(3600), context.temp_allocator)
	testing.expect(t, raw_sql(root3, "CREATE TABLE extra (x INTEGER)"))
	_, _, lerr := snapshot_list(root3, "a", "", 32, context.temp_allocator)
	testing.expect_value(t, lerr, Error.Corrupt)
	// An unknown version fails closed.
	root4 := make_root(t)
	defer drop_root(root4)
	_ = write(root4, "a", "k", .Put, 0, "d1", "alpha")
	testing.expect(t, raw_sql(root4, "PRAGMA user_version=3"))
	_, _, lerr2 := snapshot_list(root4, "a", "", 32, context.temp_allocator)
	testing.expect_value(t, lerr2, Error.Corrupt)
	testing.expect(t, raw_sql(root4, "PRAGMA user_version=4"))
	_, _, lerr3 := snapshot_list(root4, "a", "", 32, context.temp_allocator)
	testing.expect_value(t, lerr3, Error.Corrupt)
}

// One shared store through both contracts. The first feature is installed and
// exercised, then the other one is added under the same ID.
@(private = "file")
cross_journey :: proc(t: ^testing.T, scoped_first: bool) {
	root := make_root(t)
	defer drop_root(root)
	testing.expect_value(t, write(root, "a", "k", .Put, 0, "d1", "alpha"), Error.None)
	exp := soon(3600)
	first: Header
	if scoped_first {
		h, err := snapshot_capture(root, "a", "s", 1, "c1", exp, context.temp_allocator)
		testing.expect_value(t, err, Error.None)
		first = h
		ver, _ := user_version(root)
		testing.expect_value(t, ver, i64(SCHEMA_VERSION_SCOPED))
		// Probes of the absent feature refuse and install nothing.
		_, qerr := query(root, "a", "", 10)
		testing.expect_value(t, qerr, Error.Stale)
		_, gerr := snapshot_get(root, "a", "s", "k", context.temp_allocator)
		testing.expect_value(t, gerr, Error.Not_Found)
		testing.expect_value(t, set_pin(root, "a", "s", true), Error.Not_Found)
		ver, _ = user_version(root)
		testing.expect_value(t, ver, i64(SCHEMA_VERSION_SCOPED))
		_, _, _, serr := snapshot(root, "a", "s")
		testing.expect_value(t, serr, Error.None)
	} else {
		_, _, _, serr := snapshot(root, "a", "s")
		testing.expect_value(t, serr, Error.None)
		ver, _ := user_version(root)
		testing.expect_value(t, ver, i64(SCHEMA_VERSION_RETENTION))
		testing.expect_value(t, epoch_of(t, root, "a"), u64(1))
		_, _, ierr := snapshot_inspect(root, "a", "s", context.temp_allocator)
		testing.expect_value(t, ierr, Error.Not_Found)
		_, rerr := snapshot_restore(root, "a", "s", 1, "r0", context.temp_allocator)
		testing.expect_value(t, rerr, Error.Not_Found)
		ver, _ = user_version(root)
		testing.expect_value(t, ver, i64(SCHEMA_VERSION_RETENTION))
		h, err := snapshot_capture(root, "a", "s", 1, "c1", exp, context.temp_allocator)
		testing.expect_value(t, err, Error.None)
		first = h
	}
	ver, _ := user_version(root)
	testing.expect_value(t, ver, i64(SCHEMA_VERSION_COMBINED))
	_, members, ierr := snapshot_inspect(root, "a", "s", context.temp_allocator)
	testing.expect_value(t, ierr, Error.None)
	testing.expect_value(t, len(members), 1)
	kept, kerr := snapshot_get(root, "a", "s", "k", context.temp_allocator)
	testing.expect_value(t, kerr, Error.None)
	testing.expect_value(t, string(kept), "alpha")

	// Shared and unique staged bytes, then writes, an index and a plan.
	testing.expect_value(t, set_pin(root, "a", "s", true), Error.None)
	testing.expect_value(t, write(root, "b", "k", .Put, 0, "b1", "alpha"), Error.None)
	_, e1 := stage(root, "a", "shared", transmute([]u8)string("alpha"))
	testing.expect_value(t, e1, Error.None)
	orphan, e2 := stage(root, "a", "unique", transmute([]u8)string("only staged"))
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, write(root, "a", "k", .Update, 1, "d2", "beta"), Error.None)
	testing.expect_value(t, write(root, "a", "new", .Put, 0, "d3", "added"), Error.None)
	_, merr := rebuild(root)
	testing.expect_value(t, merr, Error.None)
	before, perr := gc_dry_run(root, {}, false, 100, context.temp_allocator)
	testing.expect_value(t, perr, Error.None)
	testing.expect_value(t, len(before.candidates), 0)

	res, rerr := snapshot_restore(root, "a", "s", 3, "r1", context.temp_allocator)
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, res.committed, u64(4))
	testing.expect_value(t, res.changed, u64(2))
	testing.expect_value(t, read_value(t, root, "a", "k", 0), "alpha")
	testing.expect_value(t, read_value(t, root, "a", "k", 2), "beta")
	rows, herr := history(root, "a", "k", 0, 10, context.temp_allocator)
	testing.expect_value(t, herr, Error.None)
	testing.expect_value(t, len(rows), 3)
	_, gone := get(root, "a", "new", 0, context.temp_allocator)
	testing.expect_value(t, gone, Error.Not_Found)
	// The restore children invalidate the index and every earlier plan.
	_, qerr := query(root, "a", "", 10)
	testing.expect_value(t, qerr, Error.Stale)
	_, aerr := gc_apply(root, before.token, {}, false, 100, context.temp_allocator)
	testing.expect_value(t, aerr, Error.Conflict)
	_, merr = rebuild(root)
	testing.expect_value(t, merr, Error.None)
	keys, qerr2 := query(root, "a", "", 10, context.temp_allocator)
	testing.expect_value(t, qerr2, Error.None)
	testing.expect_value(t, len(keys), 1)
	again, rerr2 := snapshot_restore(root, "a", "s", 3, "r1", context.temp_allocator)
	testing.expect_value(t, rerr2, Error.None)
	testing.expect_value(t, again, res)
	// A childless restore advances the epoch and keeps the index.
	noop, rerr3 := snapshot_restore(root, "a", "s", 4, "r2", context.temp_allocator)
	testing.expect_value(t, rerr3, Error.None)
	testing.expect_value(t, noop.changed, u64(0))
	testing.expect_value(t, epoch_of(t, root, "a"), u64(5))
	_, qerr3 := query(root, "a", "", 10, context.temp_allocator)
	testing.expect_value(t, qerr3, Error.None)

	testing.expect_value(t, set_pin(root, "a", "s", false), Error.None)
	// Expiry hides the scoped pin and frees nothing.
	testing.expect(t, raw_sql(root, "UPDATE epochs SET floor=9223372036854775807 WHERE scope='a'"))
	_, _, xerr := snapshot_inspect(root, "a", "s", context.temp_allocator)
	testing.expect_value(t, xerr, Error.Not_Found)
	ack, cerr := snapshot_capture(root, "a", "s", 1, "c1", exp, context.temp_allocator)
	testing.expect_value(t, cerr, Error.None)
	testing.expect_value(t, ack, first)
	testing.expect_value(t, release(root, "a", "shared"), Error.None)
	testing.expect_value(t, release(root, "a", "unique"), Error.None)
	plan, perr2 := gc_dry_run(root, {}, false, 100, context.temp_allocator)
	testing.expect_value(t, perr2, Error.None)
	testing.expect_value(t, len(plan.candidates), 1)
	if len(plan.candidates) == 1 {
		testing.expect(t, plan.candidates[0] == orphan)
	}
	applied, aerr2 := gc_apply(root, plan.token, {}, false, 100, context.temp_allocator)
	testing.expect_value(t, aerr2, Error.None)
	testing.expect_value(t, applied.deleted, 1)

	// Both histories, both snapshot reads and the foreign scope survive.
	testing.expect_value(t, read_value(t, root, "a", "k", 1), "alpha")
	testing.expect_value(t, read_value(t, root, "a", "k", 2), "beta")
	testing.expect_value(t, read_value(t, root, "b", "k", 0), "alpha")
	testing.expect_value(t, epoch_of(t, root, "b"), u64(1))
	kept, kerr = snapshot_get(root, "a", "s", "k", context.temp_allocator)
	testing.expect_value(t, kerr, Error.None)
	testing.expect_value(t, string(kept), "alpha")
}

@(test)
scoped_then_retention_share_one_store :: proc(t: ^testing.T) {
	cross_journey(t, true)
}

@(test)
retention_then_scoped_share_one_store :: proc(t: ^testing.T) {
	cross_journey(t, false)
}

// A combined store after one restore with one changed child.
@(private = "file")
combined_root :: proc(t: ^testing.T) -> string {
	root := make_root(t)
	_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
	_, err := snapshot_capture(root, "a", "s", 1, "c1", soon(3600), context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	_, _, _, serr := snapshot(root, "a", "s")
	testing.expect_value(t, serr, Error.None)
	_ = write(root, "a", "k", .Update, 1, "d2", "beta")
	_, rerr := snapshot_restore(root, "a", "s", 2, "r1", context.temp_allocator)
	testing.expect_value(t, rerr, Error.None)
	// An active output, so output owners and roots can be damaged too.
	_, oerr := stage(root, "a", "o", transmute([]u8)string("alpha"))
	testing.expect_value(t, oerr, Error.None)
	return root
}

@(test)
combined_corruption_is_refused_before_effects :: proc(t: ^testing.T) {
	damage := [?]cstring {
		// Catalog and tag.
		"PRAGMA user_version=2",
		"PRAGMA user_version=4",
		"CREATE TABLE extra (x INTEGER)",
		"DROP INDEX scoped_members_digest",
		"DROP TABLE outputs",
		"DELETE FROM meta",
		"DELETE FROM retention",
		// Records and links of either feature.
		"UPDATE scoped_snapshots SET manifest=zeroblob(32)",
		"DELETE FROM members",
		"UPDATE epochs SET epoch=epoch+1",
		"UPDATE meta SET value=value+1",
		"DELETE FROM restore_children",
		"UPDATE restore_children SET idx=1",
		"UPDATE snapshots SET seal=zeroblob(32)",
		"UPDATE restore_children SET key='zz'",
		"UPDATE restore_children SET delivery='.r9.0'",
		"UPDATE outputs SET scope='a b'",
		"UPDATE outputs SET digest=zeroblob(32)",
		"UPDATE blobs SET bytes=zeroblob(length(bytes)) WHERE size=5",
	}
	for sql in damage {
		root := combined_root(t)
		defer drop_root(root)
		testing.expectf(t, raw_sql(root, "PRAGMA foreign_keys=OFF", sql), "damage %s", sql)
		rows := count_rows(root, "SELECT count(*) FROM blobs")
		_, perr := gc_dry_run(root, {}, false, 100, context.temp_allocator)
		testing.expectf(t, perr == .Corrupt, "dry run after %s", sql)
		_, aerr := gc_apply(root, {}, {}, false, 100, context.temp_allocator)
		testing.expectf(t, aerr == .Corrupt, "apply after %s", sql)
		testing.expectf(t, count_rows(root, "SELECT count(*) FROM blobs") == rows, "blobs after %s", sql)
	}
}

@(test)
failed_upgrades_roll_back_the_whole_change :: proc(t: ^testing.T) {
	// A broken retention seal stops the scoped upgrade.
	root := make_root(t)
	defer drop_root(root)
	_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
	_, _, _, serr := snapshot(root, "a", "s")
	testing.expect_value(t, serr, Error.None)
	testing.expect(t, raw_sql(root, "UPDATE snapshots SET seal=zeroblob(32)"))
	objects := count_rows(root, "SELECT count(*) FROM sqlite_master")
	_, err := snapshot_capture(root, "a", "s", 1, "c1", soon(60), context.temp_allocator)
	testing.expect_value(t, err, Error.Corrupt)
	testing.expect_value(t, count_rows(root, "SELECT count(*) FROM sqlite_master"), objects)
	ver, _ := user_version(root)
	testing.expect_value(t, ver, i64(SCHEMA_VERSION_RETENTION))
	// A broken scoped manifest stops the retention upgrade.
	root2 := make_root(t)
	defer drop_root(root2)
	_ = write(root2, "a", "k", .Put, 0, "d1", "alpha")
	_, cerr := snapshot_capture(root2, "a", "s", 1, "c1", soon(60), context.temp_allocator)
	testing.expect_value(t, cerr, Error.None)
	testing.expect(t, raw_sql(root2, "UPDATE snapshots SET manifest=zeroblob(32)"))
	objects = count_rows(root2, "SELECT count(*) FROM sqlite_master")
	_, rerr := rebuild(root2)
	testing.expect_value(t, rerr, Error.Corrupt)
	testing.expect_value(t, count_rows(root2, "SELECT count(*) FROM sqlite_master"), objects)
	ver, _ = user_version(root2)
	testing.expect_value(t, ver, i64(SCHEMA_VERSION_SCOPED))
}

when FAULTS {
	// The failure comes after the new tables, rows and tag are written, so the
	// whole upgrade has to roll back with the triggering operation.
	@(test)
	interrupted_upgrades_roll_back_schema_rows_and_version :: proc(t: ^testing.T) {
		defer {
			hook = nil
		}
		fail_after_row :: proc(point: Fault_Point) -> Error {
			return .Io if point == .After_Row else .None
		}
		// Scoped version 2, stopped while retention is added.
		root := make_root(t)
		defer drop_root(root)
		_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
		exp := soon(3600)
		_, cerr := snapshot_capture(root, "a", "s", 1, "c1", exp, context.temp_allocator)
		testing.expect_value(t, cerr, Error.None)
		objects := count_rows(root, "SELECT count(*) FROM sqlite_master")
		hook = fail_after_row
		_, _, _, serr := snapshot(root, "a", "s")
		testing.expect_value(t, serr, Error.Io)
		hook = nil
		testing.expect_value(t, count_rows(root, "SELECT count(*) FROM sqlite_master"), objects)
		testing.expect_value(t, count_rows(root, "SELECT count(*) FROM sqlite_master WHERE name IN ('scoped_snapshots','scoped_members_digest','retention')"), i64(0))
		ver, _ := user_version(root)
		testing.expect_value(t, ver, i64(SCHEMA_VERSION_SCOPED))
		_, members, ierr := snapshot_inspect(root, "a", "s", context.temp_allocator)
		testing.expect_value(t, ierr, Error.None)
		testing.expect_value(t, len(members), 1)
		_, _, _, serr = snapshot(root, "a", "s")
		testing.expect_value(t, serr, Error.None)
		ver, _ = user_version(root)
		testing.expect_value(t, ver, i64(SCHEMA_VERSION_COMBINED))

		// Retention version 2, stopped while the scoped tables are added.
		root2 := make_root(t)
		defer drop_root(root2)
		_ = write(root2, "a", "k", .Put, 0, "d1", "alpha")
		_, seal, _, kerr := snapshot(root2, "a", "s")
		testing.expect_value(t, kerr, Error.None)
		objects = count_rows(root2, "SELECT count(*) FROM sqlite_master")
		generation := count_rows(root2, "SELECT generation FROM retention")
		hook = fail_after_row
		_, herr := snapshot_capture(root2, "a", "s", 1, "c1", exp, context.temp_allocator)
		testing.expect_value(t, herr, Error.Io)
		hook = nil
		testing.expect_value(t, count_rows(root2, "SELECT count(*) FROM sqlite_master"), objects)
		testing.expect_value(t, count_rows(root2, "SELECT count(*) FROM sqlite_master WHERE name IN ('epochs','members','receipts','meta')"), i64(0))
		testing.expect_value(t, count_rows(root2, "SELECT generation FROM retention"), generation)
		ver, _ = user_version(root2)
		testing.expect_value(t, ver, i64(SCHEMA_VERSION_RETENTION))
		_, again, replayed, aerr := snapshot(root2, "a", "s")
		testing.expect_value(t, aerr, Error.None)
		testing.expect(t, replayed && again == seal)
		_, herr = snapshot_capture(root2, "a", "s", 1, "c1", exp, context.temp_allocator)
		testing.expect_value(t, herr, Error.None)
		ver, _ = user_version(root2)
		testing.expect_value(t, ver, i64(SCHEMA_VERSION_COMBINED))
	}
}

@(private = "file")
count_rows :: proc(root: string, sql: cstring) -> i64 {
	db: rawptr
	path := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, DB_NAME), context.temp_allocator)
	if sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) != SQLITE_OK {
		if db != nil {
			sqlite3_close(db)
		}
		return -1
	}
	defer sqlite3_close(db)
	n, err := scalar(db, sql)
	return n if err == .None else -1
}

@(private = "file")
raw_sql :: proc(root: string, sql: cstring, then: cstring = nil) -> bool {
	db: rawptr
	path := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, DB_NAME), context.temp_allocator)
	if sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) != SQLITE_OK {
		if db != nil {
			sqlite3_close(db)
		}
		return false
	}
	defer sqlite3_close(db)
	if exec(db, sql) != .None {
		return false
	}
	return then == nil || exec(db, then) == .None
}

@(test)
max_length_names_restore :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	long: [128]u8
	for i in 0 ..< len(long) {
		long[i] = 'x'
	}
	name := string(long[:])
	testing.expect_value(t, write(root, name, name, .Put, 0, name, "alpha"), Error.None)
	_, err := snapshot_capture(root, name, name, 1, name, soon(60), context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, write(root, name, name, .Update, 1, "u1", "beta"), Error.None)
	// The capture already owns this operation delivery in the scope, so a restore
	// under it is a changed tuple. It must change nothing.
	_, reused := snapshot_restore(root, name, name, 2, name, context.temp_allocator)
	testing.expect_value(t, reused, Error.Conflict)
	testing.expect_value(t, read_value(t, root, name, name, 0), "beta")
	testing.expect_value(t, epoch_of(t, root, name), u64(2))
	other: [128]u8
	for i in 0 ..< len(other) {
		other[i] = 'y'
	}
	res, rerr := snapshot_restore(root, name, name, 2, string(other[:]), context.temp_allocator)
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, res.changed, u64(1))
	testing.expect_value(t, read_value(t, root, name, name, 0), "alpha")
}

@(test)
active_snapshot_quota_is_enforced_without_eviction :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
	exp := soon(3600)
	for i in 0 ..< memory.MAX_ACTIVE {
		_, err := snapshot_capture(root, "a", fmt.tprintf("s%d", i), 1, fmt.tprintf("c%d", i), exp, context.temp_allocator)
		testing.expect_value(t, err, Error.None)
	}
	_, err := snapshot_capture(root, "a", "over", 1, "cover", exp, context.temp_allocator)
	testing.expect_value(t, err, Error.Resource)
	_, rows, lerr := snapshot_list(root, "a", "", 100, context.temp_allocator)
	testing.expect_value(t, lerr, Error.None)
	testing.expect_value(t, len(rows), memory.MAX_ACTIVE)
	// Ordinary writes continue at the snapshot limit.
	testing.expect_value(t, write(root, "a", "k", .Update, 1, "d2", "beta"), Error.None)
}

when FAULTS {
	@(test)
	expiry_is_exclusive_and_the_clock_cannot_rewind :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		defer {
			clock_override = 0
		}
		clock_override = 1000
		_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
		_, err := snapshot_capture(root, "a", "s1", 1, "c1", 1010, context.temp_allocator)
		testing.expect_value(t, err, Error.None)
		clock_override = 1009
		_, _, ierr := snapshot_inspect(root, "a", "s1", context.temp_allocator)
		testing.expect_value(t, ierr, Error.None)
		// At equality the pin expires. Then rolling the clock back keeps it expired.
		clock_override = 1010
		_, _, ierr = snapshot_inspect(root, "a", "s1", context.temp_allocator)
		testing.expect_value(t, ierr, Error.Not_Found)
		clock_override = 1000
		_, _, ierr = snapshot_inspect(root, "a", "s1", context.temp_allocator)
		testing.expect_value(t, ierr, Error.Not_Found)
		_, rerr := snapshot_restore(root, "a", "s1", 1, "r1", context.temp_allocator)
		testing.expect_value(t, rerr, Error.Not_Found)
		_, rows, lerr := snapshot_list(root, "a", "", 32, context.temp_allocator)
		testing.expect_value(t, lerr, Error.None)
		testing.expect_value(t, len(rows), 0)
		// The exact retry of the capture still returns the first acknowledgement.
		h, cerr := snapshot_capture(root, "a", "s1", 1, "c1", 1010, context.temp_allocator)
		testing.expect_value(t, cerr, Error.None)
		testing.expect_value(t, h.expires, u64(1010))
	}

	@(test)
	interrupted_restore_exposes_the_old_state :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		defer {
			hook = nil
		}
		_ = write(root, "a", "k", .Put, 0, "d1", "alpha")
		_, _ = snapshot_capture(root, "a", "s1", 1, "c1", soon(3600), context.temp_allocator)
		_ = write(root, "a", "k", .Update, 1, "d2", "beta")
		hook = proc(point: Fault_Point) -> Error {
			if point == .After_Row {
				return .Io
			}
			return .None
		}
		_, err := snapshot_restore(root, "a", "s1", 2, "r1", context.temp_allocator)
		testing.expect_value(t, err, Error.Io)
		hook = nil
		testing.expect_value(t, epoch_of(t, root, "a"), u64(2))
		testing.expect_value(t, read_value(t, root, "a", "k", 0), "beta")
		res, rerr := snapshot_restore(root, "a", "s1", 2, "r1", context.temp_allocator)
		testing.expect_value(t, rerr, Error.None)
		testing.expect_value(t, res.committed, u64(3))
	}
}
