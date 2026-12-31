#+test
#+build darwin
package connector_auth

import "core:fmt"
import "core:mem"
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

// The steps that give a test its private store, so that each can be made to fail.
@(private = "file")
Setup_Ops :: struct {
	ctx:      rawptr,
	create:   proc(ctx: rawptr) -> (string, bool),
	resolve:  proc(ctx: rawptr, made: string) -> (string, bool),
	same:     proc(ctx: rawptr, made, root: string) -> bool,
	restrict: proc(ctx: rawptr, root: string) -> bool,
	join:     proc(ctx: rawptr, root: string) -> (string, bool),
	open:     proc(ctx: rawptr, path: string, create: bool) -> (Store, Status),
	close:    proc(ctx: rawptr, store: ^Store),
	remove:   proc(ctx: rawptr, root: string),
}

// root is set only once it is known to name the directory that was made here:
// nothing else is ever changed or removed.
@(private = "file")
Fixture :: struct {
	store:      Store,
	root, path: string, // temporary memory
}

// Stops at the first step that fails. fixture_end releases what was acquired.
@(private = "file")
fixture_begin :: proc(f: ^Fixture, ops: Setup_Ops) -> bool {
	f^ = {store = {dir = -1}}
	made, ok := ops.create(ops.ctx)
	if !ok || made == "" {return false}
	root, resolved := ops.resolve(ops.ctx, made)
	if !resolved || root == "" || !ops.same(ops.ctx, made, root) {return false}
	f.root = root
	if !ops.restrict(ops.ctx, root) {return false}
	path, joined := ops.join(ops.ctx, root)
	if !joined || len(path) != len(root) + len("/store") || !strings.has_prefix(path, root) ||
	   !strings.has_suffix(path, "/store") {
		return false
	}
	f.path = path
	// A store that is not asked to be created is not there yet.
	probe, missing := ops.open(ops.ctx, path, false)
	if probe.open {ops.close(ops.ctx, &probe)}
	if missing != .Absent {return false}
	store, st := ops.open(ops.ctx, path, true)
	if store.open {f.store = store}
	return st == .Ok && store.open
}

@(private = "file")
fixture_end :: proc(f: ^Fixture, ops: Setup_Ops) {
	if f.store.open {ops.close(ops.ctx, &f.store)}
	if f.root != "" {ops.remove(ops.ctx, f.root)}
	f^ = {}
}

@(private = "file")
REAL_OPS :: Setup_Ops {
	create = proc(_: rawptr) -> (string, bool) {
		made, err := os.make_directory_temp("", "connector-auth-*", context.temp_allocator)
		return made, err == nil
	},
	resolve = proc(_: rawptr, made: string) -> (string, bool) {
		root, err := os.get_absolute_path(made, context.temp_allocator)
		return root, err == nil
	},
	same = proc(_: rawptr, made, root: string) -> bool {
		a, aerr := os.stat(made, context.temp_allocator)
		b, berr := os.stat(root, context.temp_allocator)
		return aerr == nil && berr == nil && os.same_file(a, b)
	},
	restrict = proc(_: rawptr, root: string) -> bool {
		return os.change_mode(root, os.Permissions{.Read_User, .Write_User, .Execute_User}) == nil
	},
	join = proc(_: rawptr, root: string) -> (string, bool) {
		path, err := strings.concatenate({root, "/store"}, context.temp_allocator)
		return path, err == nil
	},
	open = proc(_: rawptr, path: string, create: bool) -> (Store, Status) {return open(path, create)},
	close = proc(_: rawptr, store: ^Store) {close(store)},
	remove = proc(_: rawptr, root: string) {os.remove_all(root)},
}

@(private = "file")
Fault :: enum {
	None, Create, Create_Empty, Resolve, Resolve_Empty, Another_Directory, Restrict, Join, Wrong_Child,
	Probe_Opens, Probe_Fails, Open, Closed_Handle, Open_Fails_With_Handle,
}

// Records the steps and fails one. No file is touched.
@(private = "file")
Faulty :: struct {
	fault: Fault,
	calls: strings.Builder,
}

