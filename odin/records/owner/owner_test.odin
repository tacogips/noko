#+test
#+build darwin
package recordsowner

import records ".."
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Every test runs against real files in a private 0700 directory under the
// isolated TMPDIR of the test run, over the pinned Hako SQLite archive.
// Fixtures are synthetic. No user store, credential or network is touched.

FIXED :: "2026-01-02T03:04:05Z" // 20 bytes
ALL :: Permissions{.Get, .List, .Query, .Set, .Delete, .Page}

@(private = "file")
fixed_clock :: proc() -> string {
	return FIXED
}

@(private = "file")
clock_n := 0
@(private = "file")
clock_values := [4]string{"2026-01-01T00:00:01Z", "2026-01-01T00:00:02Z", "2026-01-01T00:00:03Z", "2026-01-01T00:00:04Z"}

@(private = "file")
stepping_clock :: proc() -> string {
	v := clock_values[min(clock_n, 3)]
	clock_n += 1
	return v
}

@(private = "file")
armed := false
@(private = "file")
target := Fault_Point.Before_Commit

@(private = "file")
test_hook :: proc(point: Fault_Point) -> Error {
	if armed && point == target {
		return .Unknown_Outcome
	}
	return .None
}

@(private = "file")
make_root :: proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil && len(string(base)) > 0)
	buf: [512]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/records-owner.XXXXXX", string(base)))
	if base == nil || n == 0 || posix.mkdtemp(raw_data(buf[:])) == nil {
		testing.fail_now(t, "cannot create the private test directory")
	}
	resolved: [1100]u8
	path := canonical(cstring(raw_data(buf[:])), &resolved)
	if len(path) == 0 {
		testing.fail_now(t, "cannot resolve the private test directory")
	}
	return strings.clone(path, context.temp_allocator)
}

@(private = "file")
drop_root :: proc(root: string) {
	for name in ([]string{DB_NAME, LOCK_NAME, JOURNAL_NAME, WAL_NAME, SHM_NAME, "records.sqlite.extra"}) {
		posix.unlink(strings.clone_to_cstring(fmt.tprintf("%s/%s", root, name), context.temp_allocator))
	}
	posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator))
}

// Channel 0 and 1 hold every grant and share scope p1. Channel 2 reads
// only. Channel 3 writes its own scope and has no shared scope or pages.
@(private = "file")
open_with :: proc(root: string, create: bool, clock: Clock, allocator := context.allocator) -> (^Owner, Error) {
	shared := [1]string{"p1"}
	chans := [4]Channel {
		{workflow = "wf-a", shared = shared[:], allowed = ALL},
		{workflow = "wf-b", shared = shared[:], allowed = ALL},
		{workflow = "wf-ro", allowed = {.Get, .List, .Query}},
		{workflow = "wf-a", allowed = {.Get, .Set, .Delete}},
	}
	return open(root, "principal-1", chans[:], Config{create = create, clock = clock, wait_ms = 30, allocator = allocator})
}

@(private = "file")
open_owner :: proc(t: ^testing.T, root: string, create := true, clock: Clock = fixed_clock) -> ^Owner {
	o, err := open_with(root, create, clock)
	testing.expect_value(t, err, Error.None)
	if err != .None {
		testing.fail_now(t, "owner did not open")
	}
	return o
}

@(private = "file")
set :: proc(o: ^Owner, ch: int, key, value: string, expected: u64, scope := "") -> (Result, Error) {
	return call(o, Request{channel = ch, op = .Set, scope = scope, key = key, value = value, expected = expected})
}

@(private = "file")
del :: proc(o: ^Owner, ch: int, key: string, expected: u64, scope := "") -> (Result, Error) {
	return call(o, Request{channel = ch, op = .Delete, scope = scope, key = key, expected = expected})
}

// A typed read. The value is copied to scratch so the result can be released.
@(private = "file")
read :: proc(o: ^Owner, ch: int, key: string, scope := "", kind := records.Kind.Ordinary) -> (value: string, res: Result, err: Error) {
	r, e := call(o, Request{channel = ch, op = .Get, scope = scope, kind = kind, key = key})
	defer destroy_result(&r)
	copied, _ := strings.clone(r.entry.value, context.temp_allocator)
	// The returned head carries no borrowed strings. The deferred destroy frees them.
	out := r
	out.entry, out.entries = {}, nil
	return copied, out, e
}

@(private = "file")
keys_of :: proc(res: Result) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	for e, i in res.entries {
		if i > 0 {
			append(&out, ',')
		}
		append(&out, ..transmute([]u8)e.key)
	}
	return string(out[:])
}

@(private = "file")
raw_open :: proc(root: string) -> rawptr {
	db: rawptr
	if sqlite3_open_v2(fmt.ctprintf("%s/%s", root, DB_NAME), &db, SQLITE_OPEN_READWRITE, nil) != SQLITE_OK {
		if db != nil {
			sqlite3_close(db)
		}
		return nil
	}
	return db
}

@(private = "file")
raw_sql :: proc(root: string, sql: string) -> bool {
	db := raw_open(root)
	if db == nil {
		return false
	}
	defer sqlite3_close(db)
	return exec(db, strings.clone_to_cstring(sql, context.temp_allocator)) == .None
}

@(private = "file")
filled :: proc(n: int, c: u8) -> []u8 {
	b := make([]u8, n, context.temp_allocator)
	for i in 0 ..< n {
		b[i] = c
	}
	return b
}

