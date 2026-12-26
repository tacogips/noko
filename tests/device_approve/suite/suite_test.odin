#+test
#+build darwin
package device_approve_suite

// Administrator approval of a waiting device through the public APIs only
// (docs/migration/noko-device-approve.md, section 7). The expected values come
// from that document's tables. Every store is synthetic and lives below
// DEVICE_APPROVE_TEST_ROOT. No token is printed in a failure message.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "../../../odin/authcli"
import authlocal "../../../odin/authusers/local"
import wa "../../../odin/webauth"
import wl "../../../odin/webauth/local"
import wd "../../../odin/webdevice"
import wdl "../../../odin/webdevice/local"
import auth "../../web_auth_accounts/authenticator"

@(private = "file")
TEST_ROOT :: #config(DEVICE_APPROVE_TEST_ROOT, "")
@(private = "file")
ORIGIN :: "http://localhost:8787"
@(private = "file")
DEVICE_ORIGIN :: "http://127.0.0.1:40001"
@(private = "file")
T :: i64(1_800_000_000)
@(private = "file")
S :: i64(1_000_000_000)

// The two stores of one test. Freed by rig_close.
@(private = "file")
Rig :: struct {
	store:    ^wdl.Store,
	accounts: ^wl.Service,
}

// The session side of a poll, as the server composes it. lose stores the
// session and then reports a broken store, like a lost device commit.
@(private = "file")
Exchange :: struct {
	accounts: ^wl.Service, // lifetime: the rig, which outlives every poll
	lose:     bool,
	token:    [wa.TOKEN_BYTES]u8, // the last token handed to the issuer
}

@(private = "file")
issue :: proc(data: rawptr, token, device_id, user: string, now: i64) -> wd.Error {
	e := (^Exchange)(data)
	copy(e.token[:], token)
	#partial switch wl.issue_device_session(e.accounts, token, device_id, user, now * S) {
	case .None:
		return .Store_Unavailable if e.lose else .None
	case .Unauthorized:
		return .Unauthorized
	case .Capacity:
		return .Capacity
	}
	return .Store_Unavailable
}

@(private = "file")
issuer :: proc(e: ^Exchange) -> wdl.Issuer {
	return {issue = issue, data = e}
}

@(private = "file")
store_signed_in :: proc(data: rawptr, device_id: string) -> (active, ok: bool) {
	return wdl.signed_in((^wdl.Store)(data), device_id)
}

@(private = "file")
broken_signed_in :: proc(data: rawptr, device_id: string) -> (active, ok: bool) {
	return false, false
}

@(private = "file")
folder :: proc(t: ^testing.T, path: string) -> bool {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	return testing.expect(t, posix.mkdir(name, transmute(posix.mode_t)u16(0o700)) == .OK, "a fresh private folder is required")
}

@(private = "file")
rig_open :: proc(t: ^testing.T, name: string, max_sessions := wa.MAX_SESSIONS) -> (rig: Rig, ok: bool) {
	if !testing.expect(t, TEST_ROOT != "", "DEVICE_APPROVE_TEST_ROOT is required") {return {}, false}
	base := fmt.tprintf("%s/%s", TEST_ROOT, name)
	folder(t, base) or_return
	devices_root := fmt.tprintf("%s/devices", base)
	folder(t, devices_root) or_return
	store, opened := wdl.open(devices_root, DEVICE_ORIGIN)
	if !testing.expect_value(t, opened, wd.Error.None) {return {}, false}
	policy := wa.DEFAULT_POLICY
	policy.max_sessions = max_sessions
	accounts, err := wl.open(fmt.tprintf("%s/accounts", base), ORIGIN, policy)
	if !testing.expect_value(t, err, wa.Error.None) {
		wdl.close(store)
		return {}, false
	}
	return Rig{store, accounts}, true
}

@(private = "file")
rig_close :: proc(rig: ^Rig) {
	wdl.close(rig.store)
	wl.close(rig.accounts)
	rig^ = {}
}

