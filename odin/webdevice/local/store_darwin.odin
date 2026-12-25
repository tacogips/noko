#+build darwin
// Package devicelocal is the durable Hako SQLite store of device
// authorizations (docs/migration/noko-legacy-web-auth-device.md). Decisions
// belong to odin/webdevice. Plaintext secrets and session tokens are never
// stored. An administrator approves or withdraws a device with `noko auth`
// (docs/migration/noko-device-approve.md). No HTTP route does. The server and
// that command open the same file, so every change runs in one write
// transaction.
package devicelocal

import wd ".."
import "core:encoding/base64"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"

DATABASE_NAME :: "device_auth.sqlite"
ORIGIN_MAX :: 256

// Passed as `now` to read the system clock only after the write lock is held, so
// that another process cannot commit a later second in between.
CLOCK_NOW :: min(i64)

@(private)
ROOT_MAX :: 900
@(private)
APPLICATION_ID :: 0x4e444556
@(private)
SCHEMA_VERSION :: 1
@(private)
SCHEMA_META :: "CREATE TABLE device_meta (id INTEGER PRIMARY KEY CHECK (id = 1), origin TEXT NOT NULL, last_now_sec INTEGER NOT NULL)"
@(private)
SCHEMA_DEVICES :: "CREATE TABLE devices (device_id TEXT PRIMARY KEY, secret_sha256 BLOB NOT NULL, code TEXT NOT NULL, created_at_sec INTEGER NOT NULL, expires_at_sec INTEGER NOT NULL, status INTEGER NOT NULL, user_name TEXT, revoked INTEGER NOT NULL DEFAULT 0)"
@(private)
SCHEMA_STARTS :: "CREATE TABLE device_starts (id INTEGER PRIMARY KEY AUTOINCREMENT, started_at_sec INTEGER NOT NULL)"

// One open store. Fields are private.
Store :: struct {
	db:        rawptr,
	policy:    wd.Policy,
	allocator: mem.Allocator,
}

// The one delivery of a new device. wipe_started clears it.
Started :: struct {
	id:     [wd.TOKEN_LEN]u8,
	secret: [wd.TOKEN_LEN]u8,
	code:   [wd.CODE_LEN]u8,
}

// The result of a poll. token and user are set only when authorized.
Polled :: struct {
	state:    wd.Poll_State,
	token:    [wd.TOKEN_LEN]u8,
	user:     [wd.USER_MAX]u8,
	user_len: int,
}

wipe_started :: proc(s: ^Started) {
	mem.zero_explicit(s, size_of(Started))
}

wipe_polled :: proc(p: ^Polled) {
	mem.zero_explicit(p, size_of(Polled))
}

polled_user :: proc(p: ^Polled) -> string {
	return string(p.user[:p.user_len])
}

// Open or create the store below an existing private directory and pin it to
// origin. A store pinned to another origin is refused.
open :: proc(root, origin: string, policy := wd.DEFAULT_POLICY, allocator := context.allocator) -> (^Store, wd.Error) {
	if len(origin) == 0 || len(origin) > ORIGIN_MAX {return nil, .Store_Unavailable}
	return open_store(root, origin, true, policy, allocator)
}

// Open an existing store without creating or pinning anything. This is the
// entry of the approval seam.
attach :: proc(root: string, policy := wd.DEFAULT_POLICY, allocator := context.allocator) -> (^Store, wd.Error) {
	return open_store(root, "", false, policy, allocator)
}

close :: proc(s: ^Store) {
	if s == nil {return}
	if s.db != nil {_ = sqlite3_close(s.db)}
	free(s, s.allocator)
}

@(private)
private_entry :: proc(fd: posix.FD, want: u32, single_link: bool) -> bool {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {return false}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	if mode != want || u32(st.st_uid) != u32(posix.geteuid()) {return false}
	return !single_link || st.st_nlink == 1
}

