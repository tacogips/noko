#+test
#+build darwin
package memorystore

import memory ".."
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
r_root :: proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil && len(string(base)) > 0)
	buf: [512]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/memory-retention.XXXXXX", string(base)))
	if base == nil || n == 0 || posix.mkdtemp(raw_data(buf[:])) == nil {
		testing.fail_now(t, "cannot create the private test directory")
	}
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

@(private = "file")
r_drop :: proc(root: string) {
	for name in ([]string{"memory.sqlite", "memory.sqlite-journal"}) {
		posix.unlink(strings.clone_to_cstring(fmt.tprintf("%s/%s", root, name), context.temp_allocator))
	}
	posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator))
}

@(private = "file")
r_put :: proc(root, scope, key: string, verb: memory.Verb, expected: u64, delivery, value: string) -> Error {
	_, _, err := mutate(root, memory.Request{scope = scope, key = key, delivery = delivery, verb = verb, expected = expected}, transmute([]u8)value)
	return err
}

@(private = "file")
r_open :: proc(root: string) -> rawptr {
	db: rawptr
	path := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, DB_NAME), context.temp_allocator)
	if sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) != SQLITE_OK {
		if db != nil {
			sqlite3_close(db)
		}
		return nil
	}
	return db
}

@(private = "file")
r_sql :: proc(root: string, sql: cstring) -> bool {
	db := r_open(root)
	if db == nil {
		return false
	}
	defer sqlite3_close(db)
	return exec(db, sql) == .None
}

@(private = "file")
r_scalar :: proc(root: string, sql: cstring) -> i64 {
	db := r_open(root)
	if db == nil {
		return -1
	}
	defer sqlite3_close(db)
	v, err := scalar(db, sql)
	return v if err == .None else -1
}

@(private = "file")
r_file :: proc(root: string) -> string {
	path := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, DB_NAME), context.temp_allocator)
	fd := posix.open(path, {})
	if fd < 0 {
		return ""
	}
	defer posix.close(fd)
	out: [dynamic]u8
	out.allocator = context.temp_allocator
	buf: [4096]u8
	for {
		n := posix.read(fd, raw_data(buf[:]), uint(len(buf)))
		if n <= 0 {
			break
		}
		append(&out, ..buf[:n])
	}
	return string(out[:])
}

@(private = "file")
r_listing :: proc(root: string) -> string {
	d := posix.opendir(strings.clone_to_cstring(root, context.temp_allocator))
	if d == nil {
		return ""
	}
	defer posix.closedir(d)
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	for {
		ent := posix.readdir(d)
		if ent == nil {
			break
		}
		strings.write_string(&b, string(cstring(rawptr(&ent.d_name[0]))))
		strings.write_byte(&b, '|')
	}
	return strings.to_string(b)
}

@(private = "file")
r_digest :: proc(s: string) -> memory.Digest {
	return memory.digest_of(transmute([]u8)s)
}

@(private = "file")
r_version :: proc(root: string) -> i64 {
	c, err := open_conn(root, .Read)
	defer close_conn(&c)
	return c.version if err == .None else -1
}

@(private = "file")
r_plan :: proc(root: string) -> (Gc_Plan, Error) {
	return gc_dry_run(root, {}, false, 100)
}

// Apply and free the returned plan so checked memory stays balanced.
@(private = "file")
r_apply :: proc(root: string, token: memory.Digest, after: memory.Digest, has_after: bool, limit: int) -> Error {
	p, err := gc_apply(root, token, after, has_after, limit)
	destroy_plan(p)
	return err
}

@(private = "file")
r_has ::proc(plan: Gc_Plan, d: memory.Digest) -> bool {
	for c in plan.candidates {
		if c == d {
			return true
		}
	}
	return false
}

