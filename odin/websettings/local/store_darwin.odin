#+build darwin
package websettings_local

// The owner-only Hako SQLite store of settings keys and policy
// (docs/migration/noko-legacy-web-settings.md). Every operation pins the
// directory, takes its lock, revalidates the files and runs one immediate
// transaction. Decisions belong to odin/websettings. Only the SHA-256 digest of
// a token is stored.

import ws ".."
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"

Error :: enum u8 {
	None,
	Unsafe, // a path, owner, mode or identity check failed
	Busy,
	Corrupt,
	Unavailable,
}

// Injected failures for native tests. Production passes the zero value.
Fault :: enum u8 {
	None,
	Entropy,
	Lock,
	Corrupt,
	Commit,
}

// The identities seen at open. A replaced directory or database is refused.
Store :: struct {
	path:     [PATH_LIMIT]u8,
	path_len: int,
	dir, db:  Identity,
}

@(private)
APPLICATION_ID :: 0x4e4b5753
@(private)
SCHEMA_VERSION :: 1
@(private)
RANDOM_BYTES :: 32
@(private)
ID_RANDOM_BYTES :: 16
// Retries that keep ordinary tokens out of the plugin namespace.
@(private)
TOKEN_TRIES :: 8

@(private)
SCHEMA := [?]cstring {
	"CREATE TABLE settings_policy (singleton INTEGER PRIMARY KEY CHECK(singleton=1), version INTEGER NOT NULL CHECK(version=1), require_client_key INTEGER NOT NULL CHECK(require_client_key IN (0,1)), revision INTEGER NOT NULL CHECK(revision>=0)) STRICT",
	"CREATE TABLE api_keys (id BLOB PRIMARY KEY CHECK(length(id) BETWEEN 1 AND 64), name BLOB NOT NULL CHECK(length(name) BETWEEN 1 AND 200), purpose INTEGER NOT NULL CHECK(purpose IN (0,1)), worker_id BLOB CHECK(worker_id IS NULL OR length(worker_id) BETWEEN 1 AND 64), scope INTEGER NOT NULL CHECK(scope BETWEEN 0 AND 2), created_at INTEGER NOT NULL CHECK(created_at>=0), expires_at INTEGER CHECK(expires_at>0), revoked_at INTEGER CHECK(revoked_at>=0), activation INTEGER NOT NULL CHECK(activation BETWEEN 0 AND 2), digest BLOB NOT NULL UNIQUE CHECK(length(digest)=32)) STRICT",
}

@(private)
SELECT_KEYS :: "SELECT id, name, purpose, worker_id, scope, created_at, expires_at, revoked_at, activation, digest FROM api_keys ORDER BY rowid"

@(private)
Session :: struct {
	dir:    i32,
	db:     rawptr,
	in_txn: bool,
}

@(private)
close_session :: proc(s: ^Session) {
	if s.db != nil {
		if s.in_txn {_ = sql_run(s.db, "ROLLBACK")}
		_ = sqlite3_close(s.db)
		s.db = nil
	}
	if s.dir >= 0 {
		posix.close(posix.FD(s.dir)) // releases the lock
		s.dir = -1
	}
	s.in_txn = false
}

@(private)
store_path :: proc(store: ^Store) -> string {
	return string(store.path[:store.path_len])
}