// The root must be a private directory of this user and the database a private
// single link file in it. The full database path is written into path.
@(private)
check_files :: proc(root: string, create: bool, path: []u8) -> bool {
	if len(root) < 2 || len(root) > ROOT_MAX || root[0] != '/' || strings.index_byte(root, 0) >= 0 {return false}
	n := copy(path, root)
	path[n] = 0
	dir := posix.open(cstring(raw_data(path)), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return false}
	defer posix.close(dir)
	if !private_entry(dir, 0o040700, false) {return false}
	fd := posix.openat(dir, DATABASE_NAME, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		if posix.errno() != .ENOENT || !create {return false}
		fd = posix.openat(dir, DATABASE_NAME, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		if fd < 0 {return false}
	}
	// Closed before SQLite opens the path so no descriptor of ours drops its locks.
	defer posix.close(fd)
	if !private_entry(fd, 0o100600, true) {return false}
	n += copy(path[n:], "/" + DATABASE_NAME)
	path[n] = 0
	return true
}

@(private)
open_store :: proc(root, origin: string, create: bool, policy: wd.Policy, allocator: mem.Allocator) -> (^Store, wd.Error) {
	if !wd.policy_valid(policy) {return nil, .Store_Unavailable}
	path: [ROOT_MAX + len(DATABASE_NAME) + 2]u8
	if !check_files(root, create, path[:]) {return nil, .Store_Unavailable}
	s, err := new(Store, allocator)
	if err != nil {return nil, .Store_Unavailable}
	s.allocator, s.policy = allocator, policy
	ready := false
	defer if !ready {close(s)}
	if sqlite3_open_v2(cstring(raw_data(path[:])), &s.db, SQLITE_OPEN_READWRITE, nil) != SQLITE_OK {return nil, .Store_Unavailable}
	if !harden(s.db) || !prepare_schema(s.db, origin, create) {return nil, .Store_Unavailable}
	ready = true
	return s, .None
}

@(private)
harden :: proc(db: rawptr) -> bool {
	if sqlite3_busy_timeout(db, BUSY_TIMEOUT_MS) != SQLITE_OK {return false}
	if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 1 {
		extension: i32
		if sqlite3_db_config(db, SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION, i32(0), &extension) != SQLITE_OK || extension != 0 {
			return false
		}
	}
	defensive: i32
	if sqlite3_db_config(db, SQLITE_DBCONFIG_DEFENSIVE, i32(1), &defensive) != SQLITE_OK || defensive != 1 {return false}
	_ = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, SQL_LENGTH_LIMIT)
	if sqlite3_limit(db, SQLITE_LIMIT_LENGTH, -1) != SQL_LENGTH_LIMIT {return false}
	return exec(db, "PRAGMA trusted_schema=OFF") && exec(db, "PRAGMA synchronous=FULL") && exec(db, "PRAGMA fullfsync=ON")
}

// Create the schema in an empty database or check the exact existing one.
@(private)
prepare_schema :: proc(db: rawptr, origin: string, create: bool) -> (ok: bool) {
	exec(db, "BEGIN IMMEDIATE") or_return
	defer if !ok {_ = exec(db, "ROLLBACK")}
	application := scalar(db, "PRAGMA application_id") or_return
	version := scalar(db, "PRAGMA user_version") or_return
	objects := scalar(db, "SELECT count(*) FROM sqlite_master") or_return
	if application == 0 && version == 0 && objects == 0 {
		if !create {return false}
		exec(db, SCHEMA_META) or_return
		exec(db, SCHEMA_DEVICES) or_return
		exec(db, SCHEMA_STARTS) or_return
		exec(db, "INSERT INTO device_meta(id, origin, last_now_sec) VALUES(1, ?1, 0)", origin) or_return
		// PRAGMA takes no bound values. These match APPLICATION_ID and SCHEMA_VERSION.
		exec(db, "PRAGMA application_id=1313097046") or_return
		exec(db, "PRAGMA user_version=1") or_return
		application = scalar(db, "PRAGMA application_id") or_return
		version = scalar(db, "PRAGMA user_version") or_return
	}
	if application != APPLICATION_ID || version != SCHEMA_VERSION {return false}
	exact := scalar(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND sql IN (?1, ?2, ?3)",
		string(SCHEMA_META), string(SCHEMA_DEVICES), string(SCHEMA_STARTS)) or_return
	others := scalar(db, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='index' AND sql IS NOT NULL) OR (type='table' AND name NOT IN ('device_meta','devices','device_starts','sqlite_sequence'))") or_return
	if exact != 3 || others != 0 {return false}
	if origin != "" {
		matching := scalar(db, "SELECT count(*) FROM device_meta WHERE id=1 AND origin=?1", origin) or_return
		if matching != 1 {return false}
	}
	exec(db, "COMMIT") or_return
	return true
}