@(private = "file")
invite :: proc(t: ^testing.T, rig: ^Rig, name: string) -> bool {
	issued, err := authlocal.invite(&rig.accounts.users, name)
	authlocal.release_issued(&issued)
	return testing.expect_value(t, err, authlocal.Error.None)
}

@(private = "file")
begin_device :: proc(t: ^testing.T, rig: ^Rig, at: i64) -> wdl.Started {
	started, err := wdl.start(rig.store, at)
	testing.expect_value(t, err, wd.Error.None)
	return started
}

@(private = "file")
approve :: proc(t: ^testing.T, rig: ^Rig, d: ^wdl.Started, user: string, at: i64) {
	testing.expect_value(t, wdl.approve_device(rig.store, string(d.id[:]), user, at), wd.Error.None)
}

// The token of an authorized poll, or all zero after a refusal.
@(private = "file")
poll_token :: proc(rig: ^Rig, d: ^wdl.Started, at: i64, e: ^Exchange) -> (token: [wa.TOKEN_BYTES]u8, err: wd.Error) {
	polled, refused := wdl.poll(rig.store, string(d.id[:]), string(d.secret[:]), at, issuer(e))
	defer wdl.wipe_polled(&polled)
	return polled.token, refused
}

// Who the status route would name for this token at at_ns.
@(private = "file")
who :: proc(t: ^testing.T, rig: ^Rig, token: [wa.TOKEN_BYTES]u8, at_ns: i64) -> string {
	token := token
	check := wl.Device_Check{signed_in = store_signed_in, data = rig.store}
	name, err := wl.status(rig.accounts, string(token[:]), at_ns, context.temp_allocator, check)
	testing.expect_value(t, err, wa.Error.None)
	return name
}

// How often the live list names this device.
@(private = "file")
listed_times :: proc(t: ^testing.T, rig: ^Rig, id: string, at: i64) -> (count: int) {
	list, err := wdl.devices(rig.store, at)
	testing.expect_value(t, err, wd.Error.None)
	defer wdl.release_devices(&list)
	for &row in wdl.listed(&list) {
		if string(row.id[:]) == id {count += 1}
	}
	return
}

@(test)
decisions_follow_their_tables :: proc(t: ^testing.T) {
	Exchanged :: struct {
		issued:  wd.Error,
		next:    wd.Status,
		revoked: bool,
		err:     wd.Error,
	}
	exchanges := [?]Exchanged {
		{.None, .Consumed, false, .None},
		{.Unauthorized, .Consumed, true, .Unauthorized},
		{.Capacity, .Authorized, false, .Capacity},
		{.Expired, .Authorized, false, .Store_Unavailable},
		{.Invalid_Request, .Authorized, false, .Store_Unavailable},
		{.Store_Unavailable, .Authorized, false, .Store_Unavailable},
	}
	for row in exchanges {
		next, revoked, err := wd.decide_exchange(row.issued)
		testing.expectf(t, next == row.next && revoked == row.revoked && err == row.err, "exchange %v: %v %v %v", row.issued, next, revoked, err)
	}

	Withdrawn :: struct {
		status:  wd.Status,
		revoked: bool,
		now:     i64,
		next:    wd.Status,
		after:   bool,
		err:     wd.Error,
	}
	// The request ends at 100.
	withdrawals := [?]Withdrawn {
		{.Pending, false, 99, .Cancelled, false, .None},
		{.Pending, true, 99, .Cancelled, true, .None},
		{.Authorized, false, 99, .Authorized, true, .None},
		{.Authorized, true, 99, .Authorized, true, .None},
		{.Consumed, false, 99, .Consumed, true, .None},
		{.Consumed, false, 100, .Consumed, true, .None},
		{.Consumed, true, 100000, .Consumed, true, .None},
		{.Cancelled, false, 99, .Cancelled, false, .Expired},
		{.Cancelled, false, 100, .Cancelled, false, .Expired},
		{.Pending, false, 100, .Pending, false, .Expired},
		{.Authorized, false, 100, .Authorized, false, .Expired},
	}
	for row in withdrawals {
		record := wd.Record{status = row.status, revoked = row.revoked, expires_at = 100}
		next, revoked, err := wd.decide_withdraw(record, row.now)
		testing.expectf(t, next == row.next && revoked == row.after && err == row.err, "withdraw %v at %d: %v %v %v", row.status, row.now, next, revoked, err)
	}
}