// A JSON string of exactly n bytes including both quotes.
@(private = "file")
quoted :: proc(n: int) -> string {
	b := filled(n, 'a')
	b[0], b[n - 1] = '"', '"'
	return string(b)
}

@(private = "file")
nest :: proc(n: int) -> string {
	b := make([]u8, 2 * n, context.temp_allocator)
	for i in 0 ..< n {
		b[i], b[2 * n - 1 - i] = '[', ']'
	}
	return string(b)
}

@(test)
init_reopen_and_principal_binding :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	// A missing store is not created unless the host asks.
	_, nerr := open_with(root, false, fixed_clock)
	testing.expect_value(t, nerr, Error.Not_Found)
	o := open_owner(t, root)
	res, err := set(o, 0, "k", `"a"`, 0)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, res.applied && res.created)
	testing.expect_value(t, res.revision, u64(1))
	close(o)
	// Reopen keeps the committed state and needs no creation.
	again := open_owner(t, root, false)
	v, r, rerr := read(again, 0, "k")
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, v, `"a"`)
	testing.expect(t, r.live)
	testing.expect_value(t, r.revision, u64(1))
	close(again)
	// Another principal never serves this store.
	chans := [1]Channel{{workflow = "wf-a", allowed = ALL}}
	other, oerr := open(root, "principal-2", chans[:], Config{create = true, clock = fixed_clock})
	testing.expect_value(t, oerr, Error.Denied)
	testing.expect(t, other == nil)
}

@(test)
second_owner_fails_before_recovery_and_close_releases_the_lock :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	first := open_owner(t, root)
	second, err := open_with(root, true, fixed_clock)
	testing.expect_value(t, err, Error.In_Use)
	testing.expect(t, second == nil)
	close(first)
	third := open_owner(t, root, false)
	close(third)
}

@(test)
channel_grants_are_enforced_at_the_owner :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	_, err := set(o, 0, "k", `42`, 0)
	testing.expect_value(t, err, Error.None)
	// Another workflow scope is invisible, not just hidden by name.
	_, other, gerr := read(o, 1, "k")
	testing.expect_value(t, gerr, Error.None)
	testing.expect(t, !other.exists)
	// Forged scopes are denied for every operation before any lookup.
	_, _, gerr = read(o, 1, "k", "wf-a")
	testing.expect_value(t, gerr, Error.Denied)
	_, err = set(o, 1, "k", `99`, 0, "wf-a")
	testing.expect_value(t, err, Error.Denied)
	_, err = del(o, 1, "k", 1, "wf-a")
	testing.expect_value(t, err, Error.Denied)
	_, err = call(o, Request{channel = 1, op = .List, scope = "wf-a"})
	testing.expect_value(t, err, Error.Denied)
	_, err = call(o, Request{channel = 1, op = .Query, scope = "wf-a", pattern = "4"})
	testing.expect_value(t, err, Error.Denied)
	// An exact foreign delete misses, the local delete hits.
	res, derr := del(o, 1, "k", 0)
	testing.expect_value(t, derr, Error.None)
	testing.expect(t, !res.applied)
	v, _, _ := read(o, 0, "k")
	testing.expect_value(t, v, "42")
	// A shared scope needs the grant of both channels.
	_, err = set(o, 0, "s", `"shared"`, 0, "p1")
	testing.expect_value(t, err, Error.None)
	v, _, _ = read(o, 1, "s", "p1")
	testing.expect_value(t, v, `"shared"`)
	_, err = set(o, 3, "s", `"x"`, 1, "p1")
	testing.expect_value(t, err, Error.Denied)
	// The read-only channel and unknown channels cannot write.
	_, err = set(o, 2, "k", `1`, 0)
	testing.expect_value(t, err, Error.Denied)
	_, err = set(o, 9, "k", `1`, 0)
	testing.expect_value(t, err, Error.Denied)
	_, err = set(o, -1, "k", `1`, 0)
	testing.expect_value(t, err, Error.Denied)
	// Page records need their own grant.
	_, err = set(o, 3, "noko/page-state/1", `{}`, 0)
	testing.expect_value(t, err, Error.Reserved_Key)
	_, err = call(o, Request{channel = 3, op = .Set, kind = .Internal, key = "noko/page-state/1", value = `{}`})
	testing.expect_value(t, err, Error.Denied)
	res, derr = del(o, 0, "k", 1)
	testing.expect_value(t, derr, Error.None)
	testing.expect(t, res.applied)
	// Nothing the denied calls tried leaked into the head.
	_, after, _ := read(o, 0, "k")
	testing.expect(t, after.exists && !after.live)
	testing.expect_value(t, after.revision, u64(2))
}

@(test)
null_is_a_live_value_not_a_miss :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	_, err := set(o, 0, "n", `null`, 0)
	testing.expect_value(t, err, Error.None)
	v, r, _ := read(o, 0, "n")
	testing.expect(t, r.live)
	testing.expect_value(t, v, "null")
	_, miss, _ := read(o, 0, "absent")
	testing.expect(t, !miss.exists && !miss.live)
	testing.expect_value(t, miss.revision, u64(0))
}

