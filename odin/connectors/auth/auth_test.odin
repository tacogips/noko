#+test
#+build darwin
package connector_auth

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import secret "../secret"

@(private = "file")
token :: proc(t: ^testing.T, value: string) -> secret.Secret {
	s, ok := secret.make_secret(value, context.temp_allocator)
	testing.expect(t, ok)
	return s
}

// A private directory with a canonical spelling, removed by the caller.
@(private = "file")
private_root :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "connector-auth-*", context.temp_allocator)
	testing.expect(t, err == nil)
	full, aerr := os.get_absolute_path(dir, context.temp_allocator)
	testing.expect(t, aerr == nil)
	testing.expect(t, os.change_mode(full, os.Permissions{.Read_User, .Write_User, .Execute_User}) == nil)
	return full
}

@(test)
decisions :: proc(t: ^testing.T) {
	v := View{state = .Active, generation = 3, expires_at = 1000, refreshable = true}
	testing.expect_value(t, decide(v, 939, 0, false), Next.Use)
	testing.expect_value(t, decide(v, 940, 0, false), Next.Lock)
	testing.expect_value(t, decide(v, 940, 0, true), Next.Refresh)
	testing.expect_value(t, decide(v, 0, 3, true), Next.Refresh)
	testing.expect_value(t, decide(v, 0, 2, true), Next.Use)
	testing.expect_value(t, decide(v, max(i64), 0, true), Next.Refresh)
	v.expires_at = 0
	testing.expect_value(t, decide(v, max(i64), 0, false), Next.Use)
	v.refreshable = false
	testing.expect_value(t, decide(v, 0, 3, true), Next.Login_Required)
	for row in ([][2]int{{int(State.Absent), int(Next.Absent)}, {int(State.Rejected), int(Next.Login_Required)}, {int(State.Revoked), int(Next.Revoked)}}) {
		testing.expect_value(t, decide({state = State(row[0])}, 0, 0, false), Next(row[1]))
	}
}

@(test)
names :: proc(t: ^testing.T) {
	for good in ([]string{"a", "0", "work", "a_b-c", strings.repeat("a", 64, context.temp_allocator)}) {
		testing.expectf(t, valid_name(good), "%q", good)
	}
	for bad in ([]string{"", "Work", "../x", "a.b", "a/b", "-a", "_a", "a b", strings.repeat("a", 65, context.temp_allocator)}) {
		testing.expectf(t, !valid_name(bad), "%q", bad)
	}
}

