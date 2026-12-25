#+test
#+build darwin
package memorystore

import memory ".."
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// A private 0700 directory under the isolated TMPDIR of the test run.
@(private = "file")
make_root :: proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil && len(string(base)) > 0)
	buf: [512]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/memory-store.XXXXXX", string(base)))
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
request :: proc(verb: memory.Verb, expected: u64, delivery: string) -> memory.Request {
	return memory.Request{scope = "a", key = "k", delivery = delivery, verb = verb, expected = expected}
}

@(private = "file")
put :: proc(root: string, verb: memory.Verb, expected: u64, delivery, value: string) -> (memory.Revision, bool, Error) {
	return mutate(root, request(verb, expected, delivery), transmute([]u8)value)
}

// Run SQL on a separate raw connection with default settings.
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
write_read_history_diff_roundtrip :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	r1, replayed, err := put(root, .Put, 0, "d1", "alpha")
	testing.expect_value(t, err, Error.None)
	testing.expect(t, !replayed)
	testing.expect_value(t, r1.version, u64(1))
	testing.expect_value(t, r1.parent, u64(0))
	r2, _, err2 := put(root, .Update, 1, "d2", "beta")
	testing.expect_value(t, err2, Error.None)
	testing.expect_value(t, r2.version, u64(2))
	v, gerr := get(root, "a", "k", 0)
	testing.expect_value(t, gerr, Error.None)
	testing.expect_value(t, string(v), "beta")
	destroy_bytes(v)
	old, oerr := get(root, "a", "k", 1)
	testing.expect_value(t, oerr, Error.None)
	testing.expect_value(t, string(old), "alpha")
	destroy_bytes(old)
	rows, herr := history(root, "a", "k", 0, 32)
	testing.expect_value(t, herr, Error.None)
	testing.expect_value(t, len(rows), 2)
	if len(rows) == 2 {
		testing.expect_value(t, rows[0].version, u64(2))
		testing.expect_value(t, rows[1].version, u64(1))
	}
	destroy_rows(rows)
	a, b, same, derr := diff(root, "a", "k", 1, 2)
	testing.expect_value(t, derr, Error.None)
	testing.expect(t, !same)
	testing.expect_value(t, a.version, u64(1))
	testing.expect_value(t, b.version, u64(2))
}

@(test)
duplicate_delivery_replays_after_advance :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	first, _, _ := put(root, .Put, 0, "d1", "alpha")
	_, _, _ = put(root, .Update, 1, "d2", "beta")
	_, _, _ = put(root, .Delete, 2, "d3", "")
	again, replayed, err := put(root, .Put, 0, "d1", "alpha")
	testing.expect_value(t, err, Error.None)
	testing.expect(t, replayed)
	testing.expect_value(t, again, first)
	retry, rep2, err2 := mutate(root, request(.Update, 1, "d2"), transmute([]u8)string("beta"))
	testing.expect_value(t, err2, Error.None)
	testing.expect(t, rep2)
	testing.expect_value(t, retry.version, u64(2))
	rows, _ := history(root, "a", "k", 0, 100)
	testing.expect_value(t, len(rows), 3)
	destroy_rows(rows)
	// Any changed field of a used delivery conflicts and changes nothing.
	_, _, e1 := put(root, .Put, 0, "d1", "other")
	_, _, e2 := mutate(root, request(.Delete, 0, "d1"), nil)
	_, _, e3 := put(root, .Put, 1, "d1", "alpha")
	other := request(.Put, 0, "d1")
	other.scope = "b"
	_, _, e4 := mutate(root, other, transmute([]u8)string("alpha"))
	testing.expect_value(t, e1, Error.Conflict)
	testing.expect_value(t, e2, Error.Conflict)
	testing.expect_value(t, e3, Error.Conflict)
	testing.expect_value(t, e4, Error.Conflict)
	rows, _ = history(root, "a", "k", 0, 100)
	testing.expect_value(t, len(rows), 3)
	destroy_rows(rows)
	_, none := history(root, "b", "k", 0, 10)
	testing.expect_value(t, none, Error.Not_Found)
}