@(test)
tombstone_fence_survives_restart_and_stale_recreation_conflicts :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	clock_n = 0
	o := open_owner(t, root, true, stepping_clock)
	res, err := set(o, 0, "k", `"a"`, 0)
	testing.expect_value(t, res.revision, u64(1))
	res, err = set(o, 0, "k", `"b"`, 1)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, res.revision, u64(2))
	testing.expect(t, !res.created)
	// The creation time survives the update, the update time moves.
	got, _ := call(o, Request{channel = 0, op = .Head, key = "k"})
	testing.expect_value(t, got.entry.created, clock_values[0])
	testing.expect_value(t, got.entry.updated, clock_values[1])
	destroy_result(&got)
	// A stale writer and a stale delete conflict and see the head.
	res, err = set(o, 0, "k", `"c"`, 1)
	testing.expect_value(t, err, Error.Conflict)
	testing.expect_value(t, res.revision, u64(2))
	_, err = del(o, 0, "k", 1)
	testing.expect_value(t, err, Error.Conflict)
	res, err = del(o, 0, "k", 2)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, res.applied)
	testing.expect_value(t, res.revision, u64(3))
	// A matching delete of a deleted stream returns false without advancing.
	res, err = del(o, 0, "k", 3)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, !res.applied)
	testing.expect_value(t, res.revision, u64(3))
	close(o)
	// After a restart the workflow sees a miss and the typed reader the fence.
	again := open_owner(t, root, false, stepping_clock)
	defer close(again)
	v, r, _ := read(again, 0, "k")
	testing.expect(t, r.exists && !r.live)
	testing.expect_value(t, r.revision, u64(3))
	testing.expect_value(t, v, "")
	res, err = set(again, 0, "k", `"z"`, 0)
	testing.expect_value(t, err, Error.Conflict)
	testing.expect_value(t, res.revision, u64(3))
	_, err = set(again, 0, "k", `"z"`, 2)
	testing.expect_value(t, err, Error.Conflict)
	res, err = set(again, 0, "k", `"z"`, 3)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, res.revision, u64(4))
	testing.expect(t, res.created)
	got, _ = call(again, Request{channel = 0, op = .Head, key = "k"})
	defer destroy_result(&got)
	testing.expect_value(t, got.entry.created, clock_values[3])
}

@(test)
two_channels_race_at_one_parent_and_one_wins :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	_, err := set(o, 0, "k", `0`, 0, "p1")
	testing.expect_value(t, err, Error.None)
	// Write against write at parent 1.
	res, e1 := set(o, 0, "k", `"left"`, 1, "p1")
	testing.expect_value(t, e1, Error.None)
	testing.expect_value(t, res.revision, u64(2))
	res2, e2 := set(o, 1, "k", `"right"`, 1, "p1")
	testing.expect_value(t, e2, Error.Conflict)
	testing.expect_value(t, res2.revision, u64(2))
	// Delete against write at parent 2, the other order.
	_, e3 := del(o, 1, "k", 2, "p1")
	testing.expect_value(t, e3, Error.None)
	_, e4 := set(o, 0, "k", `"late"`, 2, "p1")
	testing.expect_value(t, e4, Error.Conflict)
	v, r, _ := read(o, 0, "k", "p1")
	testing.expect(t, !r.live)
	testing.expect_value(t, r.revision, u64(3))
	testing.expect_value(t, v, "")
}

@(test)
list_pages_are_literal_binary_ordered_and_hide_deleted_rows :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	for key in ([]string{"a%1", "a%2", "a_3", "a\x00z", "a", "b"}) {
		_, err := set(o, 0, key, `"v"`, 0)
		testing.expect_value(t, err, Error.None)
	}
	// The internal kind never joins an ordinary enumeration.
	_, perr := call(o, Request{channel = 0, op = .Set, kind = .Internal, key = "noko/page-state/1", value = `{"n":1}`})
	testing.expect_value(t, perr, Error.None)
	list :: proc(tt: ^testing.T, oo: ^Owner, prefix: string, limit, offset: int) -> (string, bool) {
		page, perr := call(oo, Request{channel = 0, op = .List, prefix = prefix, limit = limit, offset = offset})
		defer destroy_result(&page)
		testing.expect_value(tt, perr, Error.None)
		joined, _ := strings.clone(keys_of(page), context.temp_allocator)
		return joined, page.more
	}
	keys, more := list(t, o, "a%", 0, 0)
	testing.expect_value(t, keys, "a%1,a%2")
	testing.expect(t, !more)
	keys, _ = list(t, o, "a%", 0, 1)
	testing.expect_value(t, keys, "a%2")
	// Binary order puts the NUL and the percent sign before the underscore.
	keys, more = list(t, o, "a", 3, 0)
	testing.expect_value(t, keys, "a,a\x00z,a%1")
	testing.expect(t, more)
	keys, _ = list(t, o, "", 0, 0)
	testing.expect_value(t, keys, "a,a\x00z,a%1,a%2,a_3,b")
	_, err := del(o, 0, "a%1", 1)
	testing.expect_value(t, err, Error.None)
	keys, more = list(t, o, "a%", 1, 0)
	testing.expect_value(t, keys, "a%2")
	testing.expect(t, !more)
	res, lerr := call(o, Request{channel = 0, op = .List, prefix = "a%", limit = 1})
	testing.expect_value(t, lerr, Error.None)
	testing.expect_value(t, res.entries[0].value, `"v"`)
	testing.expect_value(t, res.entries[0].revision, u64(1))
	destroy_result(&res)
	_, lerr = call(o, Request{channel = 0, op = .List, limit = 101})
	testing.expect_value(t, lerr, Error.Bad_Page)
	_, lerr = call(o, Request{channel = 0, op = .List, offset = 100001})
	testing.expect_value(t, lerr, Error.Bad_Page)
	_, lerr = call(o, Request{channel = 0, op = .List, offset = -1})
	testing.expect_value(t, lerr, Error.Bad_Page)
}

