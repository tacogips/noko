#+test
#+build darwin
package connector_auth

// The last generation a record can hold, and a record file whose close fails.
// Both run inside store_lifecycle, so that the test count of the gate stays.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import secret "../secret"

@(private = "file")
LAST :: u64(9223372036854775807)

@(private = "file")
LOGIN :: Login{0 = 0x5a, 15 = 0x01}

@(private = "file")
Effects :: struct {
	refreshes, remotes, notices: int,
	answer:                      Refresh_Result,
}

@(private = "file")
effect_refresh :: proc(ctx: rawptr, g: ^Grant, out: ^Refreshed) -> Refresh_Result {
	e := (^Effects)(ctx)
	e.refreshes += 1
	if e.answer != .Ok {return e.answer}
	out.access, _ = secret.make_secret("ceiling-next")
	out.expires_at = 5000
	return .Ok
}

@(private = "file")
effect_remote :: proc(ctx: rawptr, g: ^Grant) -> bool {
	(^Effects)(ctx).remotes += 1
	return true
}

@(private = "file")
effect_notice :: proc(ctx: rawptr) {
	(^Effects)(ctx).notices += 1
}

@(private = "file")
wanted :: proc(e: ^Effects, account: string) -> Acquire {
	return {
		service = "gmail",
		account = account,
		now = proc(_: rawptr) -> i64 {return 1000},
		refresh = effect_refresh,
		ctx = e,
	}
}

@(private = "file")
record_path :: proc(root, account: string) -> string {
	return fmt.tprintf("%s/gmail/%s.cred", root, account)
}

@(private = "file")
bytes_of :: proc(t: ^testing.T, root, account: string) -> string {
	data, err := os.read_entire_file(record_path(root, account), context.temp_allocator)
	testing.expect(t, err == nil)
	return string(data)
}

@(private = "file")
write_record :: proc(t: ^testing.T, root, account, text: string) {
	path := record_path(root, account)
	mode := os.Permissions{.Read_User, .Write_User}
	testing.expect(t, os.write_entire_file(path, text, mode) == nil)
	testing.expect(t, os.change_mode(path, mode) == nil)
}

// A record as an earlier writer left it, at any generation. Returns its text.
@(private = "file")
record_at :: proc(t: ^testing.T, root, account: string, generation: u64, state: State, expires_at: i64) -> string {
	g := Grant{subject = "me", scopes = "send", client_id = "cid", expires_at = expires_at}
	ok := true
	if state == .Active {
		access, aok := secret.make_secret("ceiling-access", context.temp_allocator)
		key, kok := secret.make_secret("ceiling-refresh", context.temp_allocator)
		g.access, g.refresh_key, ok = access, key, aok && kok
	}
	buf: [4096]u8
	data, fits := encode(buf[:], "gmail", account, generation, state, LOGIN, &g)
	testing.expect(t, ok && fits)
	text := strings.clone(string(data), context.temp_allocator)
	write_record(t, root, account, text)
	return text
}

// A refused acquisition: the status, nothing handed out, no effect, no change.
@(private = "file")
refused_acquire :: proc(t: ^testing.T, s: ^Store, root: string, a: Acquire, e: ^Effects, before: string, want: Status, loc := #caller_location) {
	lease, sum, st := acquire_with_summary(s, a)
	testing.expect_value(t, st, want, loc = loc)
	testing.expect(t, lease == Lease{} && sum == Summary{}, "something was handed out", loc = loc)
	lease_destroy(&lease)
	summary_destroy(&sum)
	testing.expect(t, e.refreshes == 0 && e.remotes == 0 && e.notices == 0, "an effect", loc = loc)
	testing.expect(t, bytes_of(t, root, a.account) == before, "the record changed", loc = loc)
}