@(test)
an_approved_device_gets_a_session_that_ends :: proc(t: ^testing.T) {
	rig, ok := rig_open(t, "approved")
	if !ok {return}
	defer rig_close(&rig)
	long := strings.repeat("a", 100, context.temp_allocator)
	if !invite(t, &rig, "kim") || !invite(t, &rig, long) {return}
	e := Exchange{accounts = rig.accounts}

	d := begin_device(t, &rig, T)
	approve(t, &rig, &d, "kim", T + 1)
	token, err := poll_token(&rig, &d, T + 2, &e)
	testing.expect_value(t, err, wd.Error.None)
	testing.expect(t, token == e.token && wd.valid_token(string(token[:])))
	// Eight hours from the second of the poll.
	testing.expect_value(t, who(t, &rig, token, (T + 2) * S), "kim")
	testing.expect_value(t, who(t, &rig, token, (T + 28802) * S - 1), "kim")
	testing.expect_value(t, who(t, &rig, token, (T + 28802) * S), "")
	_, again := poll_token(&rig, &d, T + 3, &e)
	testing.expect_value(t, again, wd.Error.Expired)

	other := begin_device(t, &rig, T + 4)
	approve(t, &rig, &other, long, T + 5)
	second, second_err := poll_token(&rig, &other, T + 6, &e)
	testing.expect_value(t, second_err, wd.Error.None)
	testing.expect_value(t, who(t, &rig, second, (T + 7) * S), long)
}

@(test)
withdrawal_works_in_every_state :: proc(t: ^testing.T) {
	rig, ok := rig_open(t, "withdrawn")
	if !ok {return}
	defer rig_close(&rig)
	if !invite(t, &rig, "kim") {return}
	e := Exchange{accounts = rig.accounts}

	waiting := begin_device(t, &rig, T)
	next, err := wdl.withdraw_device(rig.store, string(waiting.id[:]), T + 1)
	testing.expect(t, next == .Cancelled && err == .None)
	testing.expect_value(t, wdl.approve_device(rig.store, string(waiting.id[:]), "kim", T + 1), wd.Error.Expired)
	_, polled := poll_token(&rig, &waiting, T + 1, &e)
	testing.expect_value(t, polled, wd.Error.Expired)
	_, repeated := wdl.withdraw_device(rig.store, string(waiting.id[:]), T + 1)
	testing.expect_value(t, repeated, wd.Error.Expired)

	approved := begin_device(t, &rig, T + 2)
	approve(t, &rig, &approved, "kim", T + 3)
	next, err = wdl.withdraw_device(rig.store, string(approved.id[:]), T + 3)
	testing.expect(t, next == .Authorized && err == .None)
	next, err = wdl.withdraw_device(rig.store, string(approved.id[:]), T + 3)
	testing.expect(t, next == .Authorized && err == .None)
	_, polled = poll_token(&rig, &approved, T + 4, &e)
	testing.expect_value(t, polled, wd.Error.Unauthorized)
	_, polled = poll_token(&rig, &approved, T + 4, &e)
	testing.expect_value(t, polled, wd.Error.Expired)

	used := begin_device(t, &rig, T + 5)
	approve(t, &rig, &used, "kim", T + 6)
	token, issued := poll_token(&rig, &used, T + 7, &e)
	testing.expect_value(t, issued, wd.Error.None)
	testing.expect_value(t, who(t, &rig, token, (T + 8) * S), "kim")
	next, err = wdl.withdraw_device(rig.store, string(used.id[:]), T + 8)
	testing.expect(t, next == .Consumed && err == .None)
	testing.expect_value(t, who(t, &rig, token, (T + 9) * S), "")

	old := begin_device(t, &rig, T + 10)
	approve(t, &rig, &old, "kim", T + 11)
	_, issued = poll_token(&rig, &old, T + 12, &e)
	testing.expect_value(t, issued, wd.Error.None)
	// Long after its request ended.
	next, err = wdl.withdraw_device(rig.store, string(old.id[:]), T + 10000)
	testing.expect(t, next == .Consumed && err == .None)
	next, err = wdl.withdraw_device(rig.store, string(old.id[:]), T + 10000)
	testing.expect(t, next == .Consumed && err == .None)

	unknown := strings.repeat("A", wd.TOKEN_LEN, context.temp_allocator)
	_, missing := wdl.withdraw_device(rig.store, unknown, T + 10000)
	testing.expect_value(t, missing, wd.Error.Expired)
}