@(private = "file")
step :: proc(ctx: rawptr, name: string) -> Fault {
	f := (^Faulty)(ctx)
	strings.write_string(&f.calls, name)
	strings.write_byte(&f.calls, ' ')
	return f.fault
}

@(private = "file")
a_fixture_stops_at_its_first_failure :: proc(t: ^testing.T) {
	ops := Setup_Ops {
		create = proc(ctx: rawptr) -> (string, bool) {
			fault := step(ctx, "create")
			return fault == .Create_Empty ? "" : "made", fault != .Create
		},
		resolve = proc(ctx: rawptr, made: string) -> (string, bool) {
			fault := step(ctx, "resolve")
			return fault == .Resolve_Empty ? "" : "/root", fault != .Resolve
		},
		same = proc(ctx: rawptr, made, root: string) -> bool {return step(ctx, "same") != .Another_Directory},
		restrict = proc(ctx: rawptr, root: string) -> bool {return step(ctx, "restrict") != .Restrict},
		join = proc(ctx: rawptr, root: string) -> (string, bool) {
			fault := step(ctx, "join")
			return fault == .Wrong_Child ? "/store" : "/root/store", fault != .Join
		},
		open = proc(ctx: rawptr, path: string, create: bool) -> (Store, Status) {
			fault := step(ctx, create ? "open" : "probe")
			if !create {
				if fault == .Probe_Opens {return {dir = -1, open = true}, .Ok}
				return {dir = -1}, fault == .Probe_Fails ? .IO : .Absent
			}
			#partial switch fault {
			case .Open:                   return {dir = -1}, .IO
			case .Closed_Handle:          return {dir = -1}, .Ok
			case .Open_Fails_With_Handle: return {dir = -1, open = true}, .IO
			}
			return {dir = -1, open = true}, .Ok
		},
		close = proc(ctx: rawptr, store: ^Store) {
			step(ctx, "close")
			store.open = false
		},
		remove = proc(ctx: rawptr, root: string) {step(ctx, "remove")},
	}
	begun :: "create resolve same restrict join probe "
	want := [Fault]string {
		.None                   = begun + "open close remove ",
		.Create                 = "create ",
		.Create_Empty           = "create ",
		.Resolve                = "create resolve ",
		.Resolve_Empty          = "create resolve ",
		.Another_Directory      = "create resolve same ",
		.Restrict               = "create resolve same restrict remove ",
		.Join                   = "create resolve same restrict join remove ",
		.Wrong_Child            = "create resolve same restrict join remove ",
		.Probe_Opens            = begun + "close remove ",
		.Probe_Fails            = begun + "remove ",
		.Open                   = begun + "open remove ",
		.Closed_Handle          = begun + "open remove ",
		.Open_Fails_With_Handle = begun + "open close remove ",
	}
	for fault in Fault {
		faulty := Faulty{fault = fault, calls = strings.builder_make(context.temp_allocator)}
		ops.ctx = &faulty
		fixture: Fixture
		testing.expect_value(t, fixture_begin(&fixture, ops), fault == .None)
		fixture_end(&fixture, ops)
		testing.expectf(t, strings.to_string(faulty.calls) == want[fault], "%v: %s", fault, strings.to_string(faulty.calls))
	}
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
	bound_codec_roundtrip(t)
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
	a_fixture_stops_at_its_first_failure(t)
	fixture: Fixture
	ready := fixture_begin(&fixture, REAL_OPS)
	defer fixture_end(&fixture, REAL_OPS)
	if !testing.expect(t, ready) {return}
	path := fixture.path
	s := &fixture.store
	bound_store_journeys(t, s, path)

	g := Grant{subject = "me", access = token(t, "old-access"), refresh_key = token(t, "old-refresh"), expires_at = 10}
	gen, st := put(s, "gmail", "work", g)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, gen, 1)
	_, conflict := put(s, "gmail", "work", g, 0)
	testing.expect_value(t, conflict, Status.Conflict)
	gen, st = put(s, "gmail", "work", g, 1)
	testing.expect_value(t, gen, 2)
	_, st = put(s, "gmail", "home", g)
	testing.expect_value(t, st, Status.Ok)
	accounts, lst := list(s, "gmail")
	testing.expect_value(t, lst, Status.Ok)
	if testing.expect_value(t, len(accounts), 2) {testing.expect_value(t, accounts[0], "home")}
	accounts_destroy(accounts)
	failed_scans_change_nothing(t, s, path, g)
	for bad in ([]string{"Work", "../x", ""}) {
		_, pst := put(s, "gmail", bad, g)
		testing.expect_value(t, pst, Status.Invalid)
	}

	r := Refresher{}
	a := Acquire{service = "gmail", account = "work", now = clock, refresh = refresh_fixture, ctx = &r}
	lease, ast := acquire(s, a)
	testing.expect_value(t, ast, Status.Ok)
	testing.expect_value(t, lease.generation, 3)
	testing.expect_value(t, secret.expose(lease.access), "next-access")
	lease_destroy(&lease)
	lease, ast = acquire(s, a)
	testing.expect_value(t, r.calls, 1)
	lease_destroy(&lease)
	a.rejected = 3
	lease, ast = acquire(s, a)
	testing.expect_value(t, lease.generation, 4)
	testing.expect_value(t, r.calls, 2)
	lease_destroy(&lease)

	r.result = .Failed
	a.rejected = 4
	_, ast = acquire(s, a)
	testing.expect_value(t, ast, Status.Refresh_Failed)
	r.result = .Cancelled
	_, ast = acquire(s, a)
	testing.expect_value(t, ast, Status.Cancelled)
	r.result = .Rejected
	_, ast = acquire(s, a)
	testing.expect_value(t, ast, Status.Login_Required)
	_, ast = acquire(s, a)
	testing.expect_value(t, ast, Status.Login_Required)
	testing.expect_value(t, r.calls, 5)

	testing.expect_value(t, revoke(s, "gmail", "home", proc(ctx: rawptr, g: ^Grant) -> bool {return false}, nil), Status.Remote_Revoke_Failed)
	sum, ist := inspect(s, "gmail", "home")
	testing.expect_value(t, ist, Status.Ok)
	testing.expect_value(t, sum.state, State.Revoked)
	testing.expect_value(t, sum.generation, 2)
	summary_destroy(&sum)
	a.account = "home"
	_, ast = acquire(s, a)
	testing.expect_value(t, ast, Status.Revoked)
	data, rerr := os.read_entire_file(fmt.tprintf("%s/gmail/home.cred", path), context.temp_allocator)
	testing.expect(t, rerr == nil)
	testing.expect(t, !strings.contains(string(data), "old-access") && !strings.contains(string(data), "old-refresh"))
	gen, st = put(s, "gmail", "home", g)
	testing.expect_value(t, gen, 3)

	testing.expect_value(t, delete_account(s, "gmail", "home"), Status.Ok)
	testing.expect_value(t, delete_account(s, "gmail", "home"), Status.Absent)
	testing.expect(t, os.exists(fmt.tprintf("%s/gmail/home.lock", path)))
	_, ist = inspect(s, "gmail", "home")
	testing.expect_value(t, ist, Status.Absent)
	sum, ist = inspect(s, "gmail", "work")
	testing.expect_value(t, sum.state, State.Rejected)
	summary_destroy(&sum)

	a.account = "other"
	logins_follow_the_sign_in(t, s, a, &r)
	a.account = "bound"
	admitted_records_only(t, s, a, &r)
	revoke_only_what_was_seen(t, s, &r)
	records_without_a_login_match_nothing(t, s, path)
	a.account = "pair"
	acquired_pairs_are_whole(t, s, a, &r)
	forced_refresh_is_for_the_record_first_read(t, s, path)
	the_last_generation_takes_no_write(t, s, path)
	a_failed_close_publishes_nothing(t, s, path)
}