@(private)
the_last_generation_takes_no_write :: proc(t: ^testing.T, s: ^Store, root: string) {
	e := Effects{answer = .Ok}
	a := wanted(&e, "ceiling")

	// Expired, rejected by the caller and forced: each would have to refresh.
	before := record_at(t, root, "ceiling", LAST, .Active, 10)
	refused_acquire(t, s, root, a, &e, before, .Too_Large)
	before = record_at(t, root, "ceiling", LAST, .Active, 0)
	rejected := a
	rejected.rejected = LAST
	refused_acquire(t, s, root, rejected, &e, before, .Too_Large)
	forced := a
	forced.force = true
	refused_acquire(t, s, root, forced, &e, before, .Too_Large)
	// The answer for another sign-in comes first.
	bound := rejected
	bound.bound = Login{0 = 1}
	refused_acquire(t, s, root, bound, &e, before, .Conflict)
	// A fresh token writes nothing and is still supplied.
	lease, st := acquire(s, a)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, lease.generation, LAST)
	lease_destroy(&lease)
	testing.expect_value(t, e.refreshes, 0)
	testing.expect(t, bytes_of(t, root, "ceiling") == before)

	// A record that names no login is the same.
	line := strings.index(before, "\nlogin ")
	if !testing.expect(t, line > 0) {return}
	rest := before[line + 1:]
	legacy := strings.concatenate({"noko-credential 1\n", before[len("noko-credential 2\n"):line + 1], rest[strings.index_byte(rest, '\n') + 1:]}, context.temp_allocator)
	write_record(t, root, "ceiling", legacy)
	refused_acquire(t, s, root, forced, &e, legacy, .Too_Large)

	// Revoking: no remote call, no notice, no write, in every state.
	for state in ([]State{.Active, .Rejected, .Revoked}) {
		before = record_at(t, root, "ceiling", LAST, state, 0)
		testing.expect_value(t, revoke(s, "gmail", "ceiling", effect_remote, &e, false, nil, effect_notice), Status.Too_Large)
		testing.expect_value(t, revoke(s, "gmail", "ceiling", effect_remote, &e, false, Observed{state, 1, Login{0 = 1}}, effect_notice), Status.Conflict)
		testing.expectf(t, e.remotes == 0 && e.notices == 0, "%v", state)
		testing.expectf(t, bytes_of(t, root, "ceiling") == before, "%v", state)
	}

	// One below the end, each state is still written and read back.
	for state in ([]State{.Active, .Rejected, .Revoked}) {
		record_at(t, root, "ceiling", LAST - 1, .Active, 10)
		e = {answer = state == .Rejected ? .Rejected : .Ok}
		if state == .Revoked {
			testing.expect_value(t, revoke(s, "gmail", "ceiling", nil, nil), Status.Ok)
		} else {
			got, gst := acquire(s, a)
			testing.expect_value(t, gst, state == .Active ? Status.Ok : Status.Login_Required)
			testing.expect_value(t, got.generation, state == .Active ? LAST : 0)
			lease_destroy(&got)
		}
		sum, ist := inspect(s, "gmail", "ceiling", context.temp_allocator)
		testing.expect_value(t, ist, Status.Ok)
		testing.expect_value(t, sum.generation, LAST)
		testing.expect_value(t, sum.state, state)
	}
}

// What the replaced close of a record file did, on this test's thread.
@(private = "file", thread_local)
record_closes: int

@(private = "file")
closed_then_failed :: proc "c" (fd: posix.FD) -> posix.result {
	record_closes += 1
	posix.close(fd)
	posix.set_errno(.EIO)
	return .FAIL
}

@(private = "file")
closed_and_counted :: proc "c" (fd: posix.FD) -> posix.result {
	record_closes += 1
	return posix.close(fd)
}

@(private = "file")
expect_no_temporary :: proc(t: ^testing.T, s: ^Store, loc := #caller_location) {
	dir, st := service_dir(s, "gmail", false)
	if !testing.expect_value(t, st, Status.Ok, loc = loc) {return}
	defer posix.close(posix.FD(dir))
	names, est := entries(dir)
	testing.expect_value(t, est, Status.Ok, loc = loc)
	for name in names {testing.expectf(t, !strings.has_suffix(name, ".tmp"), "left %s", name, loc = loc)}
}

@(private)
a_failed_close_publishes_nothing :: proc(t: ^testing.T, s: ^Store, root: string) {
	access, aok := secret.make_secret("closing-access", context.temp_allocator)
	key, kok := secret.make_secret("closing-refresh", context.temp_allocator)
	if !testing.expect(t, aok && kok) {return}
	g := Grant{access = access, refresh_key = key, expires_at = 10}

	record_closes = 0
	record_close = closed_and_counted
	_, st := put(s, "gmail", "closing", g)
	record_close = nil
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, record_closes, 1)
	before := bytes_of(t, root, "closing")

	// Replacing a record, creating the first one and storing a refresh.
	e := Effects{answer = .Ok}
	record_closes = 0
	record_close = closed_then_failed
	_, replaced := put(s, "gmail", "closing", g)
	_, created := put(s, "gmail", "closing_new", g)
	lease, refreshed := acquire(s, wanted(&e, "closing"))
	record_close = nil
	testing.expect_value(t, replaced, Status.IO)
	testing.expect_value(t, created, Status.IO)
	testing.expect_value(t, refreshed, Status.IO)
	testing.expect(t, lease == Lease{})
	lease_destroy(&lease)
	testing.expect_value(t, record_closes, 3)
	testing.expect_value(t, e.refreshes, 1)
	testing.expect(t, bytes_of(t, root, "closing") == before)
	_, ist := inspect(s, "gmail", "closing_new", context.temp_allocator)
	testing.expect_value(t, ist, Status.Absent)
	expect_no_temporary(t, s)
}
