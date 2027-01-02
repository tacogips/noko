#+test
#+build darwin
package keylocal

// Native tests over real private directories. The gate passes a canonical
// absolute private directory with -define:SERVICEKEY_TEST_ROOT. Every test
// makes its own directories below it and uses freshly generated material only.
// Times are injected. Without the root every test fails.

import sk ".."
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

TEST_ROOT :: #config(SERVICEKEY_TEST_ROOT, "")

// A listener also raises the floor by real elapsed time after its mount at
// 1000. Requests use a later injected second so that slow disks cannot make the
// injected clock look rolled back.
@(private = "file")
REQUEST_WALL :: u64(1030)

@(private = "file")
fixtures: int

@(private = "file")
Fixture :: struct {
	base, keys, out_dir, out: string,
}

@(private = "file")
INSTANCE := [ID_BYTES]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}

@(private = "file")
c :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
permissions :: proc(bits: u16) -> posix.mode_t {
	return transmute(posix.mode_t)bits
}

@(private = "file")
fixture :: proc(t: ^testing.T) -> (f: Fixture) {
	testing.expect(t, TEST_ROOT != "", "SERVICEKEY_TEST_ROOT must name a private absolute directory")
	fixtures += 1
	f.base = fmt.tprintf("%s/store%d", TEST_ROOT, fixtures)
	f.keys = fmt.tprintf("%s/keys", f.base)
	f.out_dir = fmt.tprintf("%s/out", f.base)
	f.out = fmt.tprintf("%s/token", f.out_dir)
	for dir in ([]string{f.base, f.keys, f.out_dir}) {
		testing.expect(t, posix.mkdir(c(dir), permissions(0o700)) == .OK)
	}
	return
}

// The bytes of a file, or nothing when it does not exist.
@(private = "file")
slurp :: proc(path: string) -> (data: []u8, found: bool) {
	fd := posix.open(c(path), {})
	if i32(fd) < 0 {return nil, false}
	defer posix.close(fd)
	buf := make([]u8, 1 << 20, context.temp_allocator)
	total := 0
	for total < len(buf) {
		remaining := len(buf) - total
		n := posix.read(fd, raw_data(buf[total:]), uint(remaining))
		if n <= 0 {break}
		total += int(n)
	}
	return buf[:total], true
}

@(private = "file")
token_of :: proc(t: ^testing.T, path: string) -> string {
	data, found := slurp(path)
	testing.expect(t, found && len(data) == DELIVERY_BYTES && data[TOKEN_BYTES] == '\n')
	if !found || len(data) != DELIVERY_BYTES {return ""}
	return string(data[:TOKEN_BYTES])
}

@(private = "file")
issued_id :: proc(t: ^testing.T, f: Fixture, scopes: sk.Scopes, generation: u64 = 1, ttl: u64 = 60, wall: u64 = 1000) -> [ID_BYTES]u8 {
	id, err := issue(f.keys, INSTANCE, generation, scopes, ttl, f.out, Options{wall = wall})
	testing.expect_value(t, err, Error.None)
	return id
}

@(test)
issue_delivers_once_and_admits_only_the_intersection :: proc(t: ^testing.T) {
	f := fixture(t)
	id := issued_id(t, f,{.Catalog_Read, .Catalog_Author})
	token := token_of(t, f.out)
	st: posix.stat_t
	testing.expect(t, posix.stat(c(f.out), &st) == .OK)
	testing.expect_value(t, meta_of(&st).mode, 0o100600)
	info, err := inspect(f.keys, id, Options{wall = 1000})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, info.state, State.Active)
	testing.expect_value(t, info.issued, 1000)
	testing.expect_value(t, info.expires, 1060)
	testing.expect_value(t, info.generation, 1)
	database, found := slurp(fmt.tprintf("%s/keys.db", f.keys))
	testing.expect(t, found && len(token) == TOKEN_BYTES)
	testing.expect(t, !strings.contains(string(database), token))
	testing.expect(t, !strings.contains(string(database), token[4:]))

	store: Store
	testing.expect_value(t, mount(&store, f.keys, INSTANCE, 1, .Catalog, {.Catalog_Read}, Options{wall = 1000}), Error.None)
	caller, ok, ierr := identify(&store, token, Options{wall = REQUEST_WALL})
	testing.expect_value(t, ierr, Error.None)
	testing.expect(t, ok && caller.id == id)
	testing.expect_value(t, caller.scopes, sk.Scopes{.Catalog_Read})
	decision, derr := dispatch(&store, id, {.Catalog_Read}, Options{wall = REQUEST_WALL})
	testing.expect_value(t, derr, Error.None)
	testing.expect_value(t, decision, sk.Decision.Admit)
	decision, _ = dispatch(&store, id, {.Catalog_Author}, Options{wall = REQUEST_WALL})
	testing.expect_value(t, decision, sk.Decision.Scope)
	wrong := fmt.tprintf("nk1_%s", strings.repeat("0", 64, context.temp_allocator))
	_, ok, ierr = identify(&store, wrong, Options{wall = REQUEST_WALL})
	testing.expect(t, !ok && ierr == .None)
	_, ok, _ = identify(&store, token[:TOKEN_BYTES - 1], Options{wall = REQUEST_WALL})
	testing.expect(t, !ok)
}