// These run inside store_lifecycle, so that the test count of the gate stays.

// What the replaced directory calls of one scan did.
@(private = "file", thread_local)
scan_names, scan_closes: int

// Gives one name and then fails.
@(private = "file")
read_one_then_fail :: proc "c" (stream: posix.DIR) -> ^posix.dirent {
	if scan_names == 1 {
		posix.set_errno(.EIO)
		return nil
	}
	entry := posix.readdir(stream)
	if entry != nil {
		name := string(cstring(&entry.d_name[0]))
		if name != "." && name != ".." {scan_names += 1}
	}
	return entry
}

// Leaves an error behind after every name; the clean end must not be read as one.
@(private = "file")
read_leaving_errno :: proc "c" (stream: posix.DIR) -> ^posix.dirent {
	entry := posix.readdir(stream)
	if entry != nil {posix.set_errno(.EIO)}
	return entry
}

@(private = "file")
close_then_fail :: proc "c" (stream: posix.DIR) -> posix.result {
	scan_closes += 1
	posix.closedir(stream)
	posix.set_errno(.EIO)
	return .FAIL
}

@(private = "file")
close_counted :: proc "c" (stream: posix.DIR) -> posix.result {
	scan_closes += 1
	return posix.closedir(stream)
}

@(private = "file")
failed_scans_change_nothing :: proc(t: ^testing.T, s: ^Store, root: string, g: Grant) {
	// What a dead writer left: a sweep after a whole scan removes it.
	left := fmt.tprintf("%s/gmail/.work.0000000000000000.tmp", root)
	testing.expect(t, os.write_entire_file(left, "left") == nil)
	record := fmt.tprintf("%s/gmail/work.cred", root)
	before, rerr := os.read_entire_file(record, context.temp_allocator)
	testing.expect(t, rerr == nil)

	for calls in ([]Dir_Calls{{read_one_then_fail, close_counted}, {nil, close_then_fail}}) {
		dir_calls = calls
		scan_names, scan_closes = 0, 0
		accounts, lst := list(s, "gmail")
		testing.expect_value(t, lst, Status.IO)
		testing.expect(t, accounts == nil)
		testing.expect_value(t, scan_closes, 1)
		scan_names = 0
		_, pst := put(s, "gmail", "work", g)
		testing.expect_value(t, pst, Status.IO)
		scan_names = 0
		testing.expect_value(t, delete_account(s, "gmail", "work"), Status.IO)
		testing.expect_value(t, scan_closes, 3)
		dir_calls = {}
		testing.expect(t, os.exists(left))
		after, aerr := os.read_entire_file(record, context.temp_allocator)
		testing.expect(t, aerr == nil && string(after) == string(before))
	}

	dir_calls = {read_leaving_errno, nil}
	accounts, lst := list(s, "gmail")
	dir_calls = {}
	testing.expect_value(t, lst, Status.Ok)
	testing.expect_value(t, len(accounts), 2)
	accounts_destroy(accounts)
	testing.expect(t, os.remove(left) == nil)
}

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