@(test)
reserved_names_and_internal_kinds_are_isolated :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	for key in ([]string{"noko/page-state/61", "noko/gateway/x", "noko/page-state/"}) {
		_, err := set(o, 0, key, `1`, 0)
		testing.expect_value(t, err, Error.Reserved_Key)
		_, err = del(o, 0, key, 0)
		testing.expect_value(t, err, Error.Reserved_Key)
		_, _, err = read(o, 0, key)
		testing.expect_value(t, err, Error.Reserved_Key)
	}
	page := Request {
		channel = 0,
		op      = .Set,
		kind    = .Internal,
		key     = "noko/page-state/61",
		value   = `{"count":1}`,
	}
	res, err := call(o, page)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, res.revision, u64(1))
	// A stale page update conflicts, the exact one advances.
	res, err = call(o, page)
	testing.expect_value(t, err, Error.Conflict)
	page.expected = 1
	res, err = call(o, page)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, res.revision, u64(2))
	v, _, _ := read(o, 0, "noko/page-state/61", "", .Internal)
	testing.expect_value(t, v, `{"count":1}`)
	// Only the page prefix is accepted there and a page has no delete.
	page.key = "plain"
	_, err = call(o, page)
	testing.expect_value(t, err, Error.Bad_Key)
	_, err = call(o, Request{channel = 0, op = .Delete, kind = .Internal, key = "noko/page-state/61", expected = 2})
	testing.expect_value(t, err, Error.Bad_Page)
	_, err = call(o, Request{channel = 0, op = .List, kind = .Internal})
	testing.expect_value(t, err, Error.Invalid)
	// Ordinary enumeration and query never see it, even with an empty prefix.
	list, lerr := call(o, Request{channel = 0, op = .List})
	testing.expect_value(t, lerr, Error.None)
	testing.expect_value(t, len(list.entries), 0)
	query, qerr := call(o, Request{channel = 0, op = .Query, pattern = "count"})
	testing.expect_value(t, qerr, Error.None)
	testing.expect_value(t, len(query.entries), 0)
	testing.expect(t, query.complete)
	destroy_result(&list)
	destroy_result(&query)
}

@(test)
byte_and_name_edges_are_exact :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	long_key := string(filled(records.MAX_KEY, 'k'))
	_, err := set(o, 0, long_key, `1`, 0)
	testing.expect_value(t, err, Error.None)
	_, err = set(o, 0, string(filled(records.MAX_KEY + 1, 'k')), `1`, 0)
	testing.expect_value(t, err, Error.Bad_Key)
	for bad in ([]string{"", "  ", "\t\n", "\xff"}) {
		_, err = set(o, 0, bad, `1`, 0)
		testing.expect_value(t, err, Error.Bad_Key)
	}
	// Embedded NUL is an ordinary byte and a different key.
	_, err = set(o, 0, "a\x00b", `2`, 0)
	testing.expect_value(t, err, Error.None)
	_, miss, _ := read(o, 0, "a")
	testing.expect(t, !miss.exists)
	_, err = call(o, Request{channel = 0, op = .Get, scope = string(filled(records.MAX_SCOPE + 1, 's')), key = "k"})
	testing.expect_value(t, err, Error.Bad_Scope)
	// Value bytes. The record cap equals the value cap and one byte more fails.
	// A value at the cap is refused once key and timestamps push the stored cost over.
	_, serr := set(o, 0, "big", quoted(records.MAX_JSON), 0)
	testing.expect_value(t, serr, Error.Too_Large)
	_, nobig, _ := read(o, 0, "big")
	testing.expect(t, !nobig.exists)
	// An oversized compatibility row is seeded directly to cover the read path.
	big_seed := `INSERT INTO streams(scope,kind,key,revision,live,value,created,updated) SELECT CAST('wf-a' AS BLOB),0,CAST('big' AS BLOB),1,1,CAST('"' || replace(hex(zeroblob(499999)),'0','a') || '"' AS BLOB),'c','u'`
	testing.expect(t, raw_sql(root, big_seed))
	_, serr = set(o, 0, "big2", quoted(records.MAX_JSON + 1), 0)
	testing.expect_value(t, serr, Error.Too_Large)
	_, none, _ := read(o, 0, "big2")
	testing.expect(t, !none.exists)
	// Stored cost sums key, value and both timestamps. Equality fits.
	_, serr = set(o, 0, "e", quoted(records.MAX_JSON - 1 - 2 * len(FIXED)), 0)
	testing.expect_value(t, serr, Error.None)
	_, serr = set(o, 0, "f", quoted(records.MAX_JSON - 2 * len(FIXED)), 0)
	testing.expect_value(t, serr, Error.Too_Large)
	_, nof, _ := read(o, 0, "f")
	testing.expect(t, !nof.exists)
	_, _, gerr := read(o, 0, "e")
	testing.expect_value(t, gerr, Error.None)
	_, _, gerr = read(o, 0, "big")
	testing.expect_value(t, gerr, Error.Too_Large)
	head, herr := call(o, Request{channel = 0, op = .Head, key = "big"})
	testing.expect_value(t, herr, Error.None)
	testing.expect(t, head.live)
	destroy_result(&head)
	// Malformed and over-deep values.
	for bad in ([]string{"", "{", `{"a":}`, "\xff", `"\ud800"x`, nest(records.MAX_DEPTH + 2)}) {
		_, serr = set(o, 0, "bad", bad, 0)
		testing.expect_value(t, serr, Error.Bad_Value)
	}
	_, serr = set(o, 0, "deep", nest(records.MAX_DEPTH + 1), 0)
	testing.expect_value(t, serr, Error.None)
	_, serr = set(o, 0, "x", `1`, u64(max(i64)) + 1)
	testing.expect_value(t, serr, Error.Invalid)
	// Workflow names obey the scope bound at launch.
	chans := [1]Channel{{workflow = string(filled(records.MAX_SCOPE + 1, 'w')), allowed = ALL}}
	bad, berr := open(root, "principal-1", chans[:], Config{create = true})
	testing.expect_value(t, berr, Error.Invalid)
	testing.expect(t, bad == nil)
}