@(test)
snapshot_installs_v2_and_keeps_old_bytes :: proc(t: ^testing.T) {
	root := r_root(t)
	defer r_drop(root)
	testing.expect_value(t, r_put(root, "a", "k1", .Put, 0, "d1", "one"), Error.None)
	testing.expect_value(t, r_put(root, "a", "k2", .Put, 0, "d2", "two"), Error.None)
	testing.expect_value(t, r_put(root, "b", "k1", .Put, 0, "d3", "other"), Error.None)
	testing.expect_value(t, r_version(root), i64(1))
	count, seal, replayed, err := snapshot(root, "a", "s1")
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, count, u64(2))
	testing.expect(t, !replayed)
	testing.expect_value(t, r_version(root), i64(2))
	// Update one key, delete and recreate the other.
	testing.expect_value(t, r_put(root, "a", "k1", .Update, 1, "d4", "uno"), Error.None)
	testing.expect_value(t, r_put(root, "a", "k2", .Delete, 1, "d5", ""), Error.None)
	// Delete is the head, so a capture now holds a tombstone.
	c3, _, _, e3 := snapshot(root, "a", "s3")
	testing.expect_value(t, e3, Error.None)
	testing.expect_value(t, c3, u64(2))
	testing.expect_value(t, r_put(root, "a", "k2", .Put, 2, "d6", "dos"), Error.None)
	v, gerr := snapshot_get(root, "a", "s1", "k1")
	testing.expect_value(t, gerr, Error.None)
	testing.expect_value(t, string(v), "one")
	destroy_bytes(v)
	v, gerr = snapshot_get(root, "a", "s1", "k2")
	testing.expect_value(t, gerr, Error.None)
	testing.expect_value(t, string(v), "two")
	destroy_bytes(v)
	_, terr := snapshot_get(root, "a", "s3", "k2")
	testing.expect_value(t, terr, Error.Not_Found)
	_, kerr := snapshot_get(root, "a", "s1", "missing")
	testing.expect_value(t, kerr, Error.Not_Found)
	_, werr := snapshot_get(root, "b", "s1", "k1")
	testing.expect_value(t, werr, Error.Not_Found)
	_, uerr := snapshot_get(root, "a", "nope", "k1")
	testing.expect_value(t, uerr, Error.Not_Found)
	// The head and the whole history are unchanged by snapshots.
	head, hgerr := get(root, "a", "k2", 0)
	testing.expect_value(t, hgerr, Error.None)
	testing.expect_value(t, string(head), "dos")
	destroy_bytes(head)
	rows, herr := history(root, "a", "k2", 0, 10)
	testing.expect_value(t, herr, Error.None)
	testing.expect_value(t, len(rows), 3)
	destroy_rows(rows)
	// The same capture again returns the original seal, a changed one conflicts.
	_, _, _, cerr := snapshot(root, "a", "s1")
	testing.expect_value(t, cerr, Error.Conflict)
	c2, seal2, r2, e2 := snapshot(root, "a", "s4")
	testing.expect_value(t, e2, Error.None)
	testing.expect(t, !r2 && c2 == 2 && seal2 != seal)
	c5, seal5, r5, e5 := snapshot(root, "a", "s4")
	testing.expect_value(t, e5, Error.None)
	testing.expect(t, r5 && c5 == 2 && seal5 == seal2)
	// A corrupt manifest is refused and never replaced.
	testing.expect(t, r_sql(root, "UPDATE snapshots SET count=count+1 WHERE id='s1'"))
	_, _, _, ce := snapshot(root, "a", "s1")
	testing.expect(t, ce != .None)
	_, ge := snapshot_get(root, "a", "s1", "k1")
	testing.expect_value(t, ge, Error.Corrupt)
	// The corrupt row is still the original row.
	testing.expect_value(t, r_scalar(root, "SELECT count FROM snapshots WHERE id='s1'"), i64(3))
}