// Start one write transaction and advance the clock watermark. A clock behind
// the watermark is refused and nothing changes.
@(private)
begin :: proc(s: ^Store, now: i64) -> (at: i64, ok: bool) {
	if s == nil || s.db == nil || !exec(s.db, "BEGIN IMMEDIATE") {return 0, false}
	current := now
	if now == CLOCK_NOW {current = time.time_to_unix(time.now())}
	last, found := scalar(s.db, "SELECT last_now_sec FROM device_meta WHERE id=1")
	if !found || !wd.clock_ok(last, current) || !exec(s.db, "UPDATE device_meta SET last_now_sec=?1 WHERE id=1", current) {
		rollback(s)
		return 0, false
	}
	return current, true
}

@(private)
rollback :: proc(s: ^Store) {
	_ = exec(s.db, "ROLLBACK")
}

// Commit the watermark and any change. A refusal is committed too because it
// wrote only the watermark.
@(private)
end :: proc(s: ^Store, decided: wd.Error) -> wd.Error {
	if !exec(s.db, "COMMIT") {
		rollback(s)
		return .Store_Unavailable
	}
	return decided
}

@(private)
abort :: proc(s: ^Store) -> wd.Error {
	rollback(s)
	return .Store_Unavailable
}

@(private)
Row :: struct {
	record:   wd.Record,
	code:     [wd.CODE_LEN]u8,
	user:     [wd.USER_MAX]u8,
	user_len: int,
}

// A missing device is found = false with ok = true. A damaged row is not ok.
@(private)
load :: proc(s: ^Store, id: string) -> (row: Row, found, ok: bool) {
	if !wd.valid_token(id) {return {}, false, true}
	stmt := prepare(s.db, "SELECT status, secret_sha256, expires_at_sec, revoked, code, user_name FROM devices WHERE device_id=?1", {id}) or_return
	defer finish(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return {}, false, true
	case SQLITE_ROW:
	case: return {}, false, false
	}
	status := column_int(stmt, 0) or_return
	if status < 0 || status > i64(max(wd.Status)) {return {}, false, false}
	row.record.status = wd.Status(status)
	digest_len := column_copy(stmt, 1, SQLITE_BLOB, row.record.digest[:]) or_return
	row.record.expires_at = column_int(stmt, 2) or_return
	revoked := column_int(stmt, 3) or_return
	row.record.revoked = revoked != 0
	code_len := column_copy(stmt, 4, SQLITE_TEXT, row.code[:]) or_return
	if digest_len != wd.DIGEST_BYTES || code_len != wd.CODE_LEN {return {}, false, false}
	// Only an approved device has a name.
	if sqlite3_column_type(stmt, 5) == SQLITE_TEXT {
		row.user_len = column_copy(stmt, 5, SQLITE_TEXT, row.user[:]) or_return
	}
	return row, true, true
}

@(private)
set_status :: proc(s: ^Store, id: string, status: wd.Status) -> bool {
	return exec(s.db, "UPDATE devices SET status=?1 WHERE device_id=?2", i64(status), id)
}