@(test)
expiry_is_half_open_and_survives_clock_rollback_and_reopen :: proc(t: ^testing.T) {
	f := fixture(t)
	id := issued_id(t, f,{.Catalog_Read})
	token := token_of(t, f.out)
	store: Store
	testing.expect_value(t, mount(&store, f.keys, INSTANCE, 1, .Catalog, {.Catalog_Read}, Options{wall = 1000}), Error.None)
	_, ok, _ := identify(&store, token, Options{wall = 1059})
	testing.expect(t, ok)
	_, ok, _ = identify(&store, token, Options{wall = 1060})
	testing.expect(t, !ok)
	_, ok, _ = identify(&store, token, Options{wall = 1061})
	testing.expect(t, !ok)
	_, ok, _ = identify(&store, token, Options{wall = 1001})
	testing.expect(t, !ok)
	decision, _ := dispatch(&store, id, {.Catalog_Read}, Options{wall = 1001})
	testing.expect_value(t, decision, sk.Decision.Clock)
	info, err := inspect(f.keys, id, Options{wall = 1})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, info.state, State.Expired)
}

@(test)
forward_jump_expires_and_maximum_values_are_checked :: proc(t: ^testing.T) {
	f := fixture(t)
	id := issued_id(t, f,{.Session_Status}, max(u64), 1, sk.TIME_MAX - 1)
	info, err := inspect(f.keys, id, Options{wall = sk.TIME_MAX})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, info.generation, max(u64))
	testing.expect_value(t, info.state, State.Expired)
	other := fmt.tprintf("%s/second", f.out_dir)
	_, err = issue(f.keys, INSTANCE, max(u64), {.Session_Status}, 1, other, Options{wall = sk.TIME_MAX})
	testing.expect_value(t, err, Error.Refused)
	_, found := slurp(other)
	testing.expect(t, !found)
}

@(test)
revocation_is_sticky_and_orders_before_the_next_dispatch :: proc(t: ^testing.T) {
	f := fixture(t)
	id := issued_id(t, f,{.Catalog_Read})
	token := token_of(t, f.out)
	store: Store
	testing.expect_value(t, mount(&store, f.keys, INSTANCE, 1, .Catalog, {.Catalog_Read}, Options{wall = 1000}), Error.None)
	_, ok, _ := identify(&store, token, Options{wall = REQUEST_WALL})
	testing.expect(t, ok)
	testing.expect_value(t, revoke(f.keys, id, Options{wall = REQUEST_WALL}), Error.None)
	decision, _ := dispatch(&store, id, {.Catalog_Read}, Options{wall = REQUEST_WALL})
	testing.expect_value(t, decision, sk.Decision.Revoked)
	_, ok, _ = identify(&store, token, Options{wall = REQUEST_WALL})
	testing.expect(t, !ok)
	testing.expect_value(t, revoke(f.keys, id, Options{wall = REQUEST_WALL}), Error.Refused)
	unknown: [ID_BYTES]u8
	testing.expect_value(t, revoke(f.keys, unknown, Options{wall = REQUEST_WALL}), Error.Refused)
	info, _ := inspect(f.keys, id, Options{wall = REQUEST_WALL})
	testing.expect_value(t, info.state, State.Revoked)
}

