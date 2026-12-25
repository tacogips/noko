#+test
#+build darwin
package devicelocal

import wd ".."
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

// The gate supplies one private directory per run.
@(private = "file")
TEST_ROOT :: #config(WEBDEVICE_TEST_ROOT, "")
@(private = "file")
ORIGIN :: "http://127.0.0.1:40001"

@(private = "file")
fresh_root :: proc(t: ^testing.T, name: string) -> (string, bool) {
	if !testing.expect(t, TEST_ROOT != "", "WEBDEVICE_TEST_ROOT is required") {return "", false}
	root := fmt.tprintf("%s/%s", TEST_ROOT, name)
	path := strings.clone_to_cstring(root, context.temp_allocator)
	made := posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK
	return root, testing.expect(t, made, "a fresh private root is required")
}

@(private = "file")
opened :: proc(t: ^testing.T, root: string, policy := wd.DEFAULT_POLICY) -> (^Store, bool) {
	s, err := open(root, ORIGIN, policy)
	return s, testing.expect_value(t, err, wd.Error.None)
}

@(test)
exchange_is_durable_and_single_use :: proc(t: ^testing.T) {
	root := fresh_root(t, "exchange") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	started, err := start(s, 100)
	testing.expect_value(t, err, wd.Error.None)
	id, secret := string(started.id[:]), string(started.secret[:])
	testing.expect(t, wd.valid_token(id) && wd.valid_token(secret) && id != secret)
	for c in started.code {testing.expect(t, c < 'a' || c > 'z')}
	close(s)

	// The pending record survives a reopen and the approval comes from a
	// second handle, as the seam does.
	s, ok = opened(t, root)
	if !ok {return}
	defer close(s)
	pending, poll_err := poll(s, id, secret, 101)
	testing.expect(t, poll_err == .None && pending.state == .Pending && pending.user_len == 0)
	code, info_err := info(s, id, 101)
	testing.expect(t, info_err == .None && code == started.code)
	seam, seam_err := attach(root)
	testing.expect_value(t, seam_err, wd.Error.None)
	testing.expect_value(t, approve_device(seam, id, "kim", 102), wd.Error.None)
	close(seam)
	granted, granted_err := poll(s, id, secret, 103)
	testing.expect_value(t, granted_err, wd.Error.None)
	testing.expect(t, granted.state == .Authorized && polled_user(&granted) == "kim")
	testing.expect(t, wd.valid_token(string(granted.token[:])))
	_, again := poll(s, id, secret, 103)
	testing.expect_value(t, again, wd.Error.Expired)

	data, read_err := os.read_entire_file(fmt.tprintf("%s/%s", root, DATABASE_NAME), context.temp_allocator)
	testing.expect(t, read_err == nil && len(data) > 0)
	testing.expect(t, strings.contains(string(data), id))
	testing.expect(t, !strings.contains(string(data), secret))
	testing.expect(t, !strings.contains(string(data), string(granted.token[:])))
}

@(test)
wrong_secret_cancel_and_revocation_fail_closed :: proc(t: ^testing.T) {
	root := fresh_root(t, "refusals") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	defer close(s)
	first, _ := start(s, 0)
	second, _ := start(s, 0)
	id, secret := string(first.id[:]), string(first.secret[:])
	_, wrong_err := poll(s, id, string(second.secret[:]), 1)
	testing.expect_value(t, wrong_err, wd.Error.Expired)
	testing.expect_value(t, cancel(s, id, string(second.secret[:]), 1), wd.Error.Expired)
	testing.expect_value(t, cancel(s, id, secret, 1), wd.Error.None)
	_, after := poll(s, id, secret, 1)
	testing.expect_value(t, after, wd.Error.Expired)
	_, hidden := info(s, id, 1)
	testing.expect_value(t, hidden, wd.Error.Expired)

	other, other_secret := string(second.id[:]), string(second.secret[:])
	testing.expect_value(t, approve_device(s, other, "lee", 2), wd.Error.None)
	testing.expect_value(t, revoke_device(s, other, 2), wd.Error.None)
	_, revoked := poll(s, other, other_secret, 2)
	testing.expect_value(t, revoked, wd.Error.Unauthorized)
	_, gone := poll(s, other, other_secret, 2)
	testing.expect_value(t, gone, wd.Error.Expired)
}