@(test)
signed_maximum_revision_is_refused_without_change :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	_, err := set(o, 0, "m", `1`, 0)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, raw_sql(root, "UPDATE streams SET revision=9223372036854775807 WHERE key=CAST('m' AS BLOB)"))
	res, serr := set(o, 0, "m", `2`, u64(max(i64)))
	testing.expect_value(t, serr, Error.Overflow)
	testing.expect_value(t, res.revision, u64(max(i64)))
	_, derr := del(o, 0, "m", u64(max(i64)))
	testing.expect_value(t, derr, Error.Overflow)
	v, r, _ := read(o, 0, "m")
	testing.expect_value(t, v, "1")
	testing.expect_value(t, r.revision, u64(max(i64)))
}

@(test)
query_matches_japanese_substrings_and_byte_literal_marks :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	rows := [6][2]string {
		{"k1", `"日本語"`},
		{"k2", `"日本"`},
		{"k3", `"語"`},
		{"k4", `{"t":"日本語"}`},
		{"k5", "\"é\""},
		{"k6", `"x\n日本語\ny"`},
	}
	for r in rows {
		_, err := set(o, 0, r[0], r[1], 0)
		testing.expect_value(t, err, Error.None)
	}
	ask :: proc(tt: ^testing.T, oo: ^Owner, ch: int, pattern: string) -> string {
		found, ferr := call(oo, Request{channel = ch, op = .Query, pattern = pattern})
		defer destroy_result(&found)
		testing.expect_value(tt, ferr, Error.None)
		testing.expect(tt, found.complete, pattern)
		testing.expect_value(tt, found.reason, records.Reason.None)
		joined, _ := strings.clone(keys_of(found), context.temp_allocator)
		return joined
	}
	testing.expect_value(t, ask(t, o, 0, "日"), "k1,k2,k4,k6")
	testing.expect_value(t, ask(t, o, 0, "日本"), "k1,k2,k4,k6")
	testing.expect_value(t, ask(t, o, 0, "日本語"), "k1,k4,k6")
	testing.expect_value(t, ask(t, o, 0, "語"), "k1,k3,k4,k6")
	testing.expect_value(t, ask(t, o, 0, "e"), "k5")
	// Matching is by bytes. A composed letter is not the decomposed pair.
	testing.expect_value(t, ask(t, o, 0, "é"), "")
	testing.expect_value(t, ask(t, o, 0, "^日本語$"), "k1,k6")
	testing.expect_value(t, ask(t, o, 0, "日本語|e"), "k1,k4,k5,k6")
	// Another workflow scope and a deleted row are not scanned.
	testing.expect_value(t, ask(t, o, 1, "日"), "")
	_, err := del(o, 0, "k1", 1)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, ask(t, o, 0, "日本語"), "k4,k6")
	for bad in ([]string{"a.*", "(a)", "[a]", "a\\d", "", string(filled(records.MAX_PATTERN + 1, 'a'))}) {
		_, qerr := call(o, Request{channel = 0, op = .Query, pattern = bad})
		testing.expect_value(t, qerr, Error.Bad_Pattern)
	}
}

@(test)
interrupted_query_is_incomplete_and_the_next_call_succeeds :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	for key in ([]string{"r1", "r2", "r3", "r4", "r5"}) {
		_, err := set(o, 0, key, `"v"`, 0)
		testing.expect_value(t, err, Error.None)
	}
	stop := Cancel {
		trip_after = 4,
	}
	res, err := call(o, Request{channel = 0, op = .Query, pattern = "zz", cancel = &stop})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, !res.complete)
	testing.expect_value(t, res.reason, records.Reason.Interrupted)
	testing.expect(t, res.visited < 5)
	destroy_result(&res)
	again, aerr := call(o, Request{channel = 0, op = .Query, pattern = "zz"})
	testing.expect_value(t, aerr, Error.None)
	testing.expect(t, again.complete)
	testing.expect_value(t, again.visited, 5)
	destroy_result(&again)
	// A call cancelled before it starts changes nothing and the next one runs.
	early := Cancel{}
	cancel(&early)
	_, serr := call(o, Request{channel = 0, op = .Set, key = "r6", value = `1`, cancel = &early})
	testing.expect_value(t, serr, Error.Cancelled)
	_, miss, _ := read(o, 0, "r6")
	testing.expect(t, !miss.exists)
}