@(test)
a_disabled_user_cannot_finish :: proc(t: ^testing.T) {
	rig, ok := rig_open(t, "disabled")
	if !ok {return}
	defer rig_close(&rig)
	if !invite(t, &rig, "kim") || !invite(t, &rig, "may") || !invite(t, &rig, "lee") {return}
	e := Exchange{accounts = rig.accounts}

	early := begin_device(t, &rig, T)
	approve(t, &rig, &early, "kim", T + 1)
	testing.expect_value(t, authlocal.revoke_user(&rig.accounts.users, "kim"), authlocal.Error.None)
	_, refused := poll_token(&rig, &early, T + 2, &e)
	testing.expect_value(t, refused, wd.Error.Unauthorized)
	_, refused = poll_token(&rig, &early, T + 2, &e)
	testing.expect_value(t, refused, wd.Error.Expired)
	testing.expect_value(t, listed_times(t, &rig, string(early.id[:]), T + 2), 0)

	late := begin_device(t, &rig, T + 3)
	stays := begin_device(t, &rig, T + 3)
	approve(t, &rig, &late, "may", T + 4)
	approve(t, &rig, &stays, "lee", T + 4)
	late_token, late_err := poll_token(&rig, &late, T + 5, &e)
	stays_token, stays_err := poll_token(&rig, &stays, T + 5, &e)
	testing.expect(t, late_err == .None && stays_err == .None)
	testing.expect_value(t, who(t, &rig, late_token, (T + 6) * S), "may")
	testing.expect_value(t, authlocal.revoke_user(&rig.accounts.users, "may"), authlocal.Error.None)
	testing.expect_value(t, who(t, &rig, late_token, (T + 7) * S), "")
	testing.expect_value(t, who(t, &rig, stays_token, (T + 8) * S), "lee")
}

@(test)
a_lost_exchange_can_be_repeated :: proc(t: ^testing.T) {
	rig, ok := rig_open(t, "lost")
	if !ok {return}
	defer rig_close(&rig)
	if !invite(t, &rig, "kim") {return}
	e := Exchange{accounts = rig.accounts, lose = true}

	d := begin_device(t, &rig, T)
	approve(t, &rig, &d, "kim", T + 1)
	_, lost := poll_token(&rig, &d, T + 2, &e)
	testing.expect_value(t, lost, wd.Error.Store_Unavailable)
	first := e.token
	e.lose = false
	second, err := poll_token(&rig, &d, T + 3, &e)
	testing.expect_value(t, err, wd.Error.None)
	testing.expect(t, first != second)
	// Asked only now: an earlier question would delete the first row and hide
	// a leftover.
	testing.expect_value(t, who(t, &rig, first, (T + 4) * S), "")
	testing.expect_value(t, who(t, &rig, second, (T + 4) * S), "kim")
}