@(test)
stale_writer_conflicts_and_scopes_are_isolated :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_, _, _ = put(root, .Put, 0, "d1", "alpha")
	_, _, stale := put(root, .Update, 0, "d2", "beta")
	testing.expect_value(t, stale, Error.Conflict)
	_, _, again := put(root, .Put, 0, "d2", "beta")
	testing.expect_value(t, again, Error.Conflict)
	other := request(.Put, 0, "d3")
	other.scope = "b"
	rb, _, eb := mutate(root, other, transmute([]u8)string("beta"))
	testing.expect_value(t, eb, Error.None)
	testing.expect_value(t, rb.version, u64(1))
	second := request(.Put, 0, "d4")
	second.key = "j"
	rj, _, ej := mutate(root, second, transmute([]u8)string("alpha"))
	testing.expect_value(t, ej, Error.None)
	testing.expect_value(t, rj.version, u64(1))
	va, _ := get(root, "a", "k", 0)
	testing.expect_value(t, string(va), "alpha")
	destroy_bytes(va)
}

@(test)
tombstone_is_monotonic_and_recreation_continues :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_, _, _ = put(root, .Put, 0, "d1", "alpha")
	_, _, _ = put(root, .Update, 1, "d2", "beta")
	dead, _, err := put(root, .Delete, 2, "d3", "")
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, dead.state, memory.State.Deleted)
	_, gerr := get(root, "a", "k", 0)
	testing.expect_value(t, gerr, Error.Not_Found)
	_, gerr = get(root, "a", "k", 3)
	testing.expect_value(t, gerr, Error.Not_Found)
	_, _, stale := put(root, .Put, 0, "d4", "gamma")
	testing.expect_value(t, stale, Error.Conflict)
	r4, _, rerr := put(root, .Put, 3, "d5", "gamma")
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, r4.version, u64(4))
	testing.expect_value(t, r4.parent, u64(3))
	for want, version in ([]string{"alpha", "beta"}) {
		v, e := get(root, "a", "k", u64(version + 1))
		testing.expect_value(t, e, Error.None)
		testing.expect_value(t, string(v), want)
		destroy_bytes(v)
	}
	_, _, _, derr := diff(root, "a", "k", 1, 9)
	testing.expect_value(t, derr, Error.Not_Found)
}

@(test)
bounds_and_empty_values :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	empty, _, err := put(root, .Put, 0, "d1", "")
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, empty.state, memory.State.Live)
	v, gerr := get(root, "a", "k", 0)
	testing.expect_value(t, gerr, Error.None)
	testing.expect_value(t, len(v), 0)
	destroy_bytes(v)
	big := make([]u8, memory.MAX_VALUE, context.temp_allocator)
	for i in 0 ..< len(big) {
		big[i] = u8(i)
	}
	_, _, berr := mutate(root, request(.Update, 1, "d2"), big)
	testing.expect_value(t, berr, Error.None)
	over := make([]u8, memory.MAX_VALUE + 1, context.temp_allocator)
	_, _, oerr := mutate(root, request(.Update, 2, "d3"), over)
	testing.expect_value(t, oerr, Error.Invalid)
	nul := []u8{0, 1, 0}
	_, _, nerr := mutate(root, request(.Update, 2, "d4"), nul)
	testing.expect_value(t, nerr, Error.None)
	back, _ := get(root, "a", "k", 3)
	testing.expect_value(t, len(back), 3)
	testing.expect_value(t, back[1], u8(1))
	destroy_bytes(back)
	rows, _ := history(root, "a", "k", 4, 2)
	testing.expect_value(t, len(rows), 2)
	destroy_rows(rows)
	rows, _ = history(root, "a", "k", 1, 5)
	testing.expect_value(t, len(rows), 0)
	destroy_rows(rows)
	_, lerr := history(root, "a", "k", 0, 101)
	testing.expect_value(t, lerr, Error.Invalid)
}