@(test)
pin_is_durable_and_unpin_is_idempotent :: proc(t: ^testing.T) {
	root := r_root(t)
	defer r_drop(root)
	testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "v"), Error.None)
	// Unknown snapshots fail, also on a v1 store, which stays v1.
	testing.expect_value(t, set_pin(root, "a", "s", true), Error.Not_Found)
	testing.expect_value(t, set_pin(root, "a", "s", false), Error.Not_Found)
	testing.expect_value(t, r_version(root), i64(1))
	_, _, _, err := snapshot(root, "a", "s")
	testing.expect_value(t, err, Error.None)
	g0 := r_scalar(root, "SELECT generation FROM retention")
	testing.expect_value(t, set_pin(root, "a", "s", true), Error.None)
	testing.expect_value(t, r_scalar(root, "SELECT pinned FROM snapshots WHERE id='s'"), i64(1))
	g1 := r_scalar(root, "SELECT generation FROM retention")
	testing.expect_value(t, g1, g0 + 1)
	testing.expect_value(t, set_pin(root, "a", "s", true), Error.None)
	testing.expect_value(t, r_scalar(root, "SELECT generation FROM retention"), g1)
	testing.expect_value(t, set_pin(root, "a", "s", false), Error.None)
	testing.expect_value(t, set_pin(root, "a", "s", false), Error.None)
	testing.expect_value(t, r_scalar(root, "SELECT pinned FROM snapshots WHERE id='s'"), i64(0))
	testing.expect_value(t, r_scalar(root, "SELECT generation FROM retention"), g1 + 1)
	// Unpin never releases the captured bytes.
	v, gerr := snapshot_get(root, "a", "s", "k")
	testing.expect_value(t, gerr, Error.None)
	testing.expect_value(t, string(v), "v")
	destroy_bytes(v)
	// Wrong scope is a different namespace.
	testing.expect_value(t, set_pin(root, "b", "s", true), Error.Not_Found)
}

@(test)
index_is_fresh_only_after_rebuild_and_refuses_damage :: proc(t: ^testing.T) {
	root := r_root(t)
	defer r_drop(root)
	testing.expect_value(t, r_put(root, "a", "k1", .Put, 0, "d1", "one"), Error.None)
	testing.expect_value(t, r_put(root, "a", "k2", .Put, 0, "d2", "two"), Error.None)
	testing.expect_value(t, r_put(root, "a", "k3", .Put, 0, "d3", "three"), Error.None)
	testing.expect_value(t, r_put(root, "b", "k1", .Put, 0, "d4", "bee"), Error.None)
	// A v1 store has no index.
	_, qerr := query(root, "a", "", 10)
	testing.expect_value(t, qerr, Error.Stale)
	mark, rerr := rebuild(root)
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, mark.count, u64(4))
	rows, err := query(root, "a", "", 2)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(rows), 2)
	if len(rows) == 2 {
		testing.expect_value(t, key_of(&rows[0]), "k1")
		testing.expect_value(t, key_of(&rows[1]), "k2")
		testing.expect(t, rows[0].digest == r_digest("one"))
		testing.expect_value(t, rows[0].version, u64(1))
	}
	destroy_keys(rows)
	rows, err = query(root, "a", "k2", 10)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(rows), 1)
	destroy_keys(rows)
	// Rejected, replayed and conflicting writes keep the index valid.
	testing.expect_value(t, r_put(root, "a", "k1", .Update, 5, "d5", "x"), Error.Conflict)
	_, replayed, rpl := mutate(root, memory.Request{scope = "a", key = "k1", delivery = "d1", verb = .Put, expected = 0}, transmute([]u8)string("one"))
	testing.expect(t, rpl == .None && replayed)
	rows, err = query(root, "a", "", 10)
	testing.expect_value(t, err, Error.None)
	destroy_keys(rows)
	// Every fresh append clears validity, even with equal bytes.
	testing.expect_value(t, r_put(root, "a", "k1", .Update, 1, "d6", "one"), Error.None)
	_, err = query(root, "a", "", 10)
	testing.expect_value(t, err, Error.Stale)
	_, err = rebuild(root)
	testing.expect_value(t, err, Error.None)
	rows, err = query(root, "a", "", 10)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(rows), 3)
	destroy_keys(rows)
	// A delete drops the key from the page after a rebuild only.
	testing.expect_value(t, r_put(root, "a", "k2", .Delete, 1, "d7", ""), Error.None)
	_, err = query(root, "a", "", 10)
	testing.expect_value(t, err, Error.Stale)
	_, _ = rebuild(root)
	rows, err = query(root, "a", "", 10)
	testing.expect_value(t, len(rows), 2)
	destroy_keys(rows)
	// Damage is refused with identical files and directory entries, rebuild repairs.
	damage := [?]cstring {
		"UPDATE retention SET mark=zeroblob(32)",
		"UPDATE retention SET count=count+1",
		"DELETE FROM projection WHERE key='k3'",
		"INSERT INTO projection(scope,key,version,state,digest) VALUES('a','zz',1,0,NULL)",
		"UPDATE projection SET digest=(SELECT digest FROM blobs WHERE digest<>projection.digest LIMIT 1) WHERE key='k3'",
		"UPDATE projection SET version=version+1 WHERE key='k3'",
		"UPDATE retention SET valid=0",
	}
	for sql in damage {
		testing.expect(t, r_sql(root, sql))
		before, listing := r_file(root), r_listing(root)
		_, qe := query(root, "a", "", 10)
		testing.expectf(t, qe == .Stale, "damage %s must be refused", sql)
		testing.expect(t, r_file(root) == before && r_listing(root) == listing)
		_, re := rebuild(root)
		testing.expect_value(t, re, Error.None)
		rows, err = query(root, "a", "", 10)
		testing.expect_value(t, err, Error.None)
		destroy_keys(rows)
	}
	// Base reads never consult the projection.
	testing.expect(t, r_sql(root, "DELETE FROM projection"))
	v, gerr := get(root, "a", "k3", 0)
	testing.expect_value(t, gerr, Error.None)
	destroy_bytes(v)
	// Bad arguments and failed allocation.
	_, err = query(root, "a", "", 0)
	testing.expect_value(t, err, Error.Invalid)
	_, err = query(root, "a", "", 101)
	testing.expect_value(t, err, Error.Invalid)
	_, _ = rebuild(root)
	_, err = query(root, "a", "", 10, mem.nil_allocator())
	testing.expect_value(t, err, Error.Resource)
}