@(test)
a_full_session_table_keeps_the_approval :: proc(t: ^testing.T) {
	rig, ok := rig_open(t, "full", 1)
	if !ok {return}
	defer rig_close(&rig)
	if !invite(t, &rig, "kim") {return}
	e := Exchange{accounts = rig.accounts}

	a := begin_device(t, &rig, T)
	b := begin_device(t, &rig, T)
	approve(t, &rig, &a, "kim", T + 1)
	approve(t, &rig, &b, "kim", T + 1)
	first, err := poll_token(&rig, &a, T + 2, &e)
	testing.expect_value(t, err, wd.Error.None)
	_, full := poll_token(&rig, &b, T + 3, &e)
	testing.expect_value(t, full, wd.Error.Capacity)
	testing.expect_value(t, wl.logout(rig.accounts, string(first[:])), wa.Error.None)
	second, retried := poll_token(&rig, &b, T + 4, &e)
	testing.expect_value(t, retried, wd.Error.None)
	testing.expect_value(t, who(t, &rig, second, (T + 5) * S), "kim")
}

@(private = "file")
encoded :: proc(data: []u8) -> string {
	buffer := make([]u8, wa.base64url_length(len(data)), context.temp_allocator)
	text, _ := wa.base64url_encode(buffer, data)
	return text
}

// A passkey session made through a synthetic registration at T.
@(private = "file")
passkey_session :: proc(t: ^testing.T, rig: ^Rig) -> (token: [wa.TOKEN_BYTES]u8, ok: bool) {
	invited, invite_err := authlocal.invite(&rig.accounts.users, "ada", {now = T * S})
	if !testing.expect_value(t, invite_err, authlocal.Error.None) {return {}, false}
	defer authlocal.release_issued(&invited)
	options, err := wl.register_options(rig.accounts, string(invited.token), T * S, context.temp_allocator)
	if !testing.expect_value(t, err, wa.Error.None) {return {}, false}
	challenge := options.challenge
	made := auth.register(auth.Key{.Es256, 3}, ORIGIN, challenge[:], 1, allocator = context.temp_allocator)
	input := wa.Registration_Input {
		type               = "public-key",
		id                 = encoded(made.raw_id),
		raw_id             = made.raw_id,
		client_data_json   = made.client_data,
		attestation_object = made.attestation,
	}
	id := options.ceremony_id
	issued, finished := wl.register_finish(rig.accounts, string(id[:]), input, context.temp_allocator, T * S + 1, context.temp_allocator)
	if !testing.expect_value(t, finished, wa.Error.None) {return {}, false}
	return issued.token, true
}

@(test)
device_sessions_need_their_device_store :: proc(t: ^testing.T) {
	rig, ok := rig_open(t, "unmounted")
	if !ok {return}
	defer rig_close(&rig)
	passkey, registered := passkey_session(t, &rig)
	if !registered || !invite(t, &rig, "kim") {return}
	e := Exchange{accounts = rig.accounts}
	d := begin_device(t, &rig, T)
	approve(t, &rig, &d, "kim", T + 1)
	token, err := poll_token(&rig, &d, T + 2, &e)
	testing.expect_value(t, err, wd.Error.None)

	unchecked, unchecked_err := wl.status(rig.accounts, string(token[:]), (T + 3) * S, context.temp_allocator)
	testing.expect(t, unchecked_err == .None && unchecked == "")
	// The row was kept.
	testing.expect_value(t, who(t, &rig, token, (T + 4) * S), "kim")
	broken := wl.Device_Check{signed_in = broken_signed_in}
	_, broken_err := wl.status(rig.accounts, string(token[:]), (T + 5) * S, context.temp_allocator, broken)
	testing.expect_value(t, broken_err, wa.Error.Unavailable)
	name, passkey_err := wl.status(rig.accounts, string(passkey[:]), (T + 6) * S, context.temp_allocator, broken)
	testing.expect(t, passkey_err == .None && name == "ada")
}