@(test)
missing_and_unsafe_stores_fail_closed :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	// Only put may initialize.
	_, _, e1 := put(root, .Update, 0, "d1", "x")
	testing.expect_value(t, e1, Error.Not_Found)
	_, e2 := get(root, "a", "k", 0)
	testing.expect_value(t, e2, Error.Not_Found)
	_, _, e3 := put(fmt.tprintf("%s/missing", root), .Put, 0, "d1", "x")
	testing.expect_value(t, e3, Error.Not_Found)
	testing.expect_value(t, posix.chmod(strings.clone_to_cstring(root, context.temp_allocator), transmute(posix.mode_t)u16(0o755)), posix.result.OK)
	_, _, e4 := put(root, .Put, 0, "d1", "x")
	testing.expect_value(t, e4, Error.Invalid)
	testing.expect_value(t, posix.chmod(strings.clone_to_cstring(root, context.temp_allocator), transmute(posix.mode_t)u16(0o700)), posix.result.OK)
	_, _, e5 := put(root, .Put, 0, "d1", "x")
	testing.expect_value(t, e5, Error.None)
	// A file that is not private is refused.
	file := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, DB_NAME), context.temp_allocator)
	testing.expect_value(t, posix.chmod(file, transmute(posix.mode_t)u16(0o644)), posix.result.OK)
	_, e6 := get(root, "a", "k", 0)
	testing.expect_value(t, e6, Error.Invalid)
	testing.expect_value(t, posix.chmod(file, transmute(posix.mode_t)u16(0o600)), posix.result.OK)
	_, _, e7 := mutate(root, memory.Request{scope = "a b", key = "k", delivery = "d9", verb = .Put}, nil)
	testing.expect_value(t, e7, Error.Invalid)
}

@(test)
foreign_formats_are_rejected_without_repair :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	testing.expect(t, raw_sql(root, "SELECT 1") == false)
	// A foreign file with a table but another application id.
	path := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, DB_NAME), context.temp_allocator)
	fd := posix.open(path, {.RDWR, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, fd >= 0)
	posix.close(fd)
	testing.expect(t, raw_sql(root, "CREATE TABLE other(x)"))
	_, _, e1 := put(root, .Put, 0, "d1", "x")
	testing.expect_value(t, e1, Error.Corrupt)
	_, e2 := get(root, "a", "k", 0)
	testing.expect_value(t, e2, Error.Corrupt)
	testing.expect(t, raw_sql(root, "DROP TABLE other"))
	// An empty file from an interrupted initialization is initialized by put only.
	_, e3 := get(root, "a", "k", 0)
	testing.expect_value(t, e3, Error.Corrupt)
	_, _, e4 := put(root, .Put, 0, "d1", "x")
	testing.expect_value(t, e4, Error.None)
	// A wrong schema version is refused.
	testing.expect(t, raw_sql(root, "PRAGMA user_version=2"))
	_, e5 := get(root, "a", "k", 0)
	testing.expect_value(t, e5, Error.Corrupt)
	testing.expect(t, raw_sql(root, "PRAGMA user_version=1"))
	// An extra trigger is refused.
	testing.expect(t, raw_sql(root, "CREATE TRIGGER t AFTER INSERT ON blobs BEGIN SELECT 1; END"))
	_, e6 := get(root, "a", "k", 0)
	testing.expect_value(t, e6, Error.Corrupt)
}