@(test)
records_round_trip_and_refuse_damage :: proc(t: ^testing.T) {
	g := Grant{subject = "me@example.test", scopes = "a b", client_id = "cid", access = token(t, "acc"), refresh_key = token(t, "ref"), expires_at = 1766650000}
	buf: [4096]u8
	login := Login{0 = 0xab, 15 = 0x01}
	data, ok := encode(buf[:], "gmail", "work", 7, .Active, login, &g)
	testing.expect(t, ok)
	testing.expect(t, strings.has_prefix(string(data), "noko-credential 2\ngeneration 7\nstate active\nlogin ab000000000000000000000000000001\nservice gmail\n"))
	r, st := decode(data, "gmail", "work", context.temp_allocator)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, r.generation, 7)
	testing.expect_value(t, r.login, login)
	testing.expect_value(t, r.grant.subject, "me@example.test")
	testing.expect_value(t, secret.expose(r.grant.access), "acc")
	testing.expect_value(t, secret.expose(r.grant.refresh_key), "ref")
	testing.expect_value(t, r.grant.client_private, secret.Secret(nil))
	record_destroy(&r, context.temp_allocator)
	text := string(data)
	check :: proc(t: ^testing.T, text: string, service, account: string, want: Status) {
		r, st := decode(transmute([]u8)text, service, account, context.temp_allocator)
		testing.expectf(t, st == want, "%q %v", text, st)
		record_destroy(&r, context.temp_allocator)
	}
	check(t, text, "gmail", "home", .Corrupt)
	check(t, text, "other", "work", .Corrupt)
	for cut in 1 ..< len(text) {check(t, text[:cut], "gmail", "work", .Corrupt)}
	newer, _ := strings.replace(text, "noko-credential 2", "noko-credential 3", 1, context.temp_allocator)
	check(t, newer, "gmail", "work", .Too_New)
	// The first format has no login line and is read with the zero login.
	old, _ := strings.replace(text, "noko-credential 2", "noko-credential 1", 1, context.temp_allocator)
	check(t, old, "gmail", "work", .Corrupt)
	old, _ = strings.replace(old, "login ab000000000000000000000000000001\n", "", 1, context.temp_allocator)
	legacy, lst := decode(transmute([]u8)old, "gmail", "work", context.temp_allocator)
	testing.expect_value(t, lst, Status.Ok)
	testing.expect_value(t, legacy.login, Login{})
	record_destroy(&legacy, context.temp_allocator)
	missing, _ := strings.replace(text, "login ab000000000000000000000000000001\n", "", 1, context.temp_allocator)
	check(t, missing, "gmail", "work", .Corrupt)
	for bad in ([]string{"ab00000000000000000000000000000", "AB000000000000000000000000000001", "gb000000000000000000000000000001"}) {
		broken, _ := strings.replace(text, "ab000000000000000000000000000001", bad, 1, context.temp_allocator)
		check(t, broken, "gmail", "work", .Corrupt)
	}
	// Two records without a login are never known to be the same sign-in.
	testing.expect(t, !same_login({}, {}))
	testing.expect(t, same_login(login, login) && !same_login(login, {}))
	check(t, fmt.tprintf("%sx\n", text), "gmail", "work", .Corrupt)
	swapped, _ := strings.replace(text, "access acc\nrefresh ref\n", "refresh ref\naccess acc\n", 1, context.temp_allocator)
	check(t, swapped, "gmail", "work", .Corrupt)
	spaced, _ := strings.replace(text, "access acc", "access a c", 1, context.temp_allocator)
	check(t, spaced, "gmail", "work", .Corrupt)
	empty, _ := strings.replace(text, "access acc", "access ", 1, context.temp_allocator)
	check(t, empty, "gmail", "work", .Corrupt)
	small: [40]u8
	_, fits := encode(small[:], "gmail", "work", 7, .Active, login, &g)
	testing.expect(t, !fits)
}

@(private = "file")
Refresher :: struct {
	calls:  int,
	result: Refresh_Result,
}

@(private = "file")
refresh_fixture :: proc(ctx: rawptr, g: ^Grant, out: ^Refreshed) -> Refresh_Result {
	r := (^Refresher)(ctx)
	r.calls += 1
	if r.result != .Ok {return r.result}
	out.access, _ = secret.make_secret("next-access")
	out.expires_at = 5000
	return .Ok
}

@(private = "file")
clock :: proc(ctx: rawptr) -> i64 {
	return 1000
}