@(test)
the_list_shows_open_and_used_devices :: proc(t: ^testing.T) {
	rig, ok := rig_open(t, "list")
	if !ok {return}
	defer rig_close(&rig)
	if !invite(t, &rig, "kim") {return}
	e := Exchange{accounts = rig.accounts}

	used := begin_device(t, &rig, T)
	approved := begin_device(t, &rig, T + 1)
	waiting := begin_device(t, &rig, T + 2)
	approve(t, &rig, &used, "kim", T + 3)
	approve(t, &rig, &approved, "kim", T + 3)
	_, err := poll_token(&rig, &used, T + 3, &e)
	testing.expect_value(t, err, wd.Error.None)

	list, list_err := wdl.devices(rig.store, T + 3)
	testing.expect_value(t, list_err, wd.Error.None)
	rows := wdl.listed(&list)
	if testing.expect_value(t, len(rows), 3) {
		testing.expect(t, !list.truncated)
		testing.expect(t, rows[0].id == waiting.id && rows[0].code == waiting.code)
		testing.expect(t, rows[0].status == .Pending && rows[0].expires_at == T + 302 && wdl.row_user(&rows[0]) == "")
		testing.expect(t, rows[1].id == approved.id && rows[1].status == .Authorized && wdl.row_user(&rows[1]) == "kim")
		testing.expect(t, rows[1].expires_at == T + 301)
		testing.expect(t, rows[2].id == used.id && rows[2].status == .Consumed && wdl.row_user(&rows[2]) == "kim")
	}
	wdl.release_devices(&list)

	short, short_err := wdl.devices(rig.store, T + 3, 2)
	testing.expect_value(t, short_err, wd.Error.None)
	rows = wdl.listed(&short)
	testing.expect(t, len(rows) == 2 && short.truncated && rows[0].id == waiting.id && rows[1].id == approved.id)
	wdl.release_devices(&short)

	later, later_err := wdl.devices(rig.store, T + 301)
	testing.expect_value(t, later_err, wd.Error.None)
	rows = wdl.listed(&later)
	testing.expect(t, len(rows) == 2 && rows[0].id == waiting.id && rows[1].id == used.id)
	wdl.release_devices(&later)

	last, last_err := wdl.devices(rig.store, T + 29100)
	testing.expect_value(t, last_err, wd.Error.None)
	testing.expect_value(t, len(wdl.listed(&last)), 0)
	wdl.release_devices(&last)
}

@(test)
the_clock_is_read_under_the_lock :: proc(t: ^testing.T) {
	rig, ok := rig_open(t, "clock")
	if !ok {return}
	defer rig_close(&rig)
	before := time.time_to_unix(time.now())
	d, err := wdl.start(rig.store, wdl.CLOCK_NOW)
	after := time.time_to_unix(time.now())
	testing.expect_value(t, err, wd.Error.None)

	list, list_err := wdl.devices(rig.store, wdl.CLOCK_NOW)
	testing.expect_value(t, list_err, wd.Error.None)
	rows := wdl.listed(&list)
	if testing.expect_value(t, len(rows), 1) {
		testing.expect(t, rows[0].id == d.id)
		testing.expect(t, rows[0].expires_at >= before + 300 && rows[0].expires_at <= after + 300)
	}
	wdl.release_devices(&list)

	_, old := wdl.devices(rig.store, after - 100)
	testing.expect_value(t, old, wd.Error.Store_Unavailable)
	again, again_err := wdl.devices(rig.store, wdl.CLOCK_NOW)
	testing.expect_value(t, again_err, wd.Error.None)
	wdl.release_devices(&again)
}