@(test)
seeded_corruption_fails_closed_without_falling_back :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_, _, _ = put(root, .Put, 0, "d1", "alpha")
	_, _, _ = put(root, .Update, 1, "d2", "beta")
	// Altered bytes under the same size.
	testing.expect(t, raw_sql(root, "UPDATE blobs SET bytes=zeroblob(4) WHERE size=4"))
	_, e1 := get(root, "a", "k", 0)
	testing.expect_value(t, e1, Error.Corrupt)
	// The older version is still readable and the page refuses as a whole.
	old, e2 := get(root, "a", "k", 1)
	testing.expect_value(t, e2, Error.None)
	destroy_bytes(old)
	_, e3 := history(root, "a", "k", 0, 10)
	testing.expect_value(t, e3, Error.Corrupt)
	_, _, _, e4 := diff(root, "a", "k", 1, 2)
	testing.expect_value(t, e4, Error.Corrupt)
	// A missing blob.
	testing.expect(t, raw_sql(root, "DELETE FROM blobs WHERE size=5"))
	_, e5 := get(root, "a", "k", 1)
	testing.expect_value(t, e5, Error.Corrupt)
}

@(test)
oversized_blob_is_rejected_before_copy :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_, _, _ = put(root, .Put, 0, "d1", "alpha")
	testing.expect(t, raw_sql(root, "PRAGMA ignore_check_constraints=ON", "UPDATE blobs SET bytes=zeroblob(70000), size=70000"))
	_, err := get(root, "a", "k", 0)
	testing.expect_value(t, err, Error.Corrupt)
}

@(test)
digest_reuse_with_unequal_bytes_is_never_replaced :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_, _, _ = put(root, .Put, 0, "d1", "alpha")
	testing.expect(t, raw_sql(root, "UPDATE blobs SET bytes=X'6f74686572'"))
	_, _, err := mutate(root, memory.Request{scope = "b", key = "k", delivery = "d2", verb = .Put, expected = 0}, transmute([]u8)string("alpha"))
	testing.expect_value(t, err, Error.Corrupt)
	_, none := history(root, "b", "k", 0, 5)
	testing.expect_value(t, none, Error.Not_Found)
}

@(test)
shared_blobs_survive_deletion :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_, _, _ = put(root, .Put, 0, "d1", "alpha")
	second := request(.Put, 0, "d2")
	second.key = "j"
	_, _, _ = mutate(root, second, transmute([]u8)string("alpha"))
	_, _, _ = put(root, .Delete, 1, "d3", "")
	v, err := get(root, "a", "k", 1)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, string(v), "alpha")
	destroy_bytes(v)
	w, err2 := get(root, "a", "j", 0)
	testing.expect_value(t, err2, Error.None)
	testing.expect_value(t, string(w), "alpha")
	destroy_bytes(w)
}

@(test)
reader_snapshot_blocks_commit_then_fresh_reads_advance :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_, _, _ = put(root, .Put, 0, "d1", "alpha")
	// An open reader holds the shared lock, so the commit fails closed.
	db: rawptr
	path := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, DB_NAME), context.temp_allocator)
	testing.expect_value(t, sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil), i32(SQLITE_OK))
	testing.expect_value(t, exec(db, "BEGIN"), Error.None)
	n, serr := scalar(db, "SELECT count(*) FROM revisions")
	testing.expect_value(t, serr, Error.None)
	testing.expect_value(t, n, i64(1))
	_, _, busy := put(root, .Update, 1, "d2", "beta")
	testing.expect_value(t, busy, Error.Busy)
	// The reader still sees only the first revision.
	n, _ = scalar(db, "SELECT count(*) FROM revisions")
	testing.expect_value(t, n, i64(1))
	testing.expect_value(t, exec(db, "ROLLBACK"), Error.None)
	sqlite3_close(db)
	// The same delivery then appends exactly once.
	r, replayed, err := put(root, .Update, 1, "d2", "beta")
	testing.expect_value(t, err, Error.None)
	testing.expect(t, !replayed)
	testing.expect_value(t, r.version, u64(2))
	again, rep2, _ := put(root, .Update, 1, "d2", "beta")
	testing.expect(t, rep2)
	testing.expect_value(t, again.version, u64(2))
	v, _ := get(root, "a", "k", 0)
	testing.expect_value(t, string(v), "beta")
	destroy_bytes(v)
}