@(test)
generation_claims_fence_older_listeners :: proc(t: ^testing.T) {
	f := fixture(t)
	id := issued_id(t, f,{.Catalog_Read})
	token := token_of(t, f.out)
	old, newer, refused: Store
	wall := Options{wall = 1000}
	testing.expect_value(t, mount(&old, f.keys, INSTANCE, 1, .Catalog, {.Catalog_Read}, wall), Error.None)
	testing.expect_value(t, mount(&refused, f.keys, INSTANCE, 1, .Catalog, {.Catalog_Read}, wall), Error.Refused)
	other := INSTANCE
	other[0] = 9
	testing.expect_value(t, mount(&refused, f.keys, other, 3, .Catalog, {.Catalog_Read}, wall), Error.Refused)
	testing.expect_value(t, mount(&newer, f.keys, INSTANCE, 2, .Catalog, {.Catalog_Read}, wall), Error.None)
	later := Options{wall = REQUEST_WALL}
	decision, _ := dispatch(&old, id, {.Catalog_Read}, later)
	testing.expect_value(t, decision, sk.Decision.Fenced)
	_, ok, _ := identify(&newer, token, later)
	testing.expect(t, !ok)
	stale := fmt.tprintf("%s/stale", f.out_dir)
	_, err := issue(f.keys, INSTANCE, 1, {.Catalog_Read}, 60, stale, later)
	testing.expect_value(t, err, Error.Refused)
	_, err = issue(f.keys, INSTANCE, 2, {.Session_Status}, 60, stale, later)
	testing.expect_value(t, err, Error.Refused)
	_, err = issue(f.keys, other, 3, {.Catalog_Read}, 60, stale, later)
	testing.expect_value(t, err, Error.Refused)
}

@(test)
sink_and_entropy_failures_leave_no_delivery :: proc(t: ^testing.T) {
	f := fixture(t)
	_ = issued_id(t, f,{.Catalog_Read})
	first := token_of(t, f.out)
	// An existing file is never overwritten.
	_, err := issue(f.keys, INSTANCE, 1, {.Catalog_Read}, 60, f.out, Options{wall = 1000})
	testing.expect_value(t, err, Error.Unsafe)
	testing.expect_value(t, token_of(t, f.out), first)
	inside := fmt.tprintf("%s/token", f.keys)
	_, err = issue(f.keys, INSTANCE, 1, {.Catalog_Read}, 60, inside, Options{wall = 1000})
	testing.expect_value(t, err, Error.Unsafe)
	missing := fmt.tprintf("%s/absent/token", f.base)
	_, err = issue(f.keys, INSTANCE, 1, {.Catalog_Read}, 60, missing, Options{wall = 1000})
	testing.expect_value(t, err, Error.Unsafe)
	for fault in ([]Fault{.Entropy, .Short_Write}) {
		out := fmt.tprintf("%s/fault", f.out_dir)
		_, err = issue(f.keys, INSTANCE, 1, {.Catalog_Read}, 60, out, Options{wall = 1000, fault = fault})
		testing.expect_value(t, err, Error.Unavailable)
		_, found := slurp(out)
		testing.expect(t, !found)
	}
}

@(test)
uncertain_commits_never_report_success :: proc(t: ^testing.T) {
	f := fixture(t)
	_, err := issue(f.keys, INSTANCE, 1, {.Catalog_Read}, 60, f.out, Options{wall = 1000, fault = .Commit_Pending})
	testing.expect_value(t, err, Error.Uncertain)
	_, found := slurp(f.out)
	testing.expect(t, !found)
	id, aerr := issue(f.keys, INSTANCE, 1, {.Catalog_Read}, 60, f.out, Options{wall = 1000, fault = .Commit_Activate})
	testing.expect_value(t, aerr, Error.Uncertain)
	info, ierr := inspect(f.keys, id, Options{wall = 1000})
	testing.expect_value(t, ierr, Error.None)
	testing.expect_value(t, info.state, State.Pending)
	token := token_of(t, f.out)
	store: Store
	testing.expect_value(t, mount(&store, f.keys, INSTANCE, 1, .Catalog, {.Catalog_Read}, Options{wall = 1000}), Error.None)
	_, ok, _ := identify(&store, token, Options{wall = REQUEST_WALL})
	testing.expect(t, !ok)
	testing.expect_value(t, revoke(f.keys, id, Options{wall = 1000, fault = .Commit_Revoke}), Error.Uncertain)
	info, _ = inspect(f.keys, id, Options{wall = 1000})
	testing.expect_value(t, info.state, State.Pending)
}