// Replaces the account by another sign-in, again at generation 1.
@(private = "file")
replace_pair :: proc(t: ^testing.T, s: ^Store, subject, scopes, access: string, expires_at: i64) {
	st := delete_account(s, "gmail", "pair")
	testing.expect(t, st == .Ok || st == .Absent)
	g := Grant{subject = subject, scopes = scopes, access = token(t, access), refresh_key = token(t, "pair-refresh"), expires_at = expires_at}
	generation, pst := put(s, "gmail", "pair", g)
	testing.expect_value(t, pst, Status.Ok)
	testing.expect_value(t, generation, 1)
}

// The lease and the description are of one record.
@(private = "file")
expect_pair :: proc(t: ^testing.T, lease: Lease, sum: Summary, subject, scopes, access: string, generation: u64, expires_at: i64, loc := #caller_location) {
	testing.expect_value(t, secret.expose(lease.access), access, loc = loc)
	testing.expect_value(t, sum.subject, subject, loc = loc)
	testing.expect_value(t, sum.scopes, scopes, loc = loc)
	testing.expect_value(t, sum.state, State.Active, loc = loc)
	testing.expect_value(t, sum.generation, generation, loc = loc)
	testing.expect_value(t, lease.generation, generation, loc = loc)
	testing.expect_value(t, sum.expires_at, expires_at, loc = loc)
	testing.expect_value(t, lease.expires_at, expires_at, loc = loc)
	testing.expect(t, sum.login != {} && sum.login == lease.login, "login", loc = loc)
}