@(test)
expiry_rollback_and_origin_are_enforced :: proc(t: ^testing.T) {
	root := fresh_root(t, "clock") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	started, _ := start(s, 1000)
	id, secret := string(started.id[:]), string(started.secret[:])
	_, live_err := info(s, id, 1299)
	testing.expect_value(t, live_err, wd.Error.None)
	_, edge := info(s, id, 1300)
	testing.expect_value(t, edge, wd.Error.Expired)
	testing.expect_value(t, cancel(s, id, secret, 1300), wd.Error.Expired)
	testing.expect_value(t, cancel(s, id, secret, 1299), wd.Error.Store_Unavailable)
	close(s)

	_, other_origin := open(root, "http://127.0.0.1:40002")
	testing.expect_value(t, other_origin, wd.Error.Store_Unavailable)
	s, ok = opened(t, root)
	if !ok {return}
	defer close(s)
	_, behind := start(s, 1299)
	testing.expect_value(t, behind, wd.Error.Store_Unavailable)
	_, resumed := start(s, 1300)
	testing.expect_value(t, resumed, wd.Error.None)
}

@(test)
capacity_and_rate_are_durable :: proc(t: ^testing.T) {
	root := fresh_root(t, "rate") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	for _ in 0 ..< 60 {
		_, err := start(s, 0)
		testing.expect_value(t, err, wd.Error.None)
	}
	close(s)
	s, ok = opened(t, root)
	if !ok {return}
	_, rated := start(s, 59)
	testing.expect_value(t, rated, wd.Error.Capacity)
	// 60 per window fills the 256 capacity during the fifth window.
	for i in 60 ..< 256 {
		_, err := start(s, i64(i / 60) * 60)
		testing.expect_value(t, err, wd.Error.None)
	}
	_, full := start(s, 240)
	testing.expect_value(t, full, wd.Error.Capacity)
	_, drained := start(s, 300)
	testing.expect_value(t, drained, wd.Error.None)
	close(s)
}

@(test)
unsafe_roots_and_missing_stores_are_refused :: proc(t: ^testing.T) {
	root := fresh_root(t, "unsafe") or_else ""
	if root == "" {return}
	_, missing := attach(root)
	testing.expect_value(t, missing, wd.Error.Store_Unavailable)
	_, relative := open("relative/root", ORIGIN)
	testing.expect_value(t, relative, wd.Error.Store_Unavailable)
	path := strings.clone_to_cstring(root, context.temp_allocator)
	testing.expect(t, posix.chmod(path, transmute(posix.mode_t)u16(0o755)) == .OK)
	_, shared := open(root, ORIGIN)
	testing.expect_value(t, shared, wd.Error.Store_Unavailable)
}

// A second process asks for the writer and gives up at once. True when it got
// it. process_exec waits for the child and reaps it.
@(private = "file")
other_process_can_write :: proc(t: ^testing.T, root: string) -> bool {
	database := fmt.tprintf("%s/%s", root, DATABASE_NAME)
	state, out, complaint, err := os.process_exec(
		{command = {"/usr/bin/sqlite3", "-batch", "-init", "/dev/null", database, "BEGIN IMMEDIATE; ROLLBACK;"}},
		context.allocator,
	)
	defer delete(out)
	defer delete(complaint)
	testing.expect(t, err == nil)
	if !state.success {testing.expect(t, strings.contains(string(complaint), "locked"), string(complaint))}
	return state.success
}

@(test)
a_second_preflight_keeps_the_writers_lock :: proc(t: ^testing.T) {
	root := fresh_root(t, "preflight") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	defer close(s)
	testing.expect(t, other_process_can_write(t, root), "the probe cannot write a free database")
	_, begun := begin(s, 1)
	if !testing.expect(t, begun) {return}
	testing.expect(t, !other_process_can_write(t, root))
	// Another open of this process admits the same database while we hold it.
	for create in ([]bool{false, true}) {
		path: [ROOT_MAX + len(DATABASE_NAME) + 2]u8
		admitted, fine := admit_files(root, create, path[:])
		if testing.expect(t, fine) {posix.close(admitted.dir)}
		testing.expect(t, !other_process_can_write(t, root), "a preflight dropped the writer's lock")
	}
	rollback(s)
	testing.expect(t, other_process_can_write(t, root))
}

// The paths of one interposed swap: the other database stands at the admitted
// name only while SQLite opens it.
@(private = "file", thread_local)
swap_own, swap_other, swap_aside: cstring
@(private = "file", thread_local)
swaps, swap_failures: int

@(private = "file")
swap_in :: proc() {
	swaps += 1
	if posix.rename(swap_own, swap_aside) != 0 {swap_failures += 1}
	if posix.rename(swap_other, swap_own) != 0 {swap_failures += 1}
}

@(private = "file")
swap_back :: proc() {
	if posix.rename(swap_own, swap_other) != 0 {swap_failures += 1}
	if posix.rename(swap_aside, swap_own) != 0 {swap_failures += 1}
}