@(test)
unsafe_and_replaced_paths_are_refused :: proc(t: ^testing.T) {
	f := fixture(t)
	id := issued_id(t, f,{.Catalog_Read})
	token := token_of(t, f.out)
	store: Store
	testing.expect_value(t, mount(&store, f.keys, INSTANCE, 1, .Catalog, {.Catalog_Read}, Options{wall = 1000}), Error.None)

	link := fmt.tprintf("%s/alias", f.base)
	testing.expect(t, posix.symlink("keys", c(link)) == .OK)
	_, err := inspect(link, id, Options{wall = 1000})
	testing.expect_value(t, err, Error.Unsafe)

	testing.expect(t, posix.chmod(c(f.keys), permissions(0o755)) == .OK)
	_, err = inspect(f.keys, id, Options{wall = 1000})
	testing.expect_value(t, err, Error.Unsafe)
	testing.expect(t, posix.chmod(c(f.keys), permissions(0o700)) == .OK)

	database := fmt.tprintf("%s/keys.db", f.keys)
	testing.expect(t, posix.chmod(c(database), permissions(0o644)) == .OK)
	_, err = inspect(f.keys, id, Options{wall = 1000})
	testing.expect_value(t, err, Error.Unsafe)
	testing.expect(t, posix.chmod(c(database), permissions(0o600)) == .OK)

	// A deleted database is never recreated by a reader or a listener.
	testing.expect(t, posix.unlink(c(database)) == .OK)
	_, ok, lerr := identify(&store, token, Options{wall = 1000})
	testing.expect(t, !ok && lerr != .None)
	_, err = inspect(f.keys, id, Options{wall = 1000})
	testing.expect(t, err != .None)
	_, found := slurp(database)
	testing.expect(t, !found)
}

@(test)
inventory_is_a_bounded_snapshot_with_a_durable_floor :: proc(t: ^testing.T) {
	pending := fixture(t)
	_, err := issue(pending.keys, INSTANCE, 1, {.Catalog_Read}, 60, pending.out, Options{wall = 1000, fault = .Entropy})
	testing.expect_value(t, err, Error.Unavailable)
	count, lerr := list(pending.keys, nil, Options{wall = 1000})
	testing.expect(t, count == 0 && lerr == .None)
	pending_id, perr := issue(pending.keys, INSTANCE, 1, {.Catalog_Read}, 60, pending.out, Options{wall = 1000, fault = .Commit_Activate})
	testing.expect_value(t, perr, Error.Uncertain)
	pending_row: [1]Entry
	for wall in ([]u64{1059, 1060, 1001}) {
		count, lerr = list(pending.keys, pending_row[:], Options{wall = wall})
		testing.expect(t, count == 1 && lerr == .None && pending_row[0].id == pending_id)
		testing.expect_value(t, pending_row[0].info.state, .Pending if wall == 1059 else .Expired)
	}

	f := fixture(t)
	issued := Options{wall = 1000}
	old := issued_id(t, f, {.Catalog_Read, .Catalog_Source, .Catalog_Author, .Catalog_Delete})
	active, aerr := issue(f.keys, INSTANCE, 2, {.Catalog_Read}, 60, fmt.tprintf("%s/active", f.out_dir), issued)
	future, ferr := issue(f.keys, INSTANCE, max(u64), {.Session_Status}, 60, fmt.tprintf("%s/future", f.out_dir), issued)
	testing.expect(t, aerr == .None && ferr == .None)
	store: Store
	testing.expect_value(t, mount(&store, f.keys, INSTANCE, 2, .Catalog, {.Catalog_Read}, issued), Error.None)
	testing.expect_value(t, revoke(f.keys, old, issued), Error.None)

	entries: [3]Entry
	count, err = list(f.keys, nil, issued)
	testing.expect(t, count == 0 && err == .Unavailable)
	count, err = list(f.keys, entries[:2], issued)
	testing.expect(t, count == 0 && err == .Unavailable && entries == {})
	count, err = list(f.keys, entries[:], Options{wall = 1060, fault = .Commit_List})
	testing.expect(t, count == 0 && err == .Uncertain && entries == {})

	for wall in ([]u64{1059, 1060, 1061, 1001, max(u64)}) {
		count, err = list(f.keys, entries[:], Options{wall = wall})
		if !testing.expect(t, count == 3 && err == .None) {return}
		seen_old, seen_active, seen_future := false, false, false
		for row in entries {
			info, ierr := inspect(f.keys, row.id, Options{wall = wall})
			testing.expect(t, ierr == .None && row.info == info)
			testing.expect(t, info.instance == INSTANCE && info.issued == 1000 && info.expires == 1060)
			switch row.id {
			case old:
				seen_old = true
				testing.expect(t, info.state == .Revoked && info.generation == 1)
			case active:
				seen_active = true
				testing.expect(t, info.generation == 2 && info.state == (.Active if wall == 1059 else .Expired))
			case future:
				seen_future = true
				testing.expect(t, info.generation == max(u64) && info.state == (.Active if wall == 1059 else .Expired))
			}
		}
		testing.expect(t, seen_old && seen_active && seen_future)
	}
	s: Session
	defer close_session(&s)
	if !testing.expect(t, open_session(&s, f.keys, nil, nil) == .None) {return}
	if !testing.expect(t, begin(&s) == .None) {return}
	testing.expect(t, s.ledger.floor == 1061 && s.ledger.highest == 2 && s.ledger.host == .Catalog)
}