@(test)
query_caps_report_incomplete_with_a_reason :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	rows_sql := `INSERT INTO streams(scope,kind,key,revision,live,value,created,updated) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<4097) SELECT CAST('wf-a' AS BLOB),0,CAST(printf('k%05d',i) AS BLOB),1,1,CAST('"v"' AS BLOB),'c','u' FROM n`
	testing.expect(t, raw_sql(root, rows_sql))
	res, err := call(o, Request{channel = 0, op = .Query, pattern = "zzz"})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, !res.complete)
	testing.expect_value(t, res.reason, records.Reason.Rows)
	testing.expect_value(t, res.visited, records.MAX_ROWS)
	destroy_result(&res)
	// Exactly the cap is a complete miss.
	testing.expect(t, raw_sql(root, "DELETE FROM streams WHERE key=CAST('k04097' AS BLOB)"))
	res, err = call(o, Request{channel = 0, op = .Query, pattern = "zzz"})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, res.complete)
	testing.expect_value(t, res.visited, records.MAX_ROWS)
	destroy_result(&res)
	// Byte cap, then the matcher transition cap, over nine maximal rows.
	testing.expect(t, raw_sql(root, "DELETE FROM streams"))
	big_sql := `INSERT INTO streams(scope,kind,key,revision,live,value,created,updated) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<9) SELECT CAST('wf-a' AS BLOB),0,CAST(printf('b%d',i) AS BLOB),1,1,CAST('"' || replace(hex(zeroblob(499999)),'0','a') || '"' AS BLOB),'c','u' FROM n`
	testing.expect(t, raw_sql(root, big_sql))
	res, err = call(o, Request{channel = 0, op = .Query, pattern = "zzz"})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, !res.complete)
	testing.expect_value(t, res.reason, records.Reason.Bytes)
	testing.expect_value(t, res.visited, 8)
	testing.expect_value(t, res.scanned, 8 * records.MAX_JSON)
	destroy_result(&res)
	res, err = call(o, Request{channel = 0, op = .Query, pattern = "zzz|yyy|xxx"})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, !res.complete)
	testing.expect_value(t, res.reason, records.Reason.Transitions)
	destroy_result(&res)
}

@(test)
cancel_while_a_real_write_lock_is_held :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	_, err := set(o, 0, "k", `"a"`, 0)
	testing.expect_value(t, err, Error.None)
	holder := raw_open(root)
	testing.expect(t, holder != nil)
	defer if holder != nil {
		sqlite3_close(holder)
	}
	testing.expect_value(t, exec(holder, "BEGIN IMMEDIATE"), Error.None)
	// Reads still pass. A writer waits, polls and is cancelled.
	v, _, rerr := read(o, 0, "k")
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, v, `"a"`)
	stop := Cancel {
		trip_after = 4,
	}
	_, werr := call(o, Request{channel = 0, op = .Set, key = "k", value = `"b"`, expected = 1, cancel = &stop})
	testing.expect_value(t, werr, Error.Cancelled)
	// Without cancellation the bounded wait ends in Busy.
	_, werr = set(o, 0, "k", `"b"`, 1)
	testing.expect_value(t, werr, Error.Busy)
	testing.expect_value(t, exec(holder, "ROLLBACK"), Error.None)
	// The head is unchanged and the next call succeeds.
	res, nerr := set(o, 0, "k", `"b"`, 1)
	testing.expect_value(t, nerr, Error.None)
	testing.expect_value(t, res.revision, u64(2))
}

@(test)
precommit_and_postcommit_faults_report_unknown_outcome_and_reconcile :: proc(t: ^testing.T) {
	when FAULTS {
		root := make_root(t)
		defer drop_root(root)
		o := open_owner(t, root)
		defer close(o)
		hook = test_hook
		defer {
			hook = nil
			armed = false
		}
		_, err := set(o, 0, "k", `"a"`, 0)
		testing.expect_value(t, err, Error.None)
		// An interrupted sync before commit leaves the old head.
		armed, target = true, .Before_Commit
		_, err = set(o, 0, "k", `"b"`, 1)
		testing.expect_value(t, err, Error.Unknown_Outcome)
		armed = false
		v, r, _ := read(o, 0, "k")
		testing.expect_value(t, v, `"a"`)
		testing.expect_value(t, r.revision, u64(1))
		// A lost reply after commit keeps the change. A blind retry conflicts.
		armed, target = true, .After_Commit
		_, err = set(o, 0, "k", `"b"`, 1)
		testing.expect_value(t, err, Error.Unknown_Outcome)
		armed = false
		v, r, _ = read(o, 0, "k")
		testing.expect_value(t, v, `"b"`)
		testing.expect_value(t, r.revision, u64(2))
		_, err = set(o, 0, "k", `"b"`, 1)
		testing.expect_value(t, err, Error.Conflict)
		// A dropped handle after an uncertain commit reopens under the same lock.
		drop_database(o)
		v, r, _ = read(o, 0, "k")
		testing.expect_value(t, v, `"b"`)
		testing.expect_value(t, r.revision, u64(2))
		_, err = set(o, 0, "k", `"c"`, 2)
		testing.expect_value(t, err, Error.None)
	}
}