// Fill out from the OS generator. EINTR is retried and a short or empty read
// never passes as entropy.
@(private)
random_bytes :: proc(out: []u8) -> bool {
	fd := posix.open("/dev/urandom", {.NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false}
	defer posix.close(fd)
	total := 0
	for total < len(out) {
		room: int = len(out) - total
		got := posix.read(fd, raw_data(out[total:]), uint(room))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got <= 0 {return false}
		total += int(got)
	}
	return true
}

// 32 random bytes as unpadded base64url.
@(private)
new_token :: proc(out: ^[wd.TOKEN_LEN]u8, allocator: mem.Allocator) -> bool {
	random: [wd.TOKEN_BYTES]u8
	defer mem.zero_explicit(&random, size_of(random))
	if !random_bytes(random[:]) {return false}
	alphabet := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
	table: [64]u8
	copy(table[:], alphabet)
	text, err := base64.encode(random[:], table, allocator)
	if err != nil {return false}
	defer {
		mem.zero_explicit(raw_data(text), len(text))
		delete(text, allocator)
	}
	trimmed := strings.trim_right(text, "=")
	if len(trimmed) != wd.TOKEN_LEN {return false}
	copy(out[:], trimmed)
	return true
}

@(private)
new_device :: proc(out: ^Started, allocator: mem.Allocator) -> bool {
	source: [wd.TOKEN_LEN]u8
	defer mem.zero_explicit(&source, size_of(source))
	if !new_token(&out.id, allocator) || !new_token(&out.secret, allocator) || !new_token(&source, allocator) {return false}
	for i in 0 ..< wd.CODE_LEN {
		c := source[i]
		out.code[i] = c - ('a' - 'A') if c >= 'a' && c <= 'z' else c
	}
	return true
}

// Admit and record one new pending device.
start :: proc(s: ^Store, now: i64) -> (started: Started, err: wd.Error) {
	at, begun := begin(s, now)
	if !begun {return {}, .Store_Unavailable}
	p := s.policy
	if !exec(s.db, "DELETE FROM devices WHERE status IN (?1, ?2) AND expires_at_sec <= ?3", i64(wd.Status.Pending), i64(wd.Status.Authorized), at) ||
	   !exec(s.db, "DELETE FROM device_starts WHERE started_at_sec <= ?1", at - p.rate_window_seconds) {
		return {}, abort(s)
	}
	active, counted := scalar(s.db, "SELECT count(*) FROM devices WHERE status IN (?1, ?2) AND expires_at_sec > ?3", i64(wd.Status.Pending), i64(wd.Status.Authorized), at)
	recent, rated := scalar(s.db, "SELECT count(*) FROM device_starts")
	if !counted || !rated {return {}, abort(s)}
	decided := wd.decide_start(p, int(active), int(recent), at)
	if decided != .None {return {}, end(s, decided)}
	delivered := false
	defer if !delivered {wipe_started(&started)}
	if !new_device(&started, s.allocator) {return {}, abort(s)}
	digest := wd.hash_secret(string(started.secret[:]))
	if !exec(s.db, "INSERT INTO devices(device_id, secret_sha256, code, created_at_sec, expires_at_sec, status) VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
		   string(started.id[:]), Blob(digest[:]), string(started.code[:]), at, at + p.ttl_seconds, i64(wd.Status.Pending)) ||
	   !exec(s.db, "INSERT INTO device_starts(started_at_sec) VALUES(?1)", at) {
		return {}, abort(s)
	}
	if err = end(s, .None); err != .None {return {}, err}
	delivered = true
	return started, .None
}

// The confirmation code of a pending device.
info :: proc(s: ^Store, id: string, now: i64) -> (code: [wd.CODE_LEN]u8, err: wd.Error) {
	at, begun := begin(s, now)
	if !begun {return {}, .Store_Unavailable}
	row, found, ok := load(s, id)
	if !ok {return {}, abort(s)}
	decided := wd.decide_info(row.record, at) if found else wd.Error.Expired
	if err = end(s, decided); err != .None {return {}, err}
	return row.code, .None
}

approve_device :: proc(s: ^Store, id, user: string, now: i64) -> wd.Error {
	at, begun := begin(s, now)
	if !begun {return .Store_Unavailable}
	row, found, ok := load(s, id)
	if !ok {return abort(s)}
	decided := wd.decide_approve(row.record, user, at) if found else wd.Error.Expired
	if decided == .None && !exec(s.db, "UPDATE devices SET status=?1, user_name=?2 WHERE device_id=?3", i64(wd.Status.Authorized), user, id) {
		return abort(s)
	}
	return end(s, decided)
}

revoke_device :: proc(s: ^Store, id: string, now: i64) -> wd.Error {
	at, begun := begin(s, now)
	if !begun {return .Store_Unavailable}
	row, found, ok := load(s, id)
	if !ok {return abort(s)}
	decided := wd.decide_revoke(row.record, at) if found else wd.Error.Expired
	if decided == .None && !exec(s.db, "UPDATE devices SET revoked=1 WHERE device_id=?1", id) {
		return abort(s)
	}
	return end(s, decided)
}

// Records the session of an authorized device while its row is locked. `issue`
// runs before the device is used up. token, device_id and user are borrowed for
// the call.
Issuer :: struct {
	issue: proc(data: rawptr, token, device_id, user: string, now: i64) -> wd.Error,
	data:  rawptr, // lifetime: the caller of poll keeps it for the call
}

// Answer a poll. An authorized device is consumed in the same transaction that
// releases its token, so at most one caller ever receives one. The write lock
// is held while `issuer` stores the session in its own database. The lock order
// is always this store, then the sessions. A lost commit here leaves a session
// whose token nobody received, and the next poll replaces it.
poll :: proc(s: ^Store, id, secret: string, now: i64, issuer := Issuer{}) -> (result: Polled, err: wd.Error) {
	at, begun := begin(s, now)
	if !begun {return {}, .Store_Unavailable}
	row, found, ok := load(s, id)
	if !ok {return {}, abort(s)}
	if !found {return {}, end(s, .Expired)}
	next, state, decided := wd.decide_poll(row.record, secret, at)
	revoked := row.record.revoked
	out: Polled
	// Wiped after the return value is copied.
	defer wipe_polled(&out)
	if state == .Authorized {
		if row.user_len == 0 || !new_token(&out.token, s.allocator) {return {}, abort(s)}
		out.state = .Authorized
		out.user = row.user
		out.user_len = row.user_len
		if issuer.issue != nil {
			issued := issuer.issue(issuer.data, string(out.token[:]), id, polled_user(&out), at)
			next, revoked, decided = wd.decide_exchange(issued)
			if decided == .Store_Unavailable {return {}, abort(s)}
		}
	}
	if (next != row.record.status || revoked != row.record.revoked) && !set_record(s, id, next, revoked) {return {}, abort(s)}
	if failed := end(s, decided); failed != .None {return {}, failed}
	return out, .None
}

cancel :: proc(s: ^Store, id, secret: string, now: i64) -> wd.Error {
	at, begun := begin(s, now)
	if !begun {return .Store_Unavailable}
	row, found, ok := load(s, id)
	if !ok {return abort(s)}
	if !found {return end(s, .Expired)}
	next, decided := wd.decide_cancel(row.record, secret, at)
	if next != row.record.status && !set_status(s, id, next) {return abort(s)}
	return end(s, decided)
}

@(private)
set_record :: proc(s: ^Store, id: string, status: wd.Status, revoked: bool) -> bool {
	return exec(s.db, "UPDATE devices SET status=?1, revoked=?2 WHERE device_id=?3", i64(status), i64(revoked), id)
}
