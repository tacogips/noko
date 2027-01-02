#+build darwin
package devicelocal

// What an administrator reads, approves and withdraws. Approval by ID is
// approve_device in store_darwin.odin.

import wd ".."
import "core:mem"

// The most rows one listing holds.
DEVICE_ROWS_MAX :: 1024
// A used device is listed while its session can still be valid: the session
// life after the latest second its request can be polled.
USED_LIST_SECONDS :: 28800 + 300

// One listed device. The text is held inline and the row owns nothing.
Device_Row :: struct {
	id:         [wd.TOKEN_LEN]u8,
	code:       [wd.CODE_LEN]u8,
	status:     wd.Status,
	expires_at: i64,
	user:       [wd.USER_MAX]u8,
	user_len:   int,
}

// Release with release_devices.
Device_List :: struct {
	buffer:    []Device_Row, // owned
	count:     int,
	truncated: bool,
	allocator: mem.Allocator,
}

// The filled rows, borrowed from the list.
listed :: proc(l: ^Device_List) -> []Device_Row {return l.buffer[:l.count]}

// Free the buffer and clear the list.
release_devices :: proc(l: ^Device_List) {
	delete(l.buffer, l.allocator)
	l^ = {}
}

// The approved user, borrowed from the row. Empty while waiting.
row_user :: proc(r: ^Device_Row) -> string {return string(r.user[:r.user_len])}

// The listed rows newest first. Each branch reads its own index and keeps at
// most the limit, so only rows that can be listed are visited.
@(private)
LIST_DEVICES :: "SELECT device_id, code, status, expires_at_sec, user_name FROM (" +
	"SELECT * FROM (SELECT device_id, code, status, expires_at_sec, user_name, created_at_sec FROM devices INDEXED BY devices_by_status WHERE status IN (0, 1) AND expires_at_sec > ?1 AND revoked = 0 ORDER BY created_at_sec DESC, device_id LIMIT ?3)" +
	" UNION ALL " +
	"SELECT * FROM (SELECT device_id, code, status, expires_at_sec, user_name, created_at_sec FROM devices INDEXED BY devices_used WHERE status = 2 AND revoked = 0 AND user_name IS NOT NULL AND created_at_sec > ?2 ORDER BY created_at_sec DESC, device_id LIMIT ?3)" +
	") ORDER BY created_at_sec DESC, device_id LIMIT ?3"

// The live open devices and the recently used ones that are not revoked, newest
// first. The buffer is allocated before the transaction starts.
devices :: proc(s: ^Store, now: i64, limit := DEVICE_ROWS_MAX, allocator := context.allocator) -> (list: Device_List, err: wd.Error) {
	if limit < 1 || limit > DEVICE_ROWS_MAX {return {}, .Invalid_Request}
	buffer, alloc_err := make([]Device_Row, limit, allocator)
	if alloc_err != nil || len(buffer) != limit {return {}, .Store_Unavailable}
	out := Device_List{buffer = buffer, allocator = allocator}
	delivered := false
	defer if !delivered {release_devices(&out)}
	at, begun := begin(s, now)
	if !begun {return {}, .Store_Unavailable}
	if !read_rows(s, at, &out) {return {}, abort(s)}
	if failed := end(s, .None); failed != .None {return {}, failed}
	delivered = true
	return out, .None
}

@(private)
read_rows :: proc(s: ^Store, at: i64, out: ^Device_List) -> bool {
	stmt := prepare(s.db, LIST_DEVICES, {at, at - USED_LIST_SECONDS, i64(len(out.buffer)) + 1}) or_return
	defer finish(stmt)
	for {
		switch sqlite3_step(stmt) {
		case SQLITE_DONE: return true
		case SQLITE_ROW:
		case: return false
		}
		if out.count == len(out.buffer) {
			out.truncated = true
			return true
		}
		row := &out.buffer[out.count]
		id_len := column_copy(stmt, 0, SQLITE_TEXT, row.id[:]) or_return
		code_len := column_copy(stmt, 1, SQLITE_TEXT, row.code[:]) or_return
		status := column_int(stmt, 2) or_return
		if id_len != wd.TOKEN_LEN || code_len != wd.CODE_LEN || status < 0 || status > i64(max(wd.Status)) {return false}
		row.status = wd.Status(status)
		row.expires_at = column_int(stmt, 3) or_return
		if sqlite3_column_type(stmt, 4) == SQLITE_TEXT {row.user_len = column_copy(stmt, 4, SQLITE_TEXT, row.user[:]) or_return}
		out.count += 1
	}
}

// Refuse, revoke or sign out one device as webdevice.decide_withdraw says.
// next is the status that was stored.
withdraw_device :: proc(s: ^Store, id: string, now: i64) -> (next: wd.Status, err: wd.Error) {
	at, begun := begin(s, now)
	if !begun {return {}, .Store_Unavailable}
	status, decided, ok := withdraw_row(s, id, at)
	if !ok {return {}, abort(s)}
	if failed := end(s, decided); failed != .None {return {}, failed}
	return status, .None
}