@(test)
store_lifecycle :: proc(t: ^testing.T) {
	root := private_root(t)
	defer os.remove_all(root)
	path := fmt.tprintf("%s/store", root)
	_, missing := open(path, false)
	testing.expect_value(t, missing, Status.Absent)
	s, ost := open(path, true)
	testing.expect_value(t, ost, Status.Ok)
	defer close(&s)

	g := Grant{subject = "me", access = token(t, "old-access"), refresh_key = token(t, "old-refresh"), expires_at = 10}
	gen, st := put(&s, "gmail", "work", g)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, gen, 1)
	_, conflict := put(&s, "gmail", "work", g, 0)
	testing.expect_value(t, conflict, Status.Conflict)
	gen, st = put(&s, "gmail", "work", g, 1)
	testing.expect_value(t, gen, 2)
	_, st = put(&s, "gmail", "home", g)
	testing.expect_value(t, st, Status.Ok)
	accounts, lst := list(&s, "gmail")
	testing.expect_value(t, lst, Status.Ok)
	testing.expect_value(t, len(accounts), 2)
	testing.expect_value(t, accounts[0], "home")
	accounts_destroy(accounts)
	for bad in ([]string{"Work", "../x", ""}) {
		_, pst := put(&s, "gmail", bad, g)
		testing.expect_value(t, pst, Status.Invalid)
	}

	r := Refresher{}
	a := Acquire{service = "gmail", account = "work", now = clock, refresh = refresh_fixture, ctx = &r}
	lease, ast := acquire(&s, a)
	testing.expect_value(t, ast, Status.Ok)
	testing.expect_value(t, lease.generation, 3)
	testing.expect_value(t, secret.expose(lease.access), "next-access")
	lease_destroy(&lease)
	lease, ast = acquire(&s, a)
	testing.expect_value(t, r.calls, 1)
	lease_destroy(&lease)
	a.rejected = 3
	lease, ast = acquire(&s, a)
	testing.expect_value(t, lease.generation, 4)
	testing.expect_value(t, r.calls, 2)
	lease_destroy(&lease)

	r.result = .Failed
	a.rejected = 4
	_, ast = acquire(&s, a)
	testing.expect_value(t, ast, Status.Refresh_Failed)
	r.result = .Cancelled
	_, ast = acquire(&s, a)
	testing.expect_value(t, ast, Status.Cancelled)
	r.result = .Rejected
	_, ast = acquire(&s, a)
	testing.expect_value(t, ast, Status.Login_Required)
	_, ast = acquire(&s, a)
	testing.expect_value(t, ast, Status.Login_Required)
	testing.expect_value(t, r.calls, 5)

	testing.expect_value(t, revoke(&s, "gmail", "home", proc(ctx: rawptr, g: ^Grant) -> bool {return false}, nil), Status.Remote_Revoke_Failed)
	sum, ist := inspect(&s, "gmail", "home")
	testing.expect_value(t, ist, Status.Ok)
	testing.expect_value(t, sum.state, State.Revoked)
	testing.expect_value(t, sum.generation, 2)
	summary_destroy(&sum)
	a.account = "home"
	_, ast = acquire(&s, a)
	testing.expect_value(t, ast, Status.Revoked)
	data, rerr := os.read_entire_file(fmt.tprintf("%s/gmail/home.cred", path), context.temp_allocator)
	testing.expect(t, rerr == nil)
	testing.expect(t, !strings.contains(string(data), "old-access") && !strings.contains(string(data), "old-refresh"))
	gen, st = put(&s, "gmail", "home", g)
	testing.expect_value(t, gen, 3)

	testing.expect_value(t, delete_account(&s, "gmail", "home"), Status.Ok)
	testing.expect_value(t, delete_account(&s, "gmail", "home"), Status.Absent)
	testing.expect(t, os.exists(fmt.tprintf("%s/gmail/home.lock", path)))
	_, ist = inspect(&s, "gmail", "home")
	testing.expect_value(t, ist, Status.Absent)
	sum, ist = inspect(&s, "gmail", "work")
	testing.expect_value(t, sum.state, State.Rejected)
	summary_destroy(&sum)

	a.account = "other"
	logins_follow_the_sign_in(t, &s, a, &r)
	a.account = "bound"
	admitted_records_only(t, &s, a, &r)
	revoke_only_what_was_seen(t, &s, &r)
	records_without_a_login_match_nothing(t, &s, path)
}

// These run inside store_lifecycle, so that the test count of the gate stays.

@(private = "file")
observed :: proc(t: ^testing.T, s: ^Store, account: string) -> Observed {
	sum, st := inspect(s, "gmail", account, context.temp_allocator)
	testing.expect_value(t, st, Status.Ok)
	return {sum.state, sum.generation, sum.login}
}

