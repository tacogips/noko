#+test
package webdevice

import "core:testing"

@(private = "file")
ID :: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
@(private = "file")
SECRET :: "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
@(private = "file")
WRONG :: "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC"
@(private = "file")
CODE :: "ABCD1234"

// A distinct well formed token for each index.
@(private = "file")
numbered :: proc(out: ^[TOKEN_LEN]u8, n: int) -> string {
	for &b in out {b = 'A'}
	out[0] = u8('a' + n % 26)
	out[1] = u8('a' + n / 26 % 26)
	return string(out[:])
}

@(private = "file")
fresh :: proc(t: ^testing.T, table: ^Table, policy := DEFAULT_POLICY) {
	testing.expect(t, table_init(table, policy))
}

@(test)
one_use_poll_consumes_the_authorization :: proc(t: ^testing.T) {
	table := new(Table)
	defer free(table)
	fresh(t, table)
	testing.expect_value(t, start(table, ID, SECRET, CODE, 10), Error.None)
	state, user, err := poll(table, ID, SECRET, 11)
	testing.expect(t, state == .Pending && user == "" && err == .None)
	testing.expect_value(t, approve(table, ID, "kim", 12), Error.None)
	_, info_err := info(table, ID, 12)
	testing.expect_value(t, info_err, Error.Expired)
	state, user, err = poll(table, ID, SECRET, 13)
	testing.expect(t, state == .Authorized && user == "kim" && err == .None)
	state, user, err = poll(table, ID, SECRET, 13)
	testing.expect(t, state == .Pending && user == "" && err == .Expired)
	testing.expect_value(t, cancel(table, ID, SECRET, 13), Error.Expired)
}

@(test)
wrong_secret_changes_nothing :: proc(t: ^testing.T) {
	table := new(Table)
	defer free(table)
	fresh(t, table)
	testing.expect_value(t, start(table, ID, SECRET, CODE, 0), Error.None)
	testing.expect_value(t, approve(table, ID, "kim", 1), Error.None)
	whole := string(SECRET)
	for bad in ([]string{WRONG, "", whole[:42],"BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="}) {
		_, user, err := poll(table, ID, bad, 2)
		testing.expect(t, err == .Expired && user == "")
		testing.expect_value(t, cancel(table, ID, bad, 2), Error.Expired)
	}
	state, _, err := poll(table, ID, SECRET, 2)
	testing.expect(t, state == .Authorized && err == .None)
}

@(test)
cancel_and_expiry_dominate :: proc(t: ^testing.T) {
	table := new(Table)
	defer free(table)
	fresh(t, table)
	testing.expect_value(t, start(table, ID, SECRET, CODE, 0), Error.None)
	testing.expect_value(t, cancel(table, ID, SECRET, 1), Error.None)
	_, _, err := poll(table, ID, SECRET, 1)
	testing.expect_value(t, err, Error.Expired)
	testing.expect_value(t, approve(table, ID, "kim", 1), Error.Expired)

	other := "DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD"
	testing.expect_value(t, start(table, other, SECRET, CODE, 1), Error.None)
	_, live_err := info(table, other, 300)
	testing.expect_value(t, live_err, Error.None)
	_, edge_err := info(table, other, 301)
	testing.expect_value(t, edge_err, Error.Expired)
	testing.expect_value(t, approve(table, other, "kim", 301), Error.Expired)
	_, _, poll_err := poll(table, other, SECRET, 301)
	testing.expect_value(t, poll_err, Error.Expired)
	testing.expect_value(t, cancel(table, other, SECRET, 301), Error.Expired)
}

@(test)
revoked_authorization_is_refused_once :: proc(t: ^testing.T) {
	table := new(Table)
	defer free(table)
	fresh(t, table)
	testing.expect_value(t, start(table, ID, SECRET, CODE, 0), Error.None)
	testing.expect_value(t, revoke(table, ID, 0), Error.Expired)
	testing.expect_value(t, approve(table, ID, "", 0), Error.Invalid_Request)
	testing.expect_value(t, approve(table, ID, "kim", 0), Error.None)
	testing.expect_value(t, revoke(table, ID, 0), Error.None)
	_, user, err := poll(table, ID, SECRET, 1)
	testing.expect(t, err == .Unauthorized && user == "")
	_, _, err = poll(table, ID, SECRET, 1)
	testing.expect_value(t, err, Error.Expired)
}

@(test)
clock_rollback_is_refused_without_mutation :: proc(t: ^testing.T) {
	table := new(Table)
	defer free(table)
	fresh(t, table)
	testing.expect_value(t, start(table, ID, SECRET, CODE, 100), Error.None)
	testing.expect_value(t, cancel(table, ID, SECRET, 99), Error.Store_Unavailable)
	testing.expect_value(t, approve(table, ID, "kim", 99), Error.Store_Unavailable)
	state, _, err := poll(table, ID, SECRET, 100)
	testing.expect(t, state == .Pending && err == .None)
}

@(test)
default_capacity_and_rate_bounds_hold :: proc(t: ^testing.T) {
	table := new(Table)
	defer free(table)
	fresh(t, table)
	raw: [TOKEN_LEN]u8
	for i in 0 ..< 60 {testing.expect_value(t, start(table, numbered(&raw, i), SECRET, CODE, 0), Error.None)}
	testing.expect_value(t, start(table, numbered(&raw, 60), SECRET, CODE, 59), Error.Capacity)
	testing.expect_value(t, start(table, numbered(&raw, 60), SECRET, CODE, 60), Error.None)

	// Without the rate limit in the way the 257th active device is refused.
	wide := DEFAULT_POLICY
	wide.max_starts_per_minute = RATE_SLOTS
	wide.rate_window_seconds = 1
	fresh(t, table, wide)
	for i in 0 ..< 256 {testing.expect_value(t, start(table, numbered(&raw, i), SECRET, CODE, i64(i / 100)), Error.None)}
	testing.expect_value(t, start(table, numbered(&raw, 256), SECRET, CODE, 3), Error.Capacity)
	testing.expect_value(t, start(table, numbered(&raw, 256), SECRET, CODE, 300), Error.None)
}

@(test)
policy_and_shapes_are_checked :: proc(t: ^testing.T) {
	table := new(Table)
	defer free(table)
	bad := DEFAULT_POLICY
	bad.max_pending = TABLE_SLOTS + 1
	testing.expect(t, !table_init(table, bad))
	testing.expect_value(t, start(table, ID, SECRET, CODE, 0), Error.Store_Unavailable)
	whole := string(ID)
	testing.expect(t, valid_token(ID) && !valid_token(whole[:42]))
	testing.expect(t, valid_user("kim") && !valid_user("a\nb") && !valid_user(""))
	out: [128]u8
	testing.expect_value(t, verification_url(out[:], "http://127.0.0.1:1", ID), "http://127.0.0.1:1/#/auth/device/" + ID)
	testing.expect_value(t, verification_url(out[:8], "http://127.0.0.1:1", ID), "")
}
