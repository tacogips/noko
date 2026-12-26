package authcli

// `noko auth devices`, `approve-device` and `revoke-device`
// (docs/migration/noko-device-approve.md). The device store is the one the
// server writes. These commands never touch the session database, and every
// store call reads the clock under the write lock.

import au "../authusers"
import authlocal "../authusers/local"
import wd "../webdevice"
import wdl "../webdevice/local"
import "core:os"
import "core:strings"

@(private)
DEVICE_ROOT_VARIABLE :: "NOKO_DEVICE_AUTH_ROOT"
@(private)
DEVICE_MISSING :: "device not found, expired or already answered"
@(private)
DEVICE_UNAVAILABLE :: "device store unavailable"
// Upper bound of one rendered row: an ID, a code, the keys and a user name of
// wd.USER_MAX bytes, even with every byte written as a six byte JSON escape.
@(private)
ROW_BYTES_MAX :: 1024

// The zero value refuses.
Device_Match :: enum u8 {
	Malformed,
	Missing,
	Ambiguous,
	Found,
}

// Select one device by its ID or by the code on its screen. A 43 character ID
// is taken as it is and is checked later by the store under its lock. A code
// matches in either letter case and only selects waiting devices, and approved
// ones too unless waiting_only. rows may be a cut page, so noko auth checks only
// the shape here and lets the store select by code.
match_device :: proc(rows: []wdl.Device_Row, selector: string, waiting_only: bool) -> (id: [wd.TOKEN_LEN]u8, match: Device_Match) {
	switch len(selector) {
	case wd.TOKEN_LEN:
		if !wd.valid_token(selector) {return {}, .Malformed}
		copy(id[:], selector)
		return id, .Found
	case wd.CODE_LEN:
	case:
		return {}, .Malformed
	}
	code: [wd.CODE_LEN]u8
	for i in 0 ..< wd.CODE_LEN {
		c := selector[i]
		code[i] = c - ('a' - 'A') if c >= 'a' && c <= 'z' else c
	}
	found := 0
	for row in rows {
		selectable := row.status == .Pending || (!waiting_only && row.status == .Authorized)
		if !selectable || row.code != code {continue}
		id = row.id
		found += 1
	}
	if found > 1 {return {}, .Ambiguous}
	return id, .Found if found == 1 else .Missing
}

@(private)
status_word :: proc(status: wd.Status) -> string {
	switch status {
	case .Pending:
		return "waiting"
	case .Authorized:
		return "approved"
	case .Consumed:
		return "used"
	case .Cancelled:
		return "cancelled"
	}
	return "cancelled"
}

// Render rows that are already ordered. Text is the default, so .Pretty is text.
render_devices :: proc(rows: []wdl.Device_Row, truncated: bool, output: Output, b: ^strings.Builder) {
	if output == .Json {strings.write_string(b, `{"devices":[`)}
	for &row, i in rows {
		user := wdl.row_user(&row)
		if output == .Json {
			if i > 0 {strings.write_byte(b, ',')}
			strings.write_string(b, `{"code":`)
			au.write_json_string(b, string(row.code[:]))
			strings.write_string(b, `,"expiresAt":`)
			// A used device has no end of its request left to report.
			if row.status == .Consumed {
				strings.write_string(b, "null")
			} else {
				strings.write_i64(b, row.expires_at)
			}
			strings.write_string(b, `,"id":`)
			au.write_json_string(b, string(row.id[:]))
			strings.write_string(b, `,"status":`)
			au.write_json_string(b, status_word(row.status))
			strings.write_string(b, `,"user":`)
			if user == "" {
				strings.write_string(b, "null")
			} else {
				au.write_json_string(b, user)
			}
			strings.write_byte(b, '}')
		} else {
			strings.write_string(b, string(row.id[:]))
			strings.write_byte(b, '\t')
			strings.write_string(b, string(row.code[:]))
			strings.write_byte(b, '\t')
			strings.write_string(b, status_word(row.status))
			strings.write_byte(b, '\t')
			strings.write_string(b, user)
			strings.write_byte(b, '\n')
		}
	}
	if output == .Json {
		strings.write_string(b, `],"truncated":`)
		strings.write_string(b, "true" if truncated else "false")
		strings.write_string(b, "}\n")
	}
}