// Copy a database file and its hot journal while a writer is mid transaction.
@(private = "file")
copy_file :: proc(from_dir, to_dir, name: string) -> bool {
	src := posix.open(fmt.ctprintf("%s/%s", from_dir, name), {.RDWR, .CLOEXEC})
	if src < 0 {
		return false
	}
	defer posix.close(src)
	st: posix.stat_t
	if posix.fstat(src, &st) != .OK {
		return false
	}
	data := make([]u8, int(st.st_size), context.temp_allocator)
	got := 0
	for got < len(data) {
		want := int(len(data)) - int(got)
		n := posix.read(src, raw_data(data[got:]), uint(want))
		if n <= 0 {
			return false
		}
		got += int(n)
	}
	dst := posix.open(fmt.ctprintf("%s/%s", to_dir, name), {.RDWR, .CREAT, .EXCL, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if dst < 0 {
		return false
	}
	defer posix.close(dst)
	put := 0
	for put < len(data) {
		want := int(len(data)) - int(put)
		n := posix.write(dst, raw_data(data[put:]), uint(want))
		if n <= 0 {
			return false
		}
		put += int(n)
	}
	return true
}

@(test)
hot_journal_recovers_to_the_old_state_before_validation :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	copy_root := make_root(t)
	defer drop_root(copy_root)
	o := open_owner(t, root)
	_, err := set(o, 0, "k", `"old"`, 0)
	testing.expect_value(t, err, Error.None)
	seed := `INSERT INTO streams(scope,kind,key,revision,live,value,created,updated) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<300) SELECT CAST('wf-a' AS BLOB),0,CAST(printf('r%04d',i) AS BLOB),1,1,CAST('"v"' AS BLOB),'c','u' FROM n`
	testing.expect(t, raw_sql(root, seed))
	// A writer with a tiny cache spills dirty pages, so a journal exists mid transaction.
	writer := raw_open(root)
	testing.expect(t, writer != nil)
	testing.expect_value(t, exec(writer, "PRAGMA cache_size=1"), Error.None)
	testing.expect_value(t, exec(writer, "BEGIN"), Error.None)
	grow := `UPDATE streams SET value=CAST('"' || replace(hex(zeroblob(1000)),'0','b') || '"' AS BLOB)`
	testing.expect_value(t, exec(writer, strings.clone_to_cstring(grow, context.temp_allocator)), Error.None)
	testing.expect(t, copy_file(root, copy_root, DB_NAME))
	// The crash image must carry a pending on-disk transaction: a non-empty journal.
	testing.expect(t, copy_file(root, copy_root, JOURNAL_NAME))
	jst: posix.stat_t
	testing.expect(t, posix.stat(fmt.ctprintf("%s/%s", copy_root, JOURNAL_NAME), &jst) == .OK)
	testing.expect(t, jst.st_size > 0)
	testing.expect_value(t, exec(writer, "ROLLBACK"), Error.None)
	sqlite3_close(writer)
	close(o)
	recovered, oerr := open_with(copy_root, true, fixed_clock)
	testing.expect_value(t, oerr, Error.None)
	if oerr == .None {
		defer close(recovered)
		v, r, _ := read(recovered, 0, "k")
		testing.expect_value(t, v, `"old"`)
		testing.expect_value(t, r.revision, u64(1))
		res, qerr := call(recovered, Request{channel = 0, op = .List, prefix = "r", limit = 100})
		testing.expect_value(t, qerr, Error.None)
		testing.expect_value(t, len(res.entries), 100)
		testing.expect_value(t, res.entries[0].value, `"v"`)
		destroy_result(&res)
	}
}

@(private = "file")
identity_of :: proc(root: string) -> (Pin, bool) {
	fd := posix.open(strings.clone_to_cstring(root, context.temp_allocator), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {
		return {}, false
	}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return {}, false
	}
	return Pin{set = true, device = i32(st.st_dev), inode = u64(st.st_ino)}, true
}

// Run from unsafe_directories_aliases_and_siblings_are_refused so the fixed
// focused test list executes it.
@(private = "file")
check_held_identity_pin_rejects_a_wrong_target_before_any_write :: proc(t: ^testing.T) {
	good := make_root(t)
	defer drop_root(good)
	wrong := make_root(t)
	defer drop_root(wrong)
	pin, pok := identity_of(good)
	other, ook := identity_of(wrong)
	testing.expect(t, pok && ook && pin != other)
	chans := [1]Channel{{workflow = "wf-a", allowed = ALL}}
	// A wrong target is refused and nothing is created in it.
	_, err := open(wrong, "principal-1", chans[:], Config{create = true, wait_ms = 30, clock = fixed_clock, pin = pin})
	testing.expect_value(t, err, Error.Unsafe)
	for name in ([]string{DB_NAME, LOCK_NAME, JOURNAL_NAME, WAL_NAME, SHM_NAME}) {
		st: posix.stat_t
		path := strings.clone_to_cstring(fmt.tprintf("%s/%s", wrong, name), context.temp_allocator)
		testing.expect(t, posix.stat(path, &st) != .OK, name)
	}
	// A device mismatch alone is refused as well.
	bent := pin
	bent.device += 1
	_, derr := open(good, "principal-1", chans[:], Config{create = true, wait_ms = 30, clock = fixed_clock, pin = bent})
	testing.expect_value(t, derr, Error.Unsafe)
	lock: posix.stat_t
	testing.expect(t, posix.stat(strings.clone_to_cstring(fmt.tprintf("%s/%s", good, LOCK_NAME), context.temp_allocator), &lock) != .OK)
	// The matching pin opens the store.
	o, verr := open(good, "principal-1", chans[:], Config{create = true, wait_ms = 30, clock = fixed_clock, pin = pin})
	testing.expect_value(t, verr, Error.None)
	close(o)
}

@(test)
unsafe_directories_aliases_and_siblings_are_refused ::proc(t: ^testing.T) {
	check_held_identity_pin_rejects_a_wrong_target_before_any_write(t)
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	_, err := set(o, 0, "k", `1`, 0)
	testing.expect_value(t, err, Error.None)
	close(o)
	// Plain trusted names only.
	for bad in ([]string{"rel/dir", "/", fmt.tprintf("%s/", root), fmt.tprintf("%s/../x", root), fmt.tprintf("%s/./x", root), ""}) {
		_, e := open_with(bad, true, fixed_clock)
		testing.expect_value(t, e, Error.Invalid)
	}
	// A symlink alias of the canonical root.
	alias := fmt.tprintf("%s-alias", root)
	testing.expect(t, posix.symlink(strings.clone_to_cstring(root, context.temp_allocator), strings.clone_to_cstring(alias, context.temp_allocator)) == .OK)
	_, aerr := open_with(alias, false, fixed_clock)
	testing.expect_value(t, aerr, Error.Unsafe)
	posix.unlink(strings.clone_to_cstring(alias, context.temp_allocator))
	// A directory that is not exactly 0700.
	root_c := strings.clone_to_cstring(root, context.temp_allocator)
	testing.expect(t, posix.chmod(root_c, transmute(posix.mode_t)u16(0o755)) == .OK)
	_, merr := open_with(root, false, fixed_clock)
	testing.expect_value(t, merr, Error.Unsafe)
	testing.expect(t, posix.chmod(root_c, transmute(posix.mode_t)u16(0o700)) == .OK)
	// A hard-linked database file.
	db_path := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, DB_NAME), context.temp_allocator)
	extra := strings.clone_to_cstring(fmt.tprintf("%s/records.sqlite.extra", root), context.temp_allocator)
	testing.expect(t, posix.link(db_path, extra) == .OK)
	_, lerr := open_with(root, false, fixed_clock)
	testing.expect_value(t, lerr, Error.Unsafe)
	posix.unlink(extra)
	// A write-ahead sibling is not part of rollback journaling.
	wal := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, WAL_NAME), context.temp_allocator)
	fd := posix.open(wal, {.RDWR, .CREAT, .EXCL, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, fd >= 0)
	posix.close(fd)
	_, werr := open_with(root, false, fixed_clock)
	testing.expect_value(t, werr, Error.Unsafe)
	posix.unlink(wal)
	// With every hazard removed the same store opens again.
	again := open_owner(t, root, false)
	v, _, _ := read(again, 0, "k")
	testing.expect_value(t, v, "1")
	close(again)
}

