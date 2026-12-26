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
import "../../sqlitefile"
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

// The only indexes of the store. Every start and listing names them, so a
// store without them answers nothing. Ended devices stay in the table and are
// never visited: live rows are found by status and expiry, recently used ones in
// listing order.
@(private)
INDEX_STATUS :: "CREATE INDEX devices_by_status ON devices(status, expires_at_sec)"
@(private)
INDEX_USED :: "CREATE INDEX devices_used ON devices(created_at_sec DESC, device_id) WHERE status = 2 AND revoked = 0 AND user_name IS NOT NULL"

// The two device statements of a new request: forget the expired open ones,
// then count the live open ones.
@(private)
START_EXPIRE :: "DELETE FROM devices INDEXED BY devices_by_status WHERE status IN (?1, ?2) AND expires_at_sec <= ?3"
@(private)
START_ACTIVE :: "SELECT count(*) FROM devices INDEXED BY devices_by_status WHERE status IN (?1, ?2) AND expires_at_sec > ?3"

// One open store. Fields are private.
Store :: struct {
	db:        rawptr,
	policy:    wd.Policy,
	allocator: mem.Allocator,
	no_wait:   bool, // a change gives up at once instead of waiting for a writer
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

// A server answers many connections on one thread, so it must not sleep on
// another writer: from now on a contended change is Store_Unavailable at once.
// Waiting at commit is unchanged, as a decided change is never retried.
refuse_contention :: proc(s: ^Store) {
	s.no_wait = true
}

close :: proc(s: ^Store) {
	if s == nil {return}
	if s.db != nil {_ = sqlite3_close(s.db)}
	free(s, s.allocator)
}

when ODIN_TEST {
	// A test changes the name around the SQLite open, and stops an upgrade
	// between its two indexes. No product build has these.
	@(private, thread_local)
	before_open, after_open: proc()
	@(private, thread_local)
	fail_upgrade: bool
}

// The private directory held open across one SQLite open, and the database leaf
// admitted below it.
@(private)
Admitted :: struct {
	dir:  posix.FD,
	leaf: sqlitefile.Leaf,
}

// A directory of this user with mode 0700.
@(private)
private_directory :: proc(st: posix.stat_t) -> bool {
	return u32(transmute(posix._mode_t)st.st_mode) == 0o040700 && u32(st.st_uid) == u32(posix.geteuid())
}

// The root must be a private directory of this user and the database a private
// single link file in it. The database is created when create asks for it, and
// an existing one is never opened here: closing a descriptor of ours would drop
// the locks another connection of this process holds. The full database path is
// written into path. The caller closes the directory when ok.
@(private)
admit_files :: proc(root: string, create: bool, path: []u8) -> (admitted: Admitted, ok: bool) {
	if len(root) < 2 || len(root) > ROOT_MAX || root[0] != '/' || strings.index_byte(root, 0) >= 0 {return {}, false}
	n := copy(path, root)
	path[n] = 0
	dir := posix.open(cstring(raw_data(path)), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return {}, false}
	st: posix.stat_t
	if posix.fstat(dir, &st) != .OK || !private_directory(st) {
		posix.close(dir)
		return {}, false
	}
	leaf, admission := sqlitefile.admit(dir, DATABASE_NAME, create)
	if admission != .Admitted {
		posix.close(dir)
		return {}, false
	}
	n += copy(path[n:], "/" + DATABASE_NAME)
	path[n] = 0
	return {dir, leaf}, true
}

// SQLite opened by path: before any SQL it must hold the admitted file, and the
// root and the name must still lead to it.
@(private)
holds_admitted :: proc(db: rawptr, root: string, admitted: Admitted) -> bool {
	if !sqlitefile.opened_file_is(db, admitted.leaf.device, admitted.leaf.inode) {return false}
	name: [ROOT_MAX + 1]u8
	copy(name[:ROOT_MAX], root)
	held, named, st: posix.stat_t
	if posix.fstat(admitted.dir, &held) != .OK || posix.lstat(cstring(&name[0]), &named) != .OK {return false}
	if !private_directory(named) || named.st_dev != held.st_dev || named.st_ino != held.st_ino {return false}
	if posix.fstatat(admitted.dir, DATABASE_NAME, &st, {.SYMLINK_NOFOLLOW}) != .OK || !sqlitefile.private_file(st) {
		return false
	}
	return sqlitefile.Leaf{u64(st.st_dev), u64(st.st_ino)} == admitted.leaf
}

@(private)
open_store :: proc(root, origin: string, create: bool, policy: wd.Policy, allocator: mem.Allocator) -> (^Store, wd.Error) {
	if !wd.policy_valid(policy) {return nil, .Store_Unavailable}
	path: [ROOT_MAX + len(DATABASE_NAME) + 2]u8
	admitted, ok := admit_files(root, create, path[:])
	if !ok {return nil, .Store_Unavailable}
	defer posix.close(admitted.dir)
	s, err := new(Store, allocator)
	if err != nil {return nil, .Store_Unavailable}
	s.allocator, s.policy = allocator, policy
	ready := false
	defer if !ready {close(s)}
	when ODIN_TEST {if before_open != nil {before_open()}}
	rc := sqlite3_open_v2(cstring(raw_data(path[:])), &s.db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, sqlitefile.VFS)
	when ODIN_TEST {if after_open != nil {after_open()}}
	if rc != SQLITE_OK || !holds_admitted(s.db, root, admitted) {return nil, .Store_Unavailable}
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

// The one metadata row must hold a TEXT origin of 1 to ORIGIN_MAX bytes, equal
// to origin when the caller expects one. Nothing is written.
@(private)
pinned :: proc(db: rawptr, origin: string) -> bool {
	stmt := prepare(db, "SELECT origin FROM device_meta WHERE id=1", nil) or_return
	defer finish(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {return false}
	stored: [ORIGIN_MAX]u8
	length := column_copy(stmt, 0, SQLITE_TEXT, stored[:]) or_return
	if length == 0 || sqlite3_step(stmt) != SQLITE_DONE {return false}
	return origin == "" || string(stored[:length]) == origin
}

// Create the schema in an empty database or check the exact existing one. A
// pinned store made before the indexes gains both in the same transaction; a
// missing or damaged pin, any other object, definition or partial set refuses it.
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
	others := scalar(db, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='index' AND sql IS NOT NULL AND sql NOT IN (?1, ?2)) OR (type='table' AND name NOT IN ('device_meta','devices','device_starts','sqlite_sequence'))",
		string(INDEX_STATUS), string(INDEX_USED)) or_return
	if exact != 3 || others != 0 {return false}
	pinned(db, origin) or_return
	indexed := scalar(db, "SELECT count(*) FROM sqlite_master WHERE type='index' AND sql IN (?1, ?2)", string(INDEX_STATUS), string(INDEX_USED)) or_return
	switch indexed {
	case 0:
		exec(db, INDEX_STATUS) or_return
		when ODIN_TEST {if fail_upgrade {return false}}
		exec(db, INDEX_USED) or_return
	case 2:
	case:
		return false
	}
	exec(db, "COMMIT") or_return
	return true
}

// BEGIN IMMEDIATE under the store's waiting policy. The normal busy timeout is
// back before anything else runs, or the transaction is given up.
@(private)
take_writer :: proc(s: ^Store) -> bool {
	if !s.no_wait {return exec(s.db, "BEGIN IMMEDIATE")}
	if sqlite3_busy_timeout(s.db, 0) != SQLITE_OK {return false}
	taken := exec(s.db, "BEGIN IMMEDIATE")
	restored := sqlite3_busy_timeout(s.db, BUSY_TIMEOUT_MS) == SQLITE_OK
	if taken && !restored {rollback(s)}
	return taken && restored
}

// Start one write transaction and advance the clock watermark. A clock behind
// the watermark is refused and nothing changes.
@(private)
begin :: proc(s: ^Store, now: i64) -> (at: i64, ok: bool) {
	if s == nil || s.db == nil || !take_writer(s) {return 0, false}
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
	if !exec(s.db, START_EXPIRE, i64(wd.Status.Pending), i64(wd.Status.Authorized), at) ||
	   !exec(s.db, "DELETE FROM device_starts WHERE started_at_sec <= ?1", at - p.rate_window_seconds) {
		return {}, abort(s)
	}
	active, counted := scalar(s.db, START_ACTIVE, i64(wd.Status.Pending), i64(wd.Status.Authorized), at)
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
	decided, ok := approve_row(s, id, user, at)
	if !ok {return abort(s)}
	return end(s, decided)
}

// Decide and record one approval inside the open transaction. ok is false when
// the store failed and the transaction must be given up.
@(private)
approve_row :: proc(s: ^Store, id, user: string, at: i64) -> (decided: wd.Error, ok: bool) {
	row, found := load(s, id) or_return
	decided = wd.decide_approve(row.record, user, at) if found else wd.Error.Expired
	if decided == .None {
		exec(s.db, "UPDATE devices SET status=?1, user_name=?2 WHERE device_id=?3", i64(wd.Status.Authorized), user, id) or_return
	}
	return decided, true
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