@(private)
list_devices :: proc(store: ^wdl.Store, output: Output) -> int {
	list, err := wdl.devices(store, wdl.CLOCK_NOW)
	if err != .None {return fail(DEVICE_UNAVAILABLE, 1)}
	defer wdl.release_devices(&list)
	rows := wdl.listed(&list)
	// Reserved in full, so no write below can fail and cut the output short.
	b, alloc_err := strings.builder_make_len_cap(0, len(rows) * ROW_BYTES_MAX + 64)
	if alloc_err != nil {return fail(DEVICE_UNAVAILABLE, 1)}
	defer strings.builder_destroy(&b)
	render_devices(rows, list.truncated, output, &b)
	if !write_out(strings.to_string(b)) {return fail("writing the result failed", 1)}
	// JSON carries the flag itself.
	if list.truncated && output != .Json {_ = fail("more devices exist than are shown", 0)}
	return 0
}

// Report why a change did not commit. 0 means that it did.
@(private)
refusal :: proc(selection: wdl.Code_Selection, err: wd.Error) -> int {
	// The store's failure comes first: it leaves no selection to read.
	if err == .Store_Unavailable {return fail(DEVICE_UNAVAILABLE, 1)}
	if selection == .Several {return fail("more than one device shows this code, use the device ID", 1)}
	#partial switch err {
	case .None:
		return 0
	case .Expired:
		return fail(DEVICE_MISSING, 1)
	}
	return fail(DEVICE_UNAVAILABLE, 1)
}

// Print one committed change as "<verb> device <id>[ for <user>]". user has at
// most wd.USER_MAX bytes, so the line always fits.
@(private)
write_change :: proc(verb, id, user: string) -> bool {
	buffer: [256]u8
	b := strings.builder_from_bytes(buffer[:])
	strings.write_string(&b, verb)
	strings.write_string(&b, " device ")
	strings.write_string(&b, id)
	if user != "" {
		strings.write_string(&b, " for ")
		strings.write_string(&b, user)
	}
	strings.write_byte(&b, '\n')
	return write_out(strings.to_string(b))
}

// A code is selected and changed by the store under one write lock, so that the
// listing limit hides no second device with the same code. selector has the
// shape of a code or of an ID: run_device refused every other one.
@(private)
approve :: proc(store: ^wdl.Store, selector, user: string) -> int {
	id: [wd.TOKEN_LEN]u8
	selection: wdl.Code_Selection
	err: wd.Error
	if len(selector) == wd.CODE_LEN {
		id, selection, err = wdl.approve_code(store, selector, user, wdl.CLOCK_NOW)
	} else {
		copy(id[:], selector)
		err = wdl.approve_device(store, selector, user, wdl.CLOCK_NOW)
	}
	if code := refusal(selection, err); code != 0 {return code}
	if !write_change("Approved", string(id[:]), user) {return fail("the device was approved but writing the result failed", 1)}
	return 0
}

@(private)
revoke :: proc(store: ^wdl.Store, selector: string) -> int {
	id: [wd.TOKEN_LEN]u8
	selection: wdl.Code_Selection
	next: wd.Status
	err: wd.Error
	if len(selector) == wd.CODE_LEN {
		id, next, selection, err = wdl.withdraw_code(store, selector, wdl.CLOCK_NOW)
	} else {
		copy(id[:], selector)
		next, err = wdl.withdraw_device(store, selector, wdl.CLOCK_NOW)
	}
	if code := refusal(selection, err); code != 0 {return code}
	verb := "Refused" if next == .Cancelled else "Revoked"
	if !write_change(verb, string(id[:]), "") {return fail("the device was revoked but writing the result failed", 1)}
	return 0
}

// The device verbs. Returns the exit code.
@(private)
run_device :: proc(command: Command) -> int {
	root, present := os.lookup_env_alloc(DEVICE_ROOT_VARIABLE, context.allocator)
	defer delete(root)
	if !present || root == "" {return fail("NOKO_DEVICE_AUTH_ROOT is required", 2)}
	if !admitted_path(root, 1) {return fail("NOKO_DEVICE_AUTH_ROOT must be an absolute directory", 2)}
	if command.action != .Devices {
		if _, shape := match_device(nil, command.argument, false); shape == .Malformed {
			return fail("a device is its 8 character code or its 43 character ID", 2)
		}
	}
	// Stored names are trimmed, as for invite and revoke-user.
	user := au.trim_name(command.second)
	if command.action == .Approve_Device {
		accounts: Accounts
		if code := accounts_open(&accounts); code != 0 {return code}
		defer accounts_close(&accounts)
		if _, err := authlocal.find_enabled_user(&accounts.service, user); err != .None {return fail(error_message(err), 1)}
	}
	store, opened := wdl.attach(root)
	if opened != .None {return fail(DEVICE_UNAVAILABLE, 1)}
	defer wdl.close(store)
	#partial switch command.action {
	case .Devices:
		return list_devices(store, command.output)
	case .Approve_Device:
		return approve(store, command.argument, user)
	case .Revoke_Device:
		return revoke(store, command.argument)
	}
	return fail("invalid arguments", 2)
}