@(private = "file")
logins_follow_the_sign_in :: proc(t: ^testing.T, s: ^Store, base: Acquire, r: ^Refresher) {
	g := Grant{access = token(t, "first-access"), refresh_key = token(t, "first-refresh"), expires_at = 10}
	_, st := put(s, "gmail", "other", g, observed = Observed{})
	testing.expect_value(t, st, Status.Ok)
	first := observed(t, s, "other")
	testing.expect(t, first.login != {})

	// A refresh, a rejection and a revoke keep the login.
	a := base
	a.rejected = 0
	r.result = .Ok
	lease, ast := acquire(s, a)
	testing.expect_value(t, ast, Status.Ok)
	testing.expect_value(t, lease.login, first.login)
	testing.expect_value(t, observed(t, s, "other").login, first.login)
	a.rejected = lease.generation
	lease_destroy(&lease)
	r.result = .Rejected
	_, ast = acquire(s, a)
	testing.expect_value(t, ast, Status.Login_Required)
	testing.expect_value(t, observed(t, s, "other").login, first.login)
	testing.expect_value(t, revoke(s, "gmail", "other", nil, nil), Status.Ok)
	testing.expect_value(t, observed(t, s, "other").login, first.login)

	// A logout and a new login reuse generation 1. The login tells them apart.
	testing.expect_value(t, delete_account(s, "gmail", "other"), Status.Ok)
	gen, pst := put(s, "gmail", "other", g)
	testing.expect_value(t, pst, Status.Ok)
	testing.expect_value(t, gen, 1)
	second := observed(t, s, "other")
	testing.expect(t, second.login != first.login && second.login != {})
	_, pst = put(s, "gmail", "other", g, observed = Observed{.Active, 1, first.login})
	testing.expect_value(t, pst, Status.Conflict)
	testing.expect_value(t, observed(t, s, "other"), second)
	_, pst = put(s, "gmail", "other", g, observed = Observed{})
	testing.expect_value(t, pst, Status.Conflict)
	_, pst = put(s, "gmail", "other", g, observed = second)
	testing.expect_value(t, pst, Status.Ok)
	r.result = .Ok
}

@(private = "file")
admitted_records_only :: proc(t: ^testing.T, s: ^Store, base: Acquire, r: ^Refresher) {
	needed := "send"
	allows :: proc(ctx: rawptr, scopes: string) -> bool {
		return strings.contains(scopes, (^string)(ctx)^)
	}
	stale := Grant{scopes = "send", access = token(t, "bound-access"), refresh_key = token(t, "bound-refresh"), expires_at = 10}
	_, st := put(s, "gmail", "bound", stale)
	testing.expect_value(t, st, Status.Ok)
	first := observed(t, s, "bound")
	a := base
	a.rejected = 0
	a.allows, a.allows_ctx = allows, &needed
	r.result = .Ok
	calls := r.calls

	// Another login with the same scopes, before the record is read and while the
	// lock is awaited: nothing is refreshed.
	_, st = put(s, "gmail", "bound", stale)
	testing.expect_value(t, st, Status.Ok)
	a.bound = first.login
	_, ast := acquire(s, a)
	testing.expect_value(t, ast, Status.Conflict)
	a.bound = observed(t, s, "bound").login
	attempt: Attempt
	next, early, bst := attempt_begin(&attempt, s, a)
	lease_destroy(&early)
	testing.expect_value(t, bst, Status.Ok)
	testing.expect_value(t, next, Next.Lock)
	_, st = put(s, "gmail", "bound", stale)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, attempt_lock(&attempt), Status.Ok)
	swapped, fst := attempt_finish(&attempt)
	lease_destroy(&swapped)
	testing.expect_value(t, fst, Status.Conflict)
	attempt_abandon(&attempt)
	a.bound = Login{}
	_, ast = acquire(s, a)
	testing.expect_value(t, ast, Status.Conflict)

	// The scopes of the record that supplies the token decide, again after the lock.
	a.bound = nil
	next, early, bst = attempt_begin(&attempt, s, a)
	lease_destroy(&early)
	testing.expect_value(t, next, Next.Lock)
	narrow := stale
	narrow.scopes = "read"
	_, st = put(s, "gmail", "bound", narrow)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, attempt_lock(&attempt), Status.Ok)
	swapped, fst = attempt_finish(&attempt)
	lease_destroy(&swapped)
	testing.expect_value(t, fst, Status.Conflict)
	attempt_abandon(&attempt)
	_, ast = acquire(s, a)
	testing.expect_value(t, ast, Status.Conflict)
	testing.expect_value(t, r.calls, calls)
	narrow.expires_at = 0
	_, st = put(s, "gmail", "bound", narrow)
	_, ast = acquire(s, a)
	testing.expect_value(t, ast, Status.Conflict)
}