@(private = "file")
expect_nothing :: proc(t: ^testing.T, lease: Lease, sum: Summary, loc := #caller_location) {
	testing.expect(t, lease == Lease{}, "a lease of a failure", loc = loc)
	testing.expect(t, sum == Summary{}, "a summary of a failure", loc = loc)
}

// Refuses one allocation and passes every other one on.
@(private)
Refused_At :: struct {
	backing:  mem.Allocator,
	at, seen: int,
	hit:      bool,
}

@(private)
refused_at :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refused_At)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			r.seen += 1
			if r.seen - 1 == r.at {
				r.hit = true
				return nil, .Out_Of_Memory
			}
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// acquire_with_summary never joins the token of one record to the description of
// another, whichever side of the read the account is replaced on.
@(private = "file")
acquired_pairs_are_whole :: proc(t: ^testing.T, s: ^Store, base: Acquire, r: ^Refresher) {
	a := base
	a.rejected, a.bound, a.allows = 0, nil, nil
	r.result = .Ok
	calls := r.calls

	// Replaced after the read: the pair stays the one that was read.
	replace_pair(t, s, "first", "read write", "first-access", 0)
	lease, sum, st := acquire_with_summary(s, a)
	testing.expect_value(t, st, Status.Ok)
	first := sum.login
	replace_pair(t, s, "second", "read", "second-access", 0)
	expect_pair(t, lease, sum, "first", "read write", "first-access", 1, 0)
	lease_destroy(&lease)
	summary_destroy(&sum)
	lease, sum, st = acquire_with_summary(s, a)
	testing.expect_value(t, st, Status.Ok)
	expect_pair(t, lease, sum, "second", "read", "second-access", 1, 0)
	testing.expect(t, sum.login != first)
	lease_destroy(&lease)
	summary_destroy(&sum)
	// The login that was bound before is refused.
	a.bound = first
	lease, sum, st = acquire_with_summary(s, a)
	testing.expect_value(t, st, Status.Conflict)
	expect_nothing(t, lease, sum)
	a.bound = nil

	// Replaced between the first read and the locked one: by a fresh record,
	// which is used, and by an expired one, which is refreshed.
	for expires_at in ([]i64{0, 10}) {
		replace_pair(t, s, "before", "read write", "before-access", 10)
		attempt: Attempt
		described: Summary
		next, early, bst := attempt_begin(&attempt, s, a, &described)
		testing.expect_value(t, bst, Status.Ok)
		testing.expect_value(t, next, Next.Lock)
		expect_nothing(t, early, described)
		replace_pair(t, s, "after", "send", "after-access", expires_at)
		testing.expect_value(t, attempt_lock(&attempt), Status.Ok)
		got, fst := attempt_finish(&attempt)
		testing.expect_value(t, fst, Status.Ok)
		if expires_at == 0 {
			expect_pair(t, got, described, "after", "send", "after-access", 1, 0)
		} else {
			expect_pair(t, got, described, "after", "send", "next-access", 2, 5000)
		}
		lease_destroy(&got)
		summary_destroy(&described)
		attempt_abandon(&attempt)
	}
	testing.expect_value(t, r.calls, calls + 1)

	// A rejected generation is refreshed once and described as refreshed.
	replace_pair(t, s, "rejected", "read", "rejected-access", 0)
	a.rejected = 1
	lease, sum, st = acquire_with_summary(s, a)
	testing.expect_value(t, st, Status.Ok)
	expect_pair(t, lease, sum, "rejected", "read", "next-access", 2, 5000)
	lease_destroy(&lease)
	summary_destroy(&sum)
	testing.expect_value(t, r.calls, calls + 2)
	a.rejected = 0

	// Cancelled while waiting for the lock and by the refresh itself.
	for waiting in ([]bool{true, false}) {
		replace_pair(t, s, "cancel", "read", "cancel-access", 10)
		c := a
		if waiting {
			c.cancelled = proc(_: rawptr) -> bool {return true}
		} else {
			r.result = .Cancelled
		}
		lease, sum, st = acquire_with_summary(s, c)
		testing.expect_value(t, st, Status.Cancelled)
		expect_nothing(t, lease, sum)
		r.result = .Ok
	}

	// Every allocation of an immediate use and of a refresh refused in turn.
	for expires_at in ([]i64{0, 10}) {
		done := false
		for at in 0 ..< 64 {
			replace_pair(t, s, "memory", "read", "memory-access", expires_at)
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			refusal := Refused_At{backing = mem.tracking_allocator(&track), at = at}
			{
				context.allocator = mem.Allocator{refused_at, &refusal}
				lease, sum, st = acquire_with_summary(s, a)
				if refusal.hit {
					testing.expectf(t, st != .Ok, "allocation %d refused and Ok", at)
					expect_nothing(t, lease, sum)
				} else {
					testing.expect_value(t, st, Status.Ok)
				}
				lease_destroy(&lease)
				summary_destroy(&sum)
			}
			testing.expectf(t, len(track.allocation_map) == 0, "allocation %d refused leaks", at)
			testing.expect_value(t, len(track.bad_free_array), 0)
			if !refusal.hit {
				done = true
				break
			}
		}
		testing.expect(t, done, "the refusals never ended")
	}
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
	fixture: Fixture
	ready := fixture_begin(&fixture, REAL_OPS)
	defer fixture_end(&fixture, REAL_OPS)
	if !testing.expect(t, ready) {return}
	path := fixture.path
	s := &fixture.store
	g := Grant{access = token(t, "a")}
	_, st := put(s, "gmail", "work", g)
	testing.expect_value(t, st, Status.Ok)
	cred := fmt.ctprintf("%s/gmail/work.cred", path)
	expect :: proc(t: ^testing.T, s: ^Store, g: Grant, want: Status, loc := #caller_location) {
		_, ist := inspect(s, "gmail", "work", context.temp_allocator)
		testing.expect_value(t, ist, want, loc = loc)
		_, pst := put(s, "gmail", "work", g)
		testing.expect_value(t, pst, want, loc = loc)
	}
	testing.expect(t, posix.chmod(cred, {.IRUSR, .IWUSR, .IRGRP, .IROTH}) == .OK)
	expect(t, s, g, .Unsafe)
	info: posix.stat_t
	testing.expect(t, posix.stat(cred, &info) == .OK)
	testing.expect_value(t, u32(transmute(posix._mode_t)info.st_mode) & 0o777, 0o644)
	testing.expect(t, posix.chmod(cred, {.IRUSR, .IWUSR}) == .OK)
	second := fmt.ctprintf("%s/second", path)
	testing.expect(t, posix.link(cred, second) == .OK)
	expect(t, s, g, .Unsafe)
	testing.expect(t, posix.unlink(second) == .OK)
	moved := fmt.ctprintf("%s/moved", path)
	testing.expect(t, posix.rename(cred, moved) == 0)
	testing.expect(t, posix.symlink(moved, cred) == .OK)
	expect(t, s, g, .Unsafe)
	testing.expect(t, posix.unlink(cred) == .OK)
	testing.expect(t, posix.rename(moved, cred) == 0)
	expect_ok, ist := inspect(s, "gmail", "work", context.temp_allocator)
	testing.expect_value(t, ist, Status.Ok)
	_ = expect_ok
	dir := fmt.ctprintf("%s/gmail", path)
	testing.expect(t, posix.chmod(dir, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP}) == .OK)
	expect(t, s, g, .Unsafe)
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