// Check the database and journal by name.
@(private)
check_files :: proc(dir: i32, device: u64) -> (db: Identity, err: Error) {
	if _, clean := dir_contents(dir); !clean {return {}, .Unsafe}
	m, found, ok := named_meta(dir, DB_NAME)
	if !ok || !found {return {}, .Unavailable}
	if !private_file(m, device) {return {}, .Unsafe}
	journal, has_journal, journal_ok := named_meta(dir, JOURNAL_NAME)
	if !journal_ok {return {}, .Unavailable}
	if has_journal && !private_file(journal, device) {return {}, .Unsafe}
	fd := i32(posix.openat(posix.FD(dir), DB_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return {}, .Unsafe}
	defer posix.close(posix.FD(fd))
	opened, opened_ok := fd_meta(fd)
	if !opened_ok || opened.id != m.id || !acl_absent(fd) {return {}, .Unsafe}
	return m.id, .None
}

@(private)
journal_delete :: proc(db: rawptr) -> Error {
	stmt := sql_prepare(db, "PRAGMA journal_mode=DELETE", nil) or_return
	defer _ = sqlite3_finalize(stmt)
	if rc := sqlite3_step(stmt); rc != SQLITE_ROW {return sql_status(rc)}
	return .None
}

@(private)
open_database :: proc(s: ^Session, path: string, expected: Identity) -> Error {
	full: [PATH_LIMIT + len(DB_NAME) + 2]u8
	n := copy(full[:], path)
	n += copy(full[n:], "/")
	copy(full[n:], DB_NAME)
	if rc := sqlite3_open_v2(cstring(&full[0]), &s.db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil); rc != SQLITE_OK {
		if s.db != nil {_ = sqlite3_close(s.db)}
		s.db = nil
		return sql_status(rc)
	}
	// The name still refers to the file that was checked.
	m, found, ok := named_meta(s.dir, DB_NAME)
	if !ok || !found || m.id != expected {return .Unsafe}
	journal_delete(s.db) or_return
	for q in ([?]cstring{"PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON", "PRAGMA trusted_schema=OFF"}) {
		sql_run(s.db, q) or_return
	}
	return .None
}

@(private)
create_schema :: proc(db: rawptr) -> Error {
	sql_run(db, "BEGIN IMMEDIATE") or_return
	sql_run(db, "PRAGMA application_id=1313560403") or_return // APPLICATION_ID
	sql_run(db, "PRAGMA user_version=1") or_return // SCHEMA_VERSION
	for q in SCHEMA {sql_run(db, q) or_return}
	require: i64 = 1 if ws.REQUIRE_CLIENT_KEY_DEFAULT else 0
	sql_write_one(db, "INSERT INTO settings_policy VALUES (1, 1, ?1, 0)", {require}) or_return
	return sql_run(db, "COMMIT")
}

// Create the database inside a completely empty directory. A failure removes
// what this call created.
@(private)
initialize :: proc(s: ^Session, path: string) -> Error {
	if !create_database_file(s.dir) {return .Unavailable}
	m, found, ok := named_meta(s.dir, DB_NAME)
	err: Error = .Unavailable
	if ok && found {err = open_database(s, path, m.id)}
	if err == .None {
		err = create_schema(s.db)
		if err != .None {_ = sql_run(s.db, "ROLLBACK")}
	}
	if s.db != nil {
		_ = sqlite3_close(s.db)
		s.db = nil
	}
	if err != .None {_ = posix.unlinkat(posix.FD(s.dir), DB_NAME, {})}
	return err
}

// Pin, lock and validate the files, then open one immediate transaction.
@(private)
begin :: proc(s: ^Session, store: ^Store, fault: Fault, first: bool) -> Error {
	s^ = {dir = -1}
	path := store_path(store)
	dir, meta, ok := open_private_dir(path)
	if !ok {return .Unsafe}
	s.dir = dir
	if !first && meta.id != store.dir {return .Unsafe}
	if fault == .Lock || !lock_dir(s.dir) {return .Busy}
	if first {
		entries, clean := dir_contents(s.dir)
		if !clean {return .Unsafe}
		if entries == 0 {initialize(s, path) or_return}
	}
	db := check_files(s.dir, meta.id.device) or_return
	if !first && db != store.db {return .Unsafe}
	store.dir, store.db = meta.id, db
	open_database(s, path, db) or_return
	sql_run(s.db, "BEGIN IMMEDIATE") or_return
	s.in_txn = true
	return .None
}

@(private)
commit :: proc(s: ^Session, fault: Fault) -> Error {
	if fault == .Commit {return .Unavailable}
	sql_run(s.db, "COMMIT") or_return
	s.in_txn = false
	return .None
}

@(private)
read_key :: proc(stmt: rawptr, key: ^ws.Stored_Key) -> bool {
	r := &key.record
	id_len := column_blob(stmt, 0, r.id.bytes[:]) or_return
	r.id.len = id_len
	name_len := column_blob(stmt, 1, r.name.bytes[:]) or_return
	r.name.len = name_len
	purpose := column_number(stmt, 2, i64(max(ws.Purpose))) or_return
	worker_len := column_blob(stmt, 3, r.worker_id.bytes[:], true) or_return
	r.worker_id.len = worker_len
	scope := column_number(stmt, 4, i64(max(ws.Scope))) or_return
	r.created_at = column_number(stmt, 5) or_return
	expires, has_expires, expires_ok := column_optional(stmt, 6)
	revoked, has_revoked, revoked_ok := column_optional(stmt, 7)
	activation := column_number(stmt, 8, i64(max(ws.Activation))) or_return
	digest_len := column_blob(stmt, 9, key.digest[:]) or_return
	if !expires_ok || !revoked_ok || digest_len != ws.DIGEST_BYTES {return false}
	r.purpose, r.scope, r.activation = ws.Purpose(purpose), ws.Scope(scope), ws.Activation(activation)
	r.has_expires, r.expires_at = has_expires, expires
	r.has_revoked, r.revoked_at = has_revoked, revoked
	return ws.id_valid(ws.text_of(&r.id)) && ws.name_valid(ws.text_of(&r.name))
}

@(private)
load :: proc(db: rawptr, state: ^ws.State) -> Error {
	state^ = {}
	app := sql_scalar(db, "PRAGMA application_id") or_return
	version := sql_scalar(db, "PRAGMA user_version") or_return
	tables := sql_scalar(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('settings_policy','api_keys')") or_return
	strange := sql_scalar(db, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='table' AND name NOT IN ('settings_policy','api_keys'))") or_return
	if app != APPLICATION_ID || version != SCHEMA_VERSION || tables != 2 || strange != 0 {return .Corrupt}
	count := sql_scalar(db, "SELECT count(*) FROM api_keys") or_return
	if count < 0 || count > ws.MAX_KEYS {return .Corrupt}

	policy := sql_prepare(db, "SELECT require_client_key, revision FROM settings_policy WHERE singleton=1 AND version=1", nil) or_return
	defer _ = sqlite3_finalize(policy)
	if sqlite3_step(policy) != SQLITE_ROW {return .Corrupt}
	require, require_ok := column_number(policy, 0, 1)
	revision, revision_ok := column_number(policy, 1)
	if !require_ok || !revision_ok {return .Corrupt}
	state.require_client_key, state.revision = require == 1, u64(revision)

	keys := sql_prepare(db, SELECT_KEYS, nil) or_return
	defer _ = sqlite3_finalize(keys)
	for {
		rc := sqlite3_step(keys)
		if rc == SQLITE_DONE {break}
		if rc != SQLITE_ROW {return sql_status(rc)}
		if state.count >= ws.MAX_KEYS || !read_key(keys, &state.keys[state.count]) {return .Corrupt}
		state.count += 1
	}
	return state.count == int(count) ? Error.None : Error.Corrupt
}

@(private)
load_checked :: proc(s: ^Session, state: ^ws.State, fault: Fault) -> Error {
	if fault == .Corrupt {return .Corrupt}
	return load(s.db, state)
}

@(private)
save_policy :: proc(db: rawptr, state: ^ws.State) -> Error {
	require: i64 = 1 if state.require_client_key else 0
	return sql_write_one(
		db,
		"UPDATE settings_policy SET require_client_key=?1, revision=?2 WHERE singleton=1",
		{require, i64(state.revision)},
	)
}

// Validate an existing store or create one in an empty private directory. dir is
// the canonical spelling of a 0700 directory.
open :: proc(dir: string) -> (store: Store, err: Error) {
	if len(dir) > PATH_LIMIT {return {}, .Unsafe}
	store.path_len = copy(store.path[:], dir)
	s: Session
	defer close_session(&s)
	begin(&s, &store, .None, true) or_return
	state: ws.State
	load(s.db, &state) or_return
	commit(&s, .None) or_return
	return store, .None
}

read :: proc(store: ^Store, state: ^ws.State, fault := Fault.None) -> Error {
	s: Session
	defer close_session(&s)
	begin(&s, store, fault, false) or_return
	load_checked(&s, state, fault) or_return
	return commit(&s, fault)
}

@(private)
random_bytes :: proc(out: []u8) -> bool {
	fd := i32(posix.open("/dev/urandom", {.NOFOLLOW, .CLOEXEC}))
	if fd < 0 {return false}
	defer posix.close(posix.FD(fd))
	total := 0
	for total < len(out) {
		room := len(out) - total
		got := posix.read(posix.FD(fd), raw_data(out[total:]), uint(room))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got <= 0 {return false}
		total += int(got)
	}
	return true
}

// Unpadded URL-safe base64 of the random bytes after the token prefix.
@(private)
encode_token :: proc(raw: []u8, token: ^[ws.TOKEN_LEN]u8) {
	alphabet := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
	n := copy(token[:], ws.TOKEN_PREFIX)
	bits, have: u32
	for b in raw {
		bits = bits << 8 | u32(b)
		have += 8
		for have >= 6 {
			have -= 6
			token[n] = alphabet[(bits >> have) & 63]
			n += 1
		}
		bits &= (1 << have) - 1
	}
	if have > 0 {token[n] = alphabet[(bits << (6 - have)) & 63]}
}

@(private)
mint_token :: proc(token: ^[ws.TOKEN_LEN]u8) -> bool {
	raw: [RANDOM_BYTES]u8
	defer mem.zero_explicit(&raw, size_of(raw))
	for _ in 0 ..< TOKEN_TRIES {
		if !random_bytes(raw[:]) {return false}
		encode_token(raw[:], token)
		if ws.token_admitted(string(token[:])) {return true}
	}
	return false
}

@(private)
mint_id :: proc(out: ^[2 * ID_RANDOM_BYTES]u8) -> bool {
	raw: [ID_RANDOM_BYTES]u8
	if !random_bytes(raw[:]) {return false}
	digits := "0123456789abcdef"
	for b, i in raw {
		out[2 * i] = digits[b >> 4]
		out[2 * i + 1] = digits[b & 15]
	}
	return true
}

digest_of :: proc(token: []u8) -> (out: [ws.DIGEST_BYTES]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, token)
	sha2.final(&ctx, out[:])
	mem.zero_explicit(&ctx, size_of(ctx))
	return
}

@(private)
insert_key :: proc(db: rawptr, key: ^ws.Stored_Key) -> Error {
	r := &key.record
	worker: Arg
	if r.worker_id.len > 0 {worker = r.worker_id.bytes[:r.worker_id.len]}
	expires, revoked: Arg
	if r.has_expires {expires = r.expires_at}
	if r.has_revoked {revoked = r.revoked_at}
	return sql_write_one(
		db,
		"INSERT INTO api_keys VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
		{
			r.id.bytes[:r.id.len],
			r.name.bytes[:r.name.len],
			i64(r.purpose),
			worker,
			i64(r.scope),
			r.created_at,
			expires,
			revoked,
			i64(r.activation),
			key.digest[:],
		},
	)
}

// Issue one key. token receives the plaintext only when the code is Created and
// stays zero otherwise. The caller wipes it after rendering.
issue :: proc(
	store: ^Store,
	request: ws.Issue_Request,
	now: i64,
	token: ^[ws.TOKEN_LEN]u8,
	fault := Fault.None,
) -> (
	record: ws.Record,
	revision: u64,
	code: ws.Code,
) {
	code = .Unavailable
	defer if code != .Created {mem.zero_explicit(token, size_of(token^))}
	id: [2 * ID_RANDOM_BYTES]u8
	if fault == .Entropy || !mint_id(&id) || !mint_token(token) {return}
	digest := digest_of(token[:])

	s: Session
	defer close_session(&s)
	state: ws.State
	if begin(&s, store, fault, false) != .None || load_checked(&s, &state, fault) != .None {return}
	next, issued, decided := ws.decide_issue(state, request, now, string(id[:]), digest)
	if decided != .Created {
		code = decided
		return
	}
	if insert_key(s.db, &next.keys[next.count - 1]) != .None || save_policy(s.db, &next) != .None {return}
	if commit(&s, fault) != .None {return}
	return issued, next.revision, .Created
}

set_policy :: proc(store: ^Store, require: bool, fault := Fault.None) -> (revision: u64, code: ws.Code) {
	code = .Unavailable
	s: Session
	defer close_session(&s)
	state: ws.State
	if begin(&s, store, fault, false) != .None || load_checked(&s, &state, fault) != .None {return}
	next, decided := ws.decide_policy(state, require)
	if next.revision != state.revision && save_policy(s.db, &next) != .None {return}
	if commit(&s, fault) != .None {return}
	return next.revision, decided
}

revoke :: proc(
	store: ^Store,
	id: string,
	now: i64,
	fault := Fault.None,
) -> (
	record: ws.Record,
	revision: u64,
	code: ws.Code,
) {
	code = .Unavailable
	s: Session
	defer close_session(&s)
	state: ws.State
	if begin(&s, store, fault, false) != .None || load_checked(&s, &state, fault) != .None {return}
	next, revoked, decided := ws.decide_revoke(state, id, now)
	if next.revision != state.revision {
		key: ws.Text(ws.ID_MAX) = revoked.id
		if sql_write_one(
			   s.db,
			   "UPDATE api_keys SET revoked_at=?1, activation=?2 WHERE id=?3",
			   {revoked.revoked_at, i64(revoked.activation), key.bytes[:key.len]},
		   ) != .None || save_policy(s.db, &next) != .None {return}
	}
	if commit(&s, fault) != .None {return}
	return revoked, next.revision, decided
}