@(test)
staged_outputs_are_protected_until_released_and_collected_only_on_apply :: proc(t: ^testing.T) {
	root := r_root(t)
	defer r_drop(root)
	testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "kept"), Error.None)
	d, err := stage(root, "a", "o1", transmute([]u8)string("unique payload"))
	testing.expect_value(t, err, Error.None)
	testing.expect(t, d == r_digest("unique payload"))
	testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blob_times"), i64(1))
	// Active outputs survive a reopen and are never candidates.
	plan, perr := r_plan(root)
	testing.expect_value(t, perr, Error.None)
	testing.expect_value(t, len(plan.candidates), 0)
	testing.expect_value(t, plan.scanned, 2)
	destroy_plan(plan)
	// Identical retries succeed, changed reuse conflicts.
	_, e2 := stage(root, "a", "o1", transmute([]u8)string("unique payload"))
	testing.expect_value(t, e2, Error.None)
	_, e3 := stage(root, "a", "o1", transmute([]u8)string("other"))
	testing.expect_value(t, e3, Error.Conflict)
	testing.expect_value(t, release(root, "a", "missing"), Error.Not_Found)
	testing.expect_value(t, release(root, "a", "o1"), Error.None)
	testing.expect_value(t, release(root, "a", "o1"), Error.None)
	// A released ID is reserved against reuse and keeps no blob reference.
	_, e4 := stage(root, "a", "o1", transmute([]u8)string("unique payload"))
	testing.expect_value(t, e4, Error.Conflict)
	testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM outputs WHERE digest IS NOT NULL"), i64(0))
	plan, perr = r_plan(root)
	testing.expect_value(t, perr, Error.None)
	testing.expect_value(t, len(plan.candidates), 1)
	testing.expect(t, r_has(plan, d))
	before := r_scalar(root, "SELECT count(*) FROM blobs")
	// A dry run changes nothing and grants no authority on its own.
	testing.expect_value(t, before, i64(2))
	token := plan.token
	// A wrong token deletes nothing.
	bad := token
	bad[0] ~= 1
	aerr := r_apply(root, bad, {}, false, 100)
	testing.expect_value(t, aerr, Error.Conflict)
	testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blobs"), before)
	applied, perr2 := gc_apply(root, token, {}, false, 100)
	testing.expect_value(t, perr2, Error.None)
	testing.expect_value(t, applied.deleted, 1)
	destroy_plan(applied)
	destroy_plan(plan)
	testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blobs"), i64(1))
	testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blob_times"), i64(0))
	// The old token is stale after the commit and the history is intact.
	aerr = r_apply(root, token, {}, false, 100)
	testing.expect_value(t, aerr, Error.Conflict)
	v, gerr := get(root, "a", "k", 0)
	testing.expect_value(t, gerr, Error.None)
	testing.expect_value(t, string(v), "kept")
	destroy_bytes(v)
}