@(test)
rendered_templates_are_stored_and_read_back :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	o := open_owner(t, root)
	defer close(o)
	input, ierr := json.parse(transmute([]u8)string(`{"cursor":{"after":"a1"},"n":3}`), allocator = context.temp_allocator)
	testing.expect_value(t, ierr, json.Error.None)
	tmpl, terr := json.parse(transmute([]u8)string(`{"c":"{{ cursor }}","k":["{{n}}"]}`), allocator = context.temp_allocator)
	testing.expect_value(t, terr, json.Error.None)
	spent := 0
	rendered, rerr := records.render(tmpl, input, &spent, context.temp_allocator)
	testing.expect_value(t, rerr, records.Render_Error.None)
	text, merr := json.marshal(rendered, allocator = context.temp_allocator)
	testing.expect_value(t, merr, nil)
	_, err := set(o, 0, "tpl", string(text), 0)
	testing.expect_value(t, err, Error.None)
	v, _, _ := read(o, 0, "tpl")
	testing.expect_value(t, v, string(text))
	back, perr := json.parse(transmute([]u8)v, allocator = context.temp_allocator)
	testing.expect_value(t, perr, json.Error.None)
	obj, is_obj := back.(json.Object)
	testing.expect(t, is_obj)
	cursor, is_cursor := obj["c"].(json.Object)
	testing.expect(t, is_cursor)
	after, _ := cursor["after"].(json.String)
	testing.expect_value(t, string(after), "a1")
}

@(private = "file")
Failing :: struct {
	remaining: int,
	inner:     mem.Allocator,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if s.remaining <= 0 {
			return nil, .Out_Of_Memory
		}
		s.remaining -= 1
	}
	return s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
failed_allocations_release_every_handle_and_leak_nothing :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	succeeded := false
	for budget in 0 ..< 400 {
		state := Failing {
			remaining = budget,
			inner     = context.allocator,
		}
		alloc := mem.Allocator {
			procedure = failing_proc,
			data      = &state,
		}
		o, err := open_with(root, true, fixed_clock, alloc)
		if err != .None {
			// A failed open owns nothing, and the lock is free for the next try.
			testing.expect(t, o == nil)
			testing.expect(t, err == .Resource, fmt.tprintf("budget %d error %v", budget, err))
			continue
		}
		ok := true
		res, serr := call(o, Request{channel = 0, op = .Set, key = "k", value = `"v"`, expected = 0}, alloc)
		if serr == .Conflict {
			// An earlier budget committed it. Read the fence instead.
			serr = .None
		}
		ok &&= serr == .None
		for req in ([]Request{
				{channel = 0, op = .Get, key = "k"},
				{channel = 0, op = .Head, key = "k"},
				{channel = 0, op = .List},
				{channel = 0, op = .Query, pattern = "v"},
			}) {
			got, gerr := call(o, req, alloc)
			testing.expect(t, gerr == .None || gerr == .Resource, fmt.tprintf("budget %d op %v error %v", budget, req.op, gerr))
			ok &&= gerr == .None
			destroy_result(&got, alloc)
		}
		destroy_result(&res, alloc)
		close(o)
		if ok {
			succeeded = true
			break
		}
	}
	testing.expect(t, succeeded)
}
