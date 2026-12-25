#+build darwin
package main

// ITF replay of odin/webdevice/session.qnt on real device and session stores.
// Usage: replay ROOT TRACE... ROOT is an existing private directory. Each step
// is performed from `op` and `inToken` alone and only `out` is compared. The
// first divergence prints "MISMATCH <trace> row <n> field out" and exits 1. Bad
// input or a store that cannot be set up exits 2. No token is printed.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

import authlocal "../../../odin/authusers/local"
import wa "../../../odin/webauth"
import wl "../../../odin/webauth/local"
import wd "../../../odin/webdevice"
import wdl "../../../odin/webdevice/local"

ORIGIN :: "http://localhost:8787"
DEVICE_ORIGIN :: "http://127.0.0.1:40001"
USER :: "kim"
T :: i64(1_800_000_000)
S :: i64(1_000_000_000)
// The model mints at most four tokens: three lost polls and one that delivers.
TOKENS :: 8

// The session side of a poll. Only a stored session counts as a minted token.
Exchange :: struct {
	accounts: ^wl.Service, // lifetime: replay closes it after the last poll
	lose:     bool,
	tokens:   [TOKENS][wa.TOKEN_BYTES]u8,
	minted:   int,
}

issue :: proc(data: rawptr, token, device_id, user: string, now: i64) -> wd.Error {
	e := (^Exchange)(data)
	#partial switch wl.issue_device_session(e.accounts, token, device_id, user, now * S) {
	case .None:
		if e.minted >= TOKENS {return .Store_Unavailable}
		copy(e.tokens[e.minted][:], token)
		e.minted += 1
		return .Store_Unavailable if e.lose else .None
	case .Unauthorized:
		return .Unauthorized
	case .Capacity:
		return .Capacity
	}
	return .Store_Unavailable
}

signed_in :: proc(data: rawptr, device_id: string) -> (active, ok: bool) {
	return wdl.signed_in((^wdl.Store)(data), device_id)
}

bad :: proc(path, what: string) -> ! {
	fmt.printfln("DECODE %s %s", path, what)
	os.exit(2)
}

member :: proc(path: string, object: json.Object, key: string) -> json.Value {
	value, ok := object[key]
	if !ok {bad(path, key)}
	return value
}

text :: proc(path: string, object: json.Object, key: string) -> string {
	value, ok := member(path, object, key).(json.String)
	if !ok {bad(path, key)}
	return value
}

number :: proc(path: string, object: json.Object, key: string) -> int {
	wrapped, ok := member(path, object, key).(json.Object)
	if !ok {bad(path, key)}
	digits, is_text := wrapped["#bigint"].(json.String)
	if !is_text {bad(path, key)}
	parsed, parsed_ok := strconv.parse_i64(digits, 10)
	if !parsed_ok || parsed < 0 || parsed > TOKENS {bad(path, key)}
	return int(parsed)
}

folder :: proc(path: string) {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	if posix.mkdir(name, transmute(posix.mode_t)u16(0o700)) != .OK {bad(path, "mkdir")}
}

approve :: proc(store: ^wdl.Store, accounts: ^wl.Service, id: string, now: i64) -> string {
	if _, err := authlocal.find_enabled_user(&accounts.users, USER); err != .None {
		return "refused" if err == .Disabled else "unavailable"
	}
	#partial switch wdl.approve_device(store, id, USER, now) {
	case .None:
		return "ok"
	case .Expired:
		return "refused"
	}
	return "unavailable"
}

poll :: proc(store: ^wdl.Store, d: ^wdl.Started, e: ^Exchange, lose: bool, now: i64) -> string {
	e.lose = lose
	polled, err := wdl.poll(store, string(d.id[:]), string(d.secret[:]), now, wdl.Issuer{issue = issue, data = e})
	defer wdl.wipe_polled(&polled)
	switch err {
	case .None:
		return "authorized" if polled.state == .Authorized else "pending"
	case .Expired:
		return "expired"
	case .Unauthorized:
		return "unauthorized"
	case .Capacity, .Invalid_Request, .Store_Unavailable:
		return "unavailable"
	}
	return "unavailable"
}

replay :: proc(root, path: string) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {bad(path, "read")}
	defer delete(data)
	document, parse_err := json.parse(data)
	if parse_err != .None {bad(path, "json")}
	defer json.destroy_value(document)
	object, is_object := document.(json.Object)
	if !is_object {bad(path, "root")}
	states, is_array := object["states"].(json.Array)
	if !is_array || len(states) < 2 {bad(path, "states")}

	folder(root)
	devices_root := fmt.tprintf("%s/devices", root)
	folder(devices_root)
	store, opened := wdl.open(devices_root, DEVICE_ORIGIN)
	if opened != .None {bad(path, "device store")}
	defer wdl.close(store)
	accounts, account_err := wl.open(fmt.tprintf("%s/accounts", root), ORIGIN)
	if account_err != .None {bad(path, "accounts")}
	defer wl.close(accounts)
	invited, invite_err := authlocal.invite(&accounts.users, USER)
	authlocal.release_issued(&invited)
	if invite_err != .None {bad(path, "invite")}
	started, start_err := wdl.start(store, T)
	defer wdl.wipe_started(&started)
	if start_err != .None {bad(path, "start")}
	id := string(started.id[:])
	exchange := Exchange{accounts = accounts}

	for value, row in states {
		state, ok := value.(json.Object)
		if !ok {bad(path, "state")}
		op := text(path, state, "op")
		if (row == 0) != (op == "init") {bad(path, "op order")}
		result := "ok"
		now := T + i64(row)
		if row > 0 {
			switch op {
			case "approve":
				result = approve(store, accounts, id, now)
			case "withdraw":
				_, err := wdl.withdraw_device(store, id, now)
				result = "ok" if err == .None else ("refused" if err == .Expired else "unavailable")
			case "disable":
				result = "ok" if authlocal.revoke_user(&accounts.users, USER) == .None else "unavailable"
			case "poll":
				result = poll(store, &started, &exchange, false, now)
			case "pollLost":
				result = poll(store, &started, &exchange, true, now)
			case "status":
				t := number(path, state, "inToken")
				if t < 1 || t > exchange.minted {bad(path, "inToken")}
				token := exchange.tokens[t - 1]
				check := wl.Device_Check{signed_in = signed_in, data = store}
				name, err := wl.status(accounts, string(token[:]), now * S, context.temp_allocator, check)
				result = "unavailable" if err != .None else ("signed-in" if name == USER else "signed-out")
			case:
				bad(path, "op")
			}
		}
		if result != text(path, state, "out") {
			fmt.printfln("MISMATCH %s row %d field out", path, row)
			os.exit(1)
		}
	}
}

main :: proc() {
	if len(os.args) < 3 {
		fmt.println("usage: replay ROOT TRACE...")
		os.exit(2)
	}
	for path, i in os.args[2:] {replay(fmt.tprintf("%s/trace%d", os.args[1], i), path)}
	fmt.printfln("replayed %d traces", len(os.args) - 2)
}