@(test)
shared_and_historical_blobs_are_never_candidates :: proc(t: ^testing.T) {
	root := r_root(t)
	defer r_drop(root)
	// Historical, superseded and deleted values stay referenced forever.
	testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "first"), Error.None)
	testing.expect_value(t, r_put(root, "a", "k", .Update, 1, "d2", "second"), Error.None)
	testing.expect_value(t, r_put(root, "a", "k", .Delete, 2, "d3", ""), Error.None)
	// The same bytes under another scope share one blob row.
	testing.expect_value(t, r_put(root, "b", "k", .Put, 0, "d4", "first"), Error.None)
	_, e1 := stage(root, "a", "o", transmute([]u8)string("shared"))
	testing.expect_value(t, e1, Error.None)
	_, e2 := stage(root, "b", "o", transmute([]u8)string("shared"))
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blobs"), i64(3))
	// Evidence names the kinds. The smallest scope with a revision is primary, the rest is foreign.
	c, cerr := open_conn(root, .Read_Only, true)
	testing.expect_value(t, cerr, Error.None)
	shared := gather(&c, r_digest("shared"))
	testing.expect(t, shared.local == {} && shared.others == {.Active})
	first := gather(&c, r_digest("first"))
	testing.expect(t, first.local == {.Historical} && first.others == {.Head})
	second := gather(&c, r_digest("second"))
	testing.expect(t, second.local == {.Historical} && second.others == {})
	close_conn(&c)
	// The other scope keeps the shared digest after the first release.
	testing.expect_value(t, release(root, "a", "o"), Error.None)
	plan, err := r_plan(root)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(plan.candidates), 0)
	destroy_plan(plan)
	testing.expect_value(t, release(root, "b", "o"), Error.None)
	plan, err = r_plan(root)
	testing.expect_value(t, len(plan.candidates), 1)
	testing.expect(t, r_has(plan, r_digest("shared")))
	aerr := r_apply(root, plan.token, {}, false, 100)
	testing.expect_value(t, aerr, Error.None)
	destroy_plan(plan)
	// Only the released bytes were deleted.
	testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blobs"), i64(2))
	testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM revisions"), i64(4))
	old, gerr := get(root, "a", "k", 1)
	testing.expect_value(t, gerr, Error.None)
	testing.expect_value(t, string(old), "first")
	destroy_bytes(old)
}