@(private)
withdraw_row :: proc(s: ^Store, id: string, at: i64) -> (next: wd.Status, decided: wd.Error, ok: bool) {
	row, found := load(s, id) or_return
	if !found {return {}, .Expired, true}
	status, revoked, refused := wd.decide_withdraw(row.record, at)
	if refused == .None {
		set_record(s, id, status, revoked) or_return
	}
	return status, refused, true
}

// How many live devices showed a code. The zero value selects nothing.
Code_Selection :: enum u8 {
	None,
	One,
	Several,
}

// The unexpired, unrevoked devices that show a code. Only live rows are visited,
// and two are enough to call the code ambiguous.
@(private)
CODE_MATCHES :: "SELECT device_id FROM devices INDEXED BY devices_by_status WHERE status IN (?1, ?2) AND expires_at_sec > ?3 AND revoked = 0 AND code = ?4 LIMIT 2"

// A code as it is stored: stored codes have no lower case ASCII letter.
@(private)
folded_code :: proc(code: string) -> (folded: [wd.CODE_LEN]u8, ok: bool) {
	if len(code) != wd.CODE_LEN {return {}, false}
	for i in 0 ..< wd.CODE_LEN {
		c := code[i]
		folded[i] = c - ('a' - 'A') if c >= 'a' && c <= 'z' else c
	}
	return folded, true
}

// The one device that shows code and is Pending or in status other. id is set
// only for One.
@(private)
select_code :: proc(s: ^Store, code: []u8, other: wd.Status, at: i64) -> (id: [wd.TOKEN_LEN]u8, selection: Code_Selection, ok: bool) {
	stmt := prepare(s.db, CODE_MATCHES, {i64(wd.Status.Pending), i64(other), at, string(code)}) or_return
	defer finish(stmt)
	first: [wd.TOKEN_LEN]u8
	for {
		switch sqlite3_step(stmt) {
		case SQLITE_DONE:
			if selection == .One {id = first}
			return id, selection, true
		case SQLITE_ROW:
		case: return {}, .None, false
		}
		if selection != .None {return {}, .Several, true}
		length := column_copy(stmt, 0, SQLITE_TEXT, first[:]) or_return
		if length != wd.TOKEN_LEN {return {}, .None, false}
		selection = .One
	}
}

// Approve the one waiting device that shows code, in either letter case. It is
// found and changed under one write lock and one clock reading. id is set only
// when the approval was committed. No match is Expired and several are
// Invalid_Request, with selection telling them from a bad code or user.
approve_code :: proc(s: ^Store, code, user: string, now: i64) -> (id: [wd.TOKEN_LEN]u8, selection: Code_Selection, err: wd.Error) {
	folded, shaped := folded_code(code)
	if !shaped {return {}, .None, .Invalid_Request}
	at, begun := begin(s, now)
	if !begun {return {}, .None, .Store_Unavailable}
	found, count, ok := select_code(s, folded[:], .Pending, at)
	if !ok {return {}, .None, abort(s)}
	if count != .One {return {}, count, end(s, .Expired if count == .None else .Invalid_Request)}
	decided, stored := approve_row(s, string(found[:]), user, at)
	if !stored {return {}, .None, abort(s)}
	if failed := end(s, decided); failed != .None {return {}, count, failed}
	return found, count, .None
}

// As approve_code, for withdrawal of a waiting or approved device. A used device
// is signed out by its ID only. next is the status that was stored.
withdraw_code :: proc(s: ^Store, code: string, now: i64) -> (id: [wd.TOKEN_LEN]u8, next: wd.Status, selection: Code_Selection, err: wd.Error) {
	folded, shaped := folded_code(code)
	if !shaped {return {}, {}, .None, .Invalid_Request}
	at, begun := begin(s, now)
	if !begun {return {}, {}, .None, .Store_Unavailable}
	found, count, ok := select_code(s, folded[:], .Authorized, at)
	if !ok {return {}, {}, .None, abort(s)}
	if count != .One {return {}, {}, count, end(s, .Expired if count == .None else .Invalid_Request)}
	status, decided, stored := withdraw_row(s, string(found[:]), at)
	if !stored {return {}, {}, .None, abort(s)}
	if failed := end(s, decided); failed != .None {return {}, {}, count, failed}
	return found, status, count, .None
}

// Whether a token once released for this device may still sign in. ok is false
// when the store cannot answer. Takes no write lock.
signed_in :: proc(s: ^Store, id: string) -> (active, ok: bool) {
	if s == nil || s.db == nil {return false, false}
	if !wd.valid_token(id) {return false, true}
	count := scalar(s.db, "SELECT count(*) FROM devices WHERE device_id=?1 AND status=2 AND revoked=0 AND user_name IS NOT NULL", id) or_return
	return count == 1, true
}