@(test)
a_swapped_database_is_refused_before_any_statement :: proc(t: ^testing.T) {
	own := fresh_root(t, "swap-own") or_else ""
	other := fresh_root(t, "swap-other") or_else ""
	linked := fresh_root(t, "swap-link") or_else ""
	if own == "" || other == "" || linked == "" {return}
	for root in ([]string{own, other}) {
		s, ok := opened(t, root)
		if !ok {return}
		close(s)
	}
	own_path := fmt.tprintf("%s/%s", own, DATABASE_NAME)
	other_path := fmt.tprintf("%s/%s", other, DATABASE_NAME)
	before_own, e1 := os.read_entire_file(own_path, context.temp_allocator)
	before_other, e2 := os.read_entire_file(other_path, context.temp_allocator)
	testing.expect(t, e1 == nil && e2 == nil)

	swap_own = strings.clone_to_cstring(own_path, context.temp_allocator)
	swap_other = strings.clone_to_cstring(other_path, context.temp_allocator)
	swap_aside = strings.clone_to_cstring(fmt.tprintf("%s/aside", own), context.temp_allocator)
	swaps, swap_failures = 0, 0
	before_open, after_open = swap_in, swap_back
	defer before_open, after_open = nil, nil
	s, err := open(own, ORIGIN)
	testing.expect(t, s == nil && err == .Store_Unavailable)
	close(s)
	seam, seam_err := attach(own)
	testing.expect(t, seam == nil && seam_err == .Store_Unavailable)
	close(seam)
	testing.expect_value(t, swaps, 2)
	testing.expect_value(t, swap_failures, 0)
	before_open, after_open = nil, nil

	after_own, e3 := os.read_entire_file(own_path, context.temp_allocator)
	after_other, e4 := os.read_entire_file(other_path, context.temp_allocator)
	testing.expect(t, e3 == nil && e4 == nil)
	testing.expect_value(t, string(after_own), string(before_own))
	testing.expect_value(t, string(after_other), string(before_other))

	// A link at the database name is refused by both entries.
	target := strings.clone_to_cstring(other_path, context.temp_allocator)
	link := strings.clone_to_cstring(fmt.tprintf("%s/%s", linked, DATABASE_NAME), context.temp_allocator)
	testing.expect(t, posix.symlink(target, link) == .OK)
	_, linked_open := open(linked, ORIGIN)
	_, linked_attach := attach(linked)
	testing.expect_value(t, linked_open, wd.Error.Store_Unavailable)
	testing.expect_value(t, linked_attach, wd.Error.Store_Unavailable)

	reopened, fine := opened(t, own)
	if fine {close(reopened)}
}

@(private = "file")
Issued :: struct {
	calls: int,
}

@(private = "file")
count_issue :: proc(data: rawptr, token, device_id, user: string, now: i64) -> wd.Error {
	(^Issued)(data).calls += 1
	return .None
}

@(test)
a_listener_never_sleeps_on_another_writer :: proc(t: ^testing.T) {
	root := fresh_root(t, "contention") or_else ""
	if root == "" {return}
	listener, ok := opened(t, root)
	if !ok {return}
	defer close(listener)
	refuse_contention(listener)
	writer, fine := opened(t, root)
	if !fine {return}
	defer close(writer)
	started, err := start(listener, 100)
	testing.expect_value(t, err, wd.Error.None)
	id, secret := string(started.id[:]), string(started.secret[:])
	testing.expect_value(t, approve_device(writer, id, "kim", 101), wd.Error.None)

	issued: Issued
	issuer := Issuer{issue = count_issue, data = &issued}
	_, begun := begin(writer, 102)
	if !testing.expect(t, begun) {return}
	began := time.tick_now()
	for _ in 0 ..< 5 {
		_, refused := poll(listener, id, secret, 102, issuer)
		testing.expect_value(t, refused, wd.Error.Store_Unavailable)
	}
	// One busy wait is BUSY_TIMEOUT_MS; five refusals must not reach even one.
	testing.expect(t, time.tick_since(began) < BUSY_TIMEOUT_MS * time.Millisecond)
	testing.expect_value(t, issued.calls, 0)
	// The waiting policy is back after a refused writer.
	timeout, read := scalar(listener.db, "PRAGMA busy_timeout")
	testing.expect(t, read && timeout == BUSY_TIMEOUT_MS)
	rollback(writer)

	granted, granted_err := poll(listener, id, secret, 103, issuer)
	testing.expect_value(t, granted_err, wd.Error.None)
	testing.expect_value(t, granted.state, wd.Poll_State.Authorized)
	testing.expect_value(t, issued.calls, 1)
	timeout, read = scalar(listener.db, "PRAGMA busy_timeout")
	testing.expect(t, read && timeout == BUSY_TIMEOUT_MS)
	_, again := poll(listener, id, secret, 103, issuer)
	testing.expect_value(t, again, wd.Error.Expired)
	testing.expect_value(t, issued.calls, 1)
}