@(test)
snapshot_members_and_pins_protect_their_bytes :: proc(t: ^testing.T) {
	root := r_root(t)
	defer r_drop(root)
	testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "v1"), Error.None)
	_, _, _, serr := snapshot(root, "a", "s")
	testing.expect_value(t, serr, Error.None)
	testing.expect_value(t, set_pin(root, "a", "s", true), Error.None)
	c, cerr := open_conn(root, .Read_Only, true)
	testing.expect_value(t, cerr, Error.None)
	pinned := gather(&c, r_digest("v1"))
	testing.expect(t, .Pinned in pinned.local && .Head in pinned.local)
	close_conn(&c)
	testing.expect_value(t, set_pin(root, "a", "s", false), Error.None)
	c, cerr = open_conn(root, .Read_Only, true)
	unpinned := gather(&c, r_digest("v1"))
	testing.expect(t, .Snapshot in unpinned.local && .Pinned not_in unpinned.local)
	close_conn(&c)
	// Even after the key moves on, the member keeps the old revision referenced.
	testing.expect_value(t, r_put(root, "a", "k", .Update, 1, "d2", "v2"), Error.None)
	plan, err := r_plan(root)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(plan.candidates), 0)
	destroy_plan(plan)
}

@(test)
time_evidence_and_plan_drift_keep_bytes :: proc(t: ^testing.T) {
	root := r_root(t)
	defer r_drop(root)
	testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "v"), Error.None)
	d, serr := stage(root, "a", "o", transmute([]u8)string("tmp"))
	testing.expect_value(t, serr, Error.None)
	testing.expect_value(t, release(root, "a", "o"), Error.None)
	plan, err := r_plan(root)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, r_has(plan, d))
	token := plan.token
	destroy_plan(plan)
	// A future time keeps the bytes and changes the token.
	testing.expect(t, r_sql(root, "UPDATE blob_times SET created=4102444800"))
	plan, err = r_plan(root)
	testing.expect_value(t, len(plan.candidates), 0)
	testing.expect(t, plan.token != token)
	destroy_plan(plan)
	aerr := r_apply(root, token, {}, false, 100)
	testing.expect_value(t, aerr, Error.Conflict)
	// A missing time keeps the bytes as well.
	testing.expect(t, r_sql(root, "DELETE FROM blob_times"))
	plan, err = r_plan(root)
	testing.expect_value(t, len(plan.candidates), 0)
	destroy_plan(plan)
	// A past time restores the candidate and a changed pin generation drifts the plan.
	testing.expect(t, r_sql(root, "INSERT INTO blob_times(digest, created) SELECT digest, 1 FROM blobs WHERE size=3"))
	plan, err = r_plan(root)
	testing.expect_value(t, len(plan.candidates), 1)
	_, _, _, sn := snapshot(root, "a", "s")
	testing.expect_value(t, sn, Error.None)
	aerr = r_apply(root, plan.token, {}, false, 100)
	testing.expect_value(t, aerr, Error.Conflict)
	destroy_plan(plan)
	testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blobs"), i64(2))
	// A tampered blob is never collected.
	plan, err = r_plan(root)
	testing.expect_value(t, len(plan.candidates), 1)
	destroy_plan(plan)
	testing.expect(t, r_sql(root, "UPDATE blobs SET bytes=x'ffffff' WHERE size=3"))
	plan, err = r_plan(root)
	testing.expect_value(t, len(plan.candidates), 0)
	destroy_plan(plan)
}

@(test)
schema_must_be_exact :: proc(t: ^testing.T) {
	root := r_root(t)
	defer r_drop(root)
	testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "v"), Error.None)
	// Version 2 on a v1 schema is refused, not guessed.
	testing.expect(t, r_sql(root, "PRAGMA user_version=2"))
	_, err := get(root, "a", "k", 0)
	testing.expect_value(t, err, Error.Corrupt)
	testing.expect(t, r_sql(root, "PRAGMA user_version=1"))
	_, _, _, serr := snapshot(root, "a", "s")
	testing.expect_value(t, serr, Error.None)
	testing.expect(t, r_sql(root, "CREATE TABLE extra(x)"))
	_, err = get(root, "a", "k", 0)
	testing.expect_value(t, err, Error.Corrupt)
	testing.expect(t, r_sql(root, "DROP TABLE extra"))
	testing.expect(t, r_sql(root, "DROP INDEX outputs_digest"))
	_, err = get(root, "a", "k", 0)
	testing.expect_value(t, err, Error.Corrupt)
	testing.expect(t, r_sql(root, "CREATE INDEX outputs_digest ON outputs(digest)"))
	value, gerr := get(root, "a", "k", 0)
	testing.expect_value(t, gerr, Error.None)
	delete(value)
	testing.expect(t, r_sql(root, "INSERT INTO retention(id, generation, valid, count, mark) VALUES(2, 0, 0, 0, NULL)") == false)
}