// Fails every allocation after the first left.
@(private = "file")
Fail_State :: struct {
	left:  int,
	inner: mem.Allocator,
}

@(private = "file")
fail_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Fail_State)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if s.left <= 0 {
			return nil, .Out_Of_Memory
		}
		s.left -= 1
	}
	return s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
allocation_failure_is_resource_and_leaks_nothing :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_, _, _ = put(root, .Put, 0, "d1", "alpha")
	_, _, _ = put(root, .Update, 1, "d2", "beta")
	for budget in 0 ..< 3 {
		st := Fail_State{left = budget, inner = context.allocator}
		alloc := mem.Allocator{procedure = fail_proc, data = &st}
		v, err := get(root, "a", "k", 0, alloc)
		if err == .None {
			testing.expect_value(t, string(v), "beta")
			destroy_bytes(v, alloc)
		} else {
			testing.expect_value(t, err, Error.Resource)
		}
		st.left = budget
		rows, herr := history(root, "a", "k", 0, 10, alloc)
		if herr == .None {
			testing.expect_value(t, len(rows), 2)
			destroy_rows(rows, alloc)
		} else {
			testing.expect_value(t, herr, Error.Resource)
		}
	}
	// Zero budget fails both reads.
	st := Fail_State{left = 0, inner = context.allocator}
	alloc := mem.Allocator{procedure = fail_proc, data = &st}
	_, e1 := get(root, "a", "k", 0, alloc)
	testing.expect_value(t, e1, Error.Resource)
	_, e2 := history(root, "a", "k", 0, 10, alloc)
	testing.expect_value(t, e2, Error.Resource)
}

when FAULTS {
	@(private = "file")
	armed: Fault_Point
	@(private = "file")
	fired: int

	@(private = "file")
	fail_at :: proc(p: Fault_Point) -> Error {
		if p == armed {
			fired += 1
			return .Io
		}
		return .None
	}

	@(test)
	interruption_before_commit_leaves_the_old_snapshot :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		_, _, _ = put(root, .Put, 0, "d1", "alpha")
		hook = fail_at
		defer hook = nil
		for point in ([]Fault_Point{.After_Blob, .After_Row}) {
			armed = point
			_, _, err := put(root, .Update, 1, "d2", "beta")
			testing.expect_value(t, err, Error.Io)
			rows, _ := history(root, "a", "k", 0, 10)
			testing.expect_value(t, len(rows), 1)
			destroy_rows(rows)
			// No blob survives the rollback.
			db: rawptr
			path := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, DB_NAME), context.temp_allocator)
			testing.expect_value(t, sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil), i32(SQLITE_OK))
			n, _ := scalar(db, "SELECT count(*) FROM blobs")
			testing.expect_value(t, n, i64(1))
			sqlite3_close(db)
		}
		hook = nil
		r, _, err := put(root, .Update, 1, "d2", "beta")
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, r.version, u64(2))
	}

	@(test)
	lost_reply_after_commit_resolves_by_the_same_delivery :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		_, _, _ = put(root, .Put, 0, "d1", "alpha")
		hook = fail_at
		armed = .After_Commit
		_, _, err := put(root, .Update, 1, "d2", "beta")
		hook = nil
		testing.expect_value(t, err, Error.Io)
		rows, _ := history(root, "a", "k", 0, 10)
		testing.expect_value(t, len(rows), 2)
		destroy_rows(rows)
		r, replayed, err2 := put(root, .Update, 1, "d2", "beta")
		testing.expect_value(t, err2, Error.None)
		testing.expect(t, replayed)
		testing.expect_value(t, r.version, u64(2))
		rows, _ = history(root, "a", "k", 0, 10)
		testing.expect_value(t, len(rows), 2)
		destroy_rows(rows)
	}
}
