package main

// ITF replay of odin/webdevice/model.qnt through the public production Table.
// Each step calls production from the decoded inputs alone. Expected fields are
// decoded on their own, compared and never written back. The first divergence
// prints "MISMATCH <trace> row <n> field <name>" and exits 1. Bad input exits 2.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import wd "../../../odin/webdevice"

POLICY :: wd.Policy{ttl_seconds = 3, max_pending = 2, max_starts_per_minute = 2, rate_window_seconds = 2}
CODE :: "ABCD1234"

@(rodata)
DEVICES := [3]string{
	"",
	"d1AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
	"d2AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
}
@(rodata)
SECRETS := [3]string{
	"",
	"s1BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
	"s2BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
}
@(rodata)
USERS := [3]string{"", "kim", "lee"}

bad :: proc(path, what: string) -> ! {
	fmt.printfln("DECODE %s %s", path, what)
	os.exit(2)
}

mismatch :: proc(path: string, row: int, field: string) -> ! {
	fmt.printfln("MISMATCH %s row %d field %s", path, row, field)
	os.exit(1)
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

number_value :: proc(path: string, value: json.Value) -> i64 {
	wrapped, ok := value.(json.Object)
	if !ok {bad(path, "integer")}
	digits, is_text := wrapped["#bigint"].(json.String)
	if !is_text {bad(path, "integer")}
	parsed, parsed_ok := strconv.parse_i64(digits, 10)
	if !parsed_ok || parsed < -1_000_000 || parsed > 1_000_000 {bad(path, "integer range")}
	return parsed
}

number :: proc(path: string, object: json.Object, key: string) -> i64 {
	return number_value(path, member(path, object, key))
}

index :: proc(path: string, object: json.Object, key: string) -> int {
	value := number(path, object, key)
	if value < 0 || value > 2 {bad(path, key)}
	return int(value)
}

error_name :: proc(err: wd.Error) -> string {
	switch err {
	case .None: return "ok"
	case .Capacity: return "capacity"
	case .Expired: return "expired"
	case .Unauthorized: return "unauthorized"
	case .Invalid_Request: return "invalid"
	case .Store_Unavailable: return "unavailable"
	}
	return ""
}

status_name :: proc(status: wd.Status) -> string {
	switch status {
	case .Pending: return "pending"
	case .Authorized: return "authorized"
	case .Consumed: return "consumed"
	case .Cancelled: return "cancelled"
	}
	return ""
}

check_device :: proc(path: string, row: int, table: ^wd.Table, state: json.Object, device: int) {
	name := "dev1" if device == 1 else "dev2"
	expected, ok := member(path, state, name).(json.Object)
	if !ok {bad(path, name)}
	status := text(path, expected, "status")
	entry, found := wd.find(table, DEVICES[device])
	if status == "absent" {
		if found {mismatch(path, row, name)}
		return
	}
	if !found || status_name(entry.record.status) != status {mismatch(path, row, name)}
	secret := index(path, expected, "secret")
	user := index(path, expected, "user")
	revoked, is_bool := member(path, expected, "revoked").(json.Boolean)
	if !is_bool {bad(path, "revoked")}
	if entry.record.digest != wd.hash_secret(SECRETS[secret]) || entry.record.expires_at != number(path, expected, "exp") ||
	   wd.entry_user(entry) != USERS[user] || entry.record.revoked != revoked {
		mismatch(path, row, name)
	}
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {bad(path, "read")}
	defer delete(data)
	document, parse_err := json.parse(data)
	if parse_err != .None {bad(path, "json")}
	defer json.destroy_value(document)
	root, is_object := document.(json.Object)
	if !is_object {bad(path, "root")}
	states, is_array := root["states"].(json.Array)
	if !is_array || len(states) < 2 {bad(path, "states")}

	table := new(wd.Table)
	defer free(table)
	if !wd.table_init(table, POLICY) {bad(path, "policy")}
	for value, row in states {
		state, ok := value.(json.Object)
		if !ok {bad(path, "state")}
		op := text(path, state, "op")
		if (row == 0) != (op == "init") {bad(path, "op order")}
		result, user := "ok", ""
		if row > 0 {
			device := index(path, state, "inDevice")
			if device == 0 {bad(path, "inDevice")}
			id := DEVICES[device]
			secret := SECRETS[index(path, state, "inSecret")]
			name := USERS[index(path, state, "inUser")]
			now := number(path, state, "inNow")
			switch op {
			case "start": result = error_name(wd.start(table, id, secret, CODE, now))
			case "info":
				_, err := wd.info(table, id, now)
				result = error_name(err)
			case "approve": result = error_name(wd.approve(table, id, name, now))
			case "revoke": result = error_name(wd.revoke(table, id, now))
			case "poll":
				poll_state, poll_user, err := wd.poll(table, id, secret, now)
				result, user = error_name(err), poll_user
				if err == .None {result = "authorized" if poll_state == .Authorized else "pending"}
			case "cancel": result = error_name(wd.cancel(table, id, secret, now))
			case: bad(path, "op")
			}
		}
		if result != text(path, state, "out") {mismatch(path, row, "out")}
		if user != USERS[index(path, state, "outUser")] {mismatch(path, row, "outUser")}
		if table.last_now != number(path, state, "lastNow") {mismatch(path, row, "lastNow")}
		check_device(path, row, table, state, 1)
		check_device(path, row, table, state, 2)
		window, is_list := member(path, state, "starts").(json.Array)
		if !is_list {bad(path, "starts")}
		if len(window) != table.start_count {mismatch(path, row, "starts")}
		for started, i in window {
			if number_value(path, started) != table.starts[i] {mismatch(path, row, "starts")}
		}
	}
}

main :: proc() {
	if len(os.args) < 2 {bad("", "no traces")}
	for path in os.args[1:] {replay(path)}
	fmt.printfln("replayed %d traces", len(os.args) - 1)
}