@(test)
allocation_failure_is_reported_without_leaks :: proc(t: ^testing.T) {
	root := r_root(t)
	defer r_drop(root)
	testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "v"), Error.None)
	_, _, _, serr := snapshot(root, "a", "s")
	testing.expect_value(t, serr, Error.None)
	_, gerr := snapshot_get(root, "a", "s", "k", mem.nil_allocator())
	testing.expect_value(t, gerr, Error.Resource)
	_, perr := gc_dry_run(root, {}, false, 5, mem.nil_allocator())
	testing.expect_value(t, perr, Error.Resource)
	// Real allocation paths free everything the tracking allocator sees.
	plan, err := r_plan(root)
	testing.expect_value(t, err, Error.None)
	destroy_plan(plan)
}

@(test)
unsafe_sidecars_and_links_are_refused :: proc(t: ^testing.T) {
	root := r_root(t)
	defer r_drop(root)
	testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "v"), Error.None)
	_, _, _, serr := snapshot(root, "a", "s")
	testing.expect_value(t, serr, Error.None)
	journal := strings.clone_to_cstring(fmt.tprintf("%s/memory.sqlite-journal", root), context.temp_allocator)
	// A link in place of a journal is unsafe.
	testing.expect(t, posix.symlink("memory.sqlite", journal) == .OK)
	_, err := r_plan(root)
	testing.expect_value(t, err, Error.Invalid)
	aerr := r_apply(root, {}, {}, false, 10)
	testing.expect_value(t, aerr, Error.Invalid)
	testing.expect(t, posix.unlink(journal) == .OK)
	// A regular journal means recovery would be required, a dry run refuses it.
	fd := posix.open(journal, {.RDWR, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, fd >= 0)
	posix.close(fd)
	before := r_file(root)
	_, err = r_plan(root)
	testing.expect_value(t, err, Error.Busy)
	testing.expect(t, r_file(root) == before)
	testing.expect(t, posix.unlink(journal) == .OK)
	// A symlinked database is refused as before.
	plan, perr := r_plan(root)
	testing.expect_value(t, perr, Error.None)
	destroy_plan(plan)
}