@(test)
failed_allocations_leave_no_transaction :: proc(t: ^testing.T) {
	rig, ok := rig_open(t, "allocation")
	if !ok {return}
	defer rig_close(&rig)
	if !invite(t, &rig, "kim") {return}

	token := strings.repeat("A", wa.TOKEN_BYTES, context.temp_allocator)
	device := strings.repeat("E", wd.TOKEN_LEN, context.temp_allocator)
	allocators := [?]mem.Allocator{mem.nil_allocator(), {refuse_allocation, nil}}
	for allocator in allocators {
		empty, refused := wdl.devices(rig.store, T, allocator = allocator)
		testing.expect(t, refused == .Store_Unavailable, "device list allocation must return Store_Unavailable")
		testing.expect(t, empty.buffer == nil && empty.count == 0 && !empty.truncated)
		wdl.release_devices(&empty)
		list, err := wdl.devices(rig.store, T)
		testing.expect_value(t, err, wd.Error.None)
		wdl.release_devices(&list)

		session_err := wl.issue_device_session(rig.accounts, token, device, "kim", T * S, allocator)
		testing.expect(t, session_err == .Unavailable, "session allocation must return Unavailable")
		testing.expect_value(t, wl.issue_device_session(rig.accounts, token, device, "kim", T * S), wa.Error.None)
	}
}

@(private = "file")
refuse_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed: return nil, .Out_Of_Memory
	}
	return nil, .Mode_Not_Implemented
}

@(private = "file")
device_row :: proc(letter, code: string, status: wd.Status, user := "", expires_at := i64(0)) -> (out: wdl.Device_Row) {
	copy(out.id[:], strings.repeat(letter, wd.TOKEN_LEN, context.temp_allocator))
	copy(out.code[:], code)
	out.status, out.expires_at = status, expires_at
	out.user_len = copy(out.user[:], user)
	return
}

@(test)
selectors_find_one_device :: proc(t: ^testing.T) {
	rows := []wdl.Device_Row {
		device_row("a", "ABCD1234", .Pending),
		device_row("b", "WXYZ0000", .Authorized),
		device_row("c", "USED0000", .Consumed),
		device_row("d", "SAME0000", .Pending),
		device_row("e", "SAME0000", .Authorized),
		device_row("f", "TWIN0000", .Pending),
		device_row("g", "TWIN0000", .Pending),
	}
	Selection :: struct {
		selector:     string,
		waiting_only: bool,
		match:        authcli.Device_Match,
		index:        int, // of the selected row, for Found
	}
	selections := [?]Selection {
		{"ABCD1234", true, .Found, 0},
		{"abcd1234", false, .Found, 0},
		{"NOPE0000", false, .Missing, 0},
		{"SAME0000", false, .Ambiguous, 0},
		{"SAME0000", true, .Found, 3},
		{"TWIN0000", true, .Ambiguous, 0},
		{"WXYZ0000", true, .Missing, 0},
		{"WXYZ0000", false, .Found, 1},
		{"USED0000", false, .Missing, 0},
		{"USED0000", true, .Missing, 0},
		{"", false, .Malformed, 0},
		{"ABCD123", false, .Malformed, 0},
		{"ABCD12345", false, .Malformed, 0},
		{strings.repeat("A", 42, context.temp_allocator), false, .Malformed, 0},
		{strings.concatenate({strings.repeat("A", 42, context.temp_allocator), "!"}, context.temp_allocator), false, .Malformed, 0},
	}
	for s in selections {
		id, match := authcli.match_device(rows, s.selector, s.waiting_only)
		testing.expectf(t, match == s.match, "%q waiting=%v: %v", s.selector, s.waiting_only, match)
		if s.match == .Found {
			testing.expectf(t, id == rows[s.index].id, "%q selected another row", s.selector)
		}
	}
	// A full ID needs no row.
	full := strings.repeat("z", wd.TOKEN_LEN, context.temp_allocator)
	id, match := authcli.match_device(nil, full, true)
	testing.expect(t, match == .Found && string(id[:]) == full)
}

@(private = "file")
rendered :: proc(t: ^testing.T, rows: []wdl.Device_Row, truncated: bool, output: authcli.Output, want: string) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	authcli.render_devices(rows, truncated, output, &b)
	testing.expect_value(t, strings.to_string(b), want)
}