// Two valid records of the first format with one account, state, generation and
// scopes, told apart by their tokens only.
@(private = "file")
records_without_a_login_match_nothing :: proc(t: ^testing.T, s: ^Store, root: string) {
	RECORD_A :: "noko-credential 1\ngeneration 1\nstate active\nservice gmail\naccount legacy\n" +
		"subject \nscopes send\nclient-id cid\nclient-private \nexpires-at 0\naccess legacy-access-a\nrefresh legacy-refresh-a\nend\n"
	path := fmt.tprintf("%s/gmail/legacy.cred", root)
	install :: proc(t: ^testing.T, path, text: string) {
		err := os.write_entire_file(path, text, os.Permissions{.Read_User, .Write_User})
		testing.expect(t, err == nil)
		testing.expect(t, os.change_mode(path, os.Permissions{.Read_User, .Write_User}) == nil)
	}
	b, _ := strings.replace_all(RECORD_A, "-a\n", "-b\n", context.temp_allocator)
	testing.expect(t, b != RECORD_A)

	install(t, path, RECORD_A)
	seen := observed(t, s, "legacy")
	testing.expect_value(t, seen, Observed{state = .Active, generation = 1})
	install(t, path, b)
	testing.expect_value(t, observed(t, s, "legacy"), seen)

	g := Grant{scopes = "send", access = token(t, "consent-access")}
	_, pst := put(s, "gmail", "legacy", g, observed = seen)
	testing.expect_value(t, pst, Status.Conflict)
	calls := 0
	counting :: proc(ctx: rawptr, g: ^Grant) -> bool {
		(^int)(ctx)^ += 1
		return true
	}
	testing.expect_value(t, revoke(s, "gmail", "legacy", counting, &calls, true, seen), Status.Conflict)
	testing.expect_value(t, calls, 0)
	kept, rerr := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, rerr == nil)
	testing.expect_value(t, string(kept), b)

	// Logout and a new sign-in is the way forward, and a caller that names no
	// observation is unchanged.
	testing.expect_value(t, delete_account(s, "gmail", "legacy"), Status.Ok)
	_, pst = put(s, "gmail", "legacy", g, observed = Observed{})
	testing.expect_value(t, pst, Status.Ok)
	install(t, path, RECORD_A)
	_, pst = put(s, "gmail", "legacy", g, 1)
	testing.expect_value(t, pst, Status.Ok)
}

@(private = "file")
revoke_only_what_was_seen :: proc(t: ^testing.T, s: ^Store, r: ^Refresher) {
	counting :: proc(ctx: rawptr, g: ^Grant) -> bool {
		(^int)(ctx)^ += 1
		return true
	}
	calls := 0
	g := Grant{access = token(t, "seen-access"), refresh_key = token(t, "seen-refresh"), expires_at = 10}
	refused :: proc(t: ^testing.T, s: ^Store, want: Observed, calls: ^int, remote: Revoke_Proc, loc := #caller_location) {
		now := observed(t, s, "seen")
		testing.expect_value(t, revoke(s, "gmail", "seen", remote, calls, true, want), Status.Conflict, loc = loc)
		testing.expect_value(t, calls^, 0, loc = loc)
		testing.expect_value(t, observed(t, s, "seen"), now, loc = loc)
	}
	_, st := put(s, "gmail", "seen", g)
	testing.expect_value(t, st, Status.Ok)
	// A rejected sign-in that another login replaced, and an active one.
	r.result = .Rejected
	_, ast := acquire(s, {service = "gmail", account = "seen", now = clock, refresh = refresh_fixture, ctx = r})
	testing.expect_value(t, ast, Status.Login_Required)
	rejected := observed(t, s, "seen")
	_, st = put(s, "gmail", "seen", g)
	refused(t, s, rejected, &calls, nil)
	active := observed(t, s, "seen")
	_, st = put(s, "gmail", "seen", g)
	refused(t, s, active, &calls, counting)
	// The same generation after a logout.
	testing.expect_value(t, delete_account(s, "gmail", "seen"), Status.Ok)
	_, st = put(s, "gmail", "seen", g)
	old := observed(t, s, "seen")
	testing.expect_value(t, delete_account(s, "gmail", "seen"), Status.Ok)
	_, st = put(s, "gmail", "seen", g)
	testing.expect_value(t, observed(t, s, "seen").generation, old.generation)
	refused(t, s, old, &calls, counting)
	// A refresh of the same login moves the generation only: still revoked.
	held := observed(t, s, "seen")
	r.result = .Ok
	lease, lst := acquire(s, {service = "gmail", account = "seen", now = clock, refresh = refresh_fixture, ctx = r})
	testing.expect_value(t, lst, Status.Ok)
	lease_destroy(&lease)
	testing.expect_value(t, revoke(s, "gmail", "seen", counting, &calls, true, held), Status.Ok)
	testing.expect_value(t, calls, 1)
}