when FAULTS {
	@(private = "file")
	hook_state: struct {
		root:   string,
		stage:  int,
		point:  Fault_Point,
		busy_a: Error,
		busy_b: Error,
		token:  memory.Digest,
	}

	@(private = "file")
	contend :: proc(point: Fault_Point) -> Error {
		if point != hook_state.point {
			return .None
		}
		// Another connection while this writer holds the lock.
		saved := hook
		hook = nil
		_, hook_state.busy_a = gc_dry_run(hook_state.root, {}, false, 10)
		hook_state.busy_b = r_apply(hook_state.root, hook_state.token, {}, false, 10)
		_, e3 := stage(hook_state.root, "b", "late", transmute([]u8)string("claimed"))
		hook_state.stage = int(e3)
		hook = saved
		return .None
	}

	@(test)
	paused_writer_excludes_collection_and_collection_excludes_writers :: proc(t: ^testing.T) {
		root := r_root(t)
		defer r_drop(root)
		defer {
			hook = nil
		}
		testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "v"), Error.None)
		// A paused blob insertion holds the writer lock before commit.
		hook_state = {
			root  = root,
			point = .After_Blob,
		}
		hook = contend
		d, err := stage(root, "a", "o1", transmute([]u8)string("claimed"))
		hook = nil
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, hook_state.busy_a, Error.Busy)
		testing.expect_value(t, hook_state.busy_b, Error.Busy)
		testing.expect_value(t, Error(hook_state.stage), Error.Busy)
		// The bytes are active, so they are protected after the commit.
		plan, perr := r_plan(root)
		testing.expect_value(t, perr, Error.None)
		testing.expect(t, !r_has(plan, d))
		destroy_plan(plan)
		testing.expect_value(t, release(root, "a", "o1"), Error.None)
		plan, perr = r_plan(root)
		testing.expect(t, r_has(plan, d))
		// A writer claims the bytes after the plan, so the old plan is refused.
		_, serr := stage(root, "b", "late", transmute([]u8)string("claimed"))
		testing.expect_value(t, serr, Error.None)
		aerr := r_apply(root, plan.token, {}, false, 100)
		testing.expect_value(t, aerr, Error.Conflict)
		destroy_plan(plan)
		testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blobs"), i64(2))
		// The other order, apply first and the writer republishes the bytes.
		testing.expect_value(t, release(root, "b", "late"), Error.None)
		plan, perr = r_plan(root)
		testing.expect(t, r_has(plan, d))
		hook_state = {
			root  = root,
			point = .After_Delete,
			token = plan.token,
		}
		hook = contend
		applied, aerr2 := gc_apply(root, plan.token, {}, false, 100)
		hook = nil
		testing.expect_value(t, aerr2, Error.None)
		testing.expect_value(t, applied.deleted, 1)
		// The writer that raced the held lock failed busy and must retry.
		testing.expect_value(t, Error(hook_state.stage), Error.Busy)
		destroy_plan(applied)
		destroy_plan(plan)
		testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blobs"), i64(1))
		_, retry := stage(root, "b", "retry", transmute([]u8)string("claimed"))
		testing.expect_value(t, retry, Error.None)
		testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blobs"), i64(2))
	}

	@(private = "file")
	exit_after_delete :: proc(point: Fault_Point) -> Error {
		if point == .After_Delete {
			return .Io
		}
		return .None
	}

	@(test)
	interrupted_collection_deletes_all_or_none :: proc(t: ^testing.T) {
		root := r_root(t)
		defer r_drop(root)
		defer {
			hook = nil
		}
		testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "v"), Error.None)
		for id, i in ([]string{"o1", "o2"}) {
			_, err := stage(root, "a", id, transmute([]u8)string(fmt.tprintf("blob %d", i)))
			testing.expect_value(t, err, Error.None)
			testing.expect_value(t, release(root, "a", id), Error.None)
		}
		plan, perr := r_plan(root)
		testing.expect_value(t, perr, Error.None)
		testing.expect_value(t, len(plan.candidates), 2)
		hook = exit_after_delete
		aerr := r_apply(root, plan.token, {}, false, 100)
		hook = nil
		testing.expect_value(t, aerr, Error.Io)
		// The failed batch rolled back as a whole.
		testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blobs"), i64(3))
		testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blob_times"), i64(2))
		applied, aerr2 := gc_apply(root, plan.token, {}, false, 100)
		testing.expect_value(t, aerr2, Error.None)
		testing.expect_value(t, applied.deleted, 2)
		destroy_plan(applied)
		destroy_plan(plan)
		testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blobs"), i64(1))
	}

	@(private = "file")
	foreign_owner :: proc(st: ^posix.stat_t) {
		st.st_uid = posix.uid_t(u32(posix.geteuid()) + 1)
	}

	@(test)
	wrong_owner_evidence_blocks_collection :: proc(t: ^testing.T) {
		root := r_root(t)
		defer r_drop(root)
		defer {
			stat_hook = nil
		}
		testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "v"), Error.None)
		_, serr := stage(root, "a", "o", transmute([]u8)string("x"))
		testing.expect_value(t, serr, Error.None)
		testing.expect_value(t, release(root, "a", "o"), Error.None)
		stat_hook = foreign_owner
		_, err := r_plan(root)
		testing.expect_value(t, err, Error.Invalid)
		aerr := r_apply(root, {}, {}, false, 10)
		testing.expect_value(t, aerr, Error.Invalid)
		stat_hook = nil
		testing.expect_value(t, r_scalar(root, "SELECT count(*) FROM blobs"), i64(2))
	}
}