@(test)
device_commands_parse_and_render :: proc(t: ^testing.T) {
	accepted := [?][]string {
		{"devices"}, {"devices", "--output", "json"}, {"devices", "--output", "text"}, {"devices", "-h"},
		{"approve-device", "ABCD1234", "kim"}, {"approve-device", "--help"}, {"revoke-device", "ABCD1234"},
		{"invite", "ada"}, {"users"}, {"users", "--output", "json"}, {"revoke-user", "ada"}, {"revoke-key", "id"},
	}
	for args in accepted {
		_, message := authcli.parse(args)
		testing.expectf(t, message == "", "refused %v: %s", args, message)
	}
	Refusal :: struct {
		args:    []string,
		message: string,
	}
	refusals := [?]Refusal {
		{{"devices", "x"}, "invalid arguments"},
		{{"approve-device"}, "invalid arguments"},
		{{"approve-device", "ABCD1234"}, "invalid arguments"},
		{{"approve-device", "a", "b", "c"}, "too many arguments"},
		{{"revoke-device"}, "invalid arguments"},
		{{"revoke-device", "a", "b"}, "too many arguments"},
		{{"approve-device", "--output", "json", "a", "b"}, "unknown option"},
		{{"revoke-device", "--output", "json", "a"}, "unknown option"},
		{{"approve-device", "-BCD1234", "kim"}, "unknown option"},
		{{"invite", "a", "b"}, "too many arguments"},
		{{"users", "extra"}, "invalid arguments"},
		{{"revoke-key"}, "invalid arguments"},
	}
	for r in refusals {
		_, message := authcli.parse(r.args)
		testing.expectf(t, message == r.message, "%v: %q", r.args, message)
	}
	approve_command, approve_message := authcli.parse({"approve-device", "--", "-BCD1234", "kim"})
	testing.expect(t, approve_message == "" && approve_command.action == .Approve_Device)
	testing.expect(t, approve_command.argument == "-BCD1234" && approve_command.second == "kim")
	revoke_command, revoke_message := authcli.parse({"revoke-device", "--", "-bcd1234"})
	testing.expect(t, revoke_message == "" && revoke_command.action == .Revoke_Device && revoke_command.argument == "-bcd1234")
	list_command, _ := authcli.parse({"devices", "--output", "json"})
	testing.expect(t, list_command.action == .Devices && list_command.output == .Json)

	a := strings.repeat("a", wd.TOKEN_LEN, context.temp_allocator)
	b := strings.repeat("b", wd.TOKEN_LEN, context.temp_allocator)
	c := strings.repeat("c", wd.TOKEN_LEN, context.temp_allocator)
	rows := []wdl.Device_Row {
		device_row("a", "ABCD1234", .Pending, "", T + 300),
		device_row("b", "WXYZ0000", .Authorized, `k"im`, T + 301),
		device_row("c", "USED0000", .Consumed, "kim", T + 302),
	}
	json := strings.concatenate(
		{
			`{"devices":[{"code":"ABCD1234","expiresAt":1800000300,"id":"`, a, `","status":"waiting","user":null},`,
			`{"code":"WXYZ0000","expiresAt":1800000301,"id":"`, b, `","status":"approved","user":"k\"im"},`,
			`{"code":"USED0000","expiresAt":null,"id":"`, c, `","status":"used","user":"kim"}],"truncated":false}`, "\n",
		},
		context.temp_allocator,
	)
	text := strings.concatenate(
		{a, "\tABCD1234\twaiting\t\n", b, "\tWXYZ0000\tapproved\tk\"im\n", c, "\tUSED0000\tused\tkim\n"},
		context.temp_allocator,
	)
	rendered(t, rows, false, .Json, json)
	rendered(t, rows, false, .Text, text)
	rendered(t, rows, false, .Pretty, text)
	rendered(t, nil, false, .Json, "{\"devices\":[],\"truncated\":false}\n")
	rendered(t, nil, true, .Json, "{\"devices\":[],\"truncated\":true}\n")
	rendered(t, nil, false, .Text, "")
	// The users options are unaffected by the device words.
	users, _ := authcli.parse({"users", "--output", "text"})
	testing.expect_value(t, users.output, authcli.Output.Text)
}