@(test)
unsafe_files_are_refused_not_repaired :: proc(t: ^testing.T) {
	root := private_root(t)
	defer os.remove_all(root)
	path := fmt.tprintf("%s/store", root)
	s, _ := open(path, true)
	defer close(&s)
	g := Grant{access = token(t, "a")}
	_, st := put(&s, "gmail", "work", g)
	testing.expect_value(t, st, Status.Ok)
	cred := fmt.ctprintf("%s/gmail/work.cred", path)
	expect :: proc(t: ^testing.T, s: ^Store, g: Grant, want: Status, loc := #caller_location) {
		_, ist := inspect(s, "gmail", "work", context.temp_allocator)
		testing.expect_value(t, ist, want, loc = loc)
		_, pst := put(s, "gmail", "work", g)
		testing.expect_value(t, pst, want, loc = loc)
	}
	testing.expect(t, posix.chmod(cred, {.IRUSR, .IWUSR, .IRGRP, .IROTH}) == .OK)
	expect(t, &s, g, .Unsafe)
	info: posix.stat_t
	testing.expect(t, posix.stat(cred, &info) == .OK)
	testing.expect_value(t, u32(transmute(posix._mode_t)info.st_mode) & 0o777, 0o644)
	testing.expect(t, posix.chmod(cred, {.IRUSR, .IWUSR}) == .OK)
	second := fmt.ctprintf("%s/second", path)
	testing.expect(t, posix.link(cred, second) == .OK)
	expect(t, &s, g, .Unsafe)
	testing.expect(t, posix.unlink(second) == .OK)
	moved := fmt.ctprintf("%s/moved", path)
	testing.expect(t, posix.rename(cred, moved) == 0)
	testing.expect(t, posix.symlink(moved, cred) == .OK)
	expect(t, &s, g, .Unsafe)
	testing.expect(t, posix.unlink(cred) == .OK)
	testing.expect(t, posix.rename(moved, cred) == 0)
	expect_ok, ist := inspect(&s, "gmail", "work", context.temp_allocator)
	testing.expect_value(t, ist, Status.Ok)
	_ = expect_ok
	dir := fmt.ctprintf("%s/gmail", path)
	testing.expect(t, posix.chmod(dir, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP}) == .OK)
	expect(t, &s, g, .Unsafe)
	testing.expect(t, posix.chmod(dir, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
}

// Callers release the record before they look at the status, so a refused one must be empty.
@(test)
refused_record_is_empty :: proc(t: ^testing.T) {
	HEAD :: "noko-credential 1\ngeneration 1\nstate active\nservice gmail\naccount work\n" +
		"subject me@example.test\nscopes read\nclient-id id\nclient-private private\nexpires-at 5\n"
	for tail in ([]string{"access \nrefresh fresh\nend\n", "access token\nrefresh a b\nend\n"}) {
		text := strings.concatenate({HEAD, tail}, context.temp_allocator)
		r, st := decode(transmute([]u8)text, "gmail", "work")
		testing.expect_value(t, st, Status.Corrupt)
		testing.expect_value(t, r, Record{})
		record_destroy(&r)
	}
}
