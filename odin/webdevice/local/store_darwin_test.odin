#+test
#+build darwin
package devicelocal

import wd ".."
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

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
