#+build darwin
package recordsowner

import records ".."
import "core:mem"
import "core:sys/posix"
import "core:time"
import "core:fmt"
import "core:unicode/utf8"

SCHEMA_META :: "CREATE TABLE meta (id INTEGER PRIMARY KEY CHECK(id=1), principal BLOB NOT NULL CHECK(length(principal) BETWEEN 1 AND 128)) STRICT"
SCHEMA_STREAMS :: "CREATE TABLE streams (scope BLOB NOT NULL CHECK(length(scope) BETWEEN 1 AND 512), kind INTEGER NOT NULL CHECK(kind IN (0,1)), key BLOB NOT NULL CHECK(length(key) BETWEEN 1 AND 1024), revision INTEGER NOT NULL CHECK(revision>0), live INTEGER NOT NULL CHECK(live IN (0,1)), value BLOB NOT NULL CHECK((live=1 AND length(value) BETWEEN 1 AND 1000000) OR (live=0 AND length(value)=0)), created TEXT NOT NULL CHECK(length(created) BETWEEN 1 AND 64), updated TEXT NOT NULL CHECK(length(updated) BETWEEN 1 AND 64), PRIMARY KEY(scope, kind, key)) STRICT"

@(private)
Identity :: struct {
	device: i32,
	inode:  u64,
}

@(private)
Chan :: struct {
	workflow: string,
	shared:   []string,
	allowed:  Permissions,
}

// One open owner. Fields are private. The directory and lock descriptors and
// the database handle are released by close, and by every failed open.
Owner :: struct {
	allocator: mem.Allocator,
	root:      string,
	root_c:    cstring,
	principal: string,
	channels:  []Chan,
	dir:       posix.FD,
	lock:      posix.FD,
	dir_id:    Identity,
	db:        rawptr,
	in_txn:    bool,
	create:    bool,
	pin:       Pin,
	wait_ms:   int,
	clock:     Clock,
	guard:     Guard,
}

@(private)
sys_mode :: proc(st: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode)
}

@(private)
dup_string :: proc(s: string, allocator: mem.Allocator) -> (string, bool) {
	if len(s) == 0 {
		return "", true
	}
	buf, err := make([]u8, len(s), allocator)
	if err != nil {
		return "", false
	}
	copy(buf, s)
	return string(buf), true
}

@(private)
dup_cstring :: proc(s: string, allocator: mem.Allocator) -> (cstring, bool) {
	buf, err := make([]u8, len(s) + 1, allocator)
	if err != nil {
		return nil, false
	}
	copy(buf, s)
	return cstring(raw_data(buf)), true
}

@(private)
valid_text :: proc(s: string) -> bool {
	return utf8.valid_string(s)
}

// The canonical absolute form of a path with every link resolved, or the
// empty string. The buffer is the caller's.
@(private)
canonical :: proc(path: cstring, buf: ^[1100]u8) -> string {
	if c_realpath(path, raw_data(buf[:])) == nil {
		return ""
	}
	return string(cstring(raw_data(buf[:])))
}

@(private)
system_clock :: proc() -> string {
	now := time.now()
	y, mo, d := time.date(now)
	h, mi, s := time.clock(now)
	return fmt.tprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, int(mo), d, h, mi, s)
}

// Check the trusted channel table and copy it into the owner allocator.
@(private)
copy_channels :: proc(o: ^Owner, channels: []Channel) -> Error {
	if len(channels) < 1 || len(channels) > MAX_CHANNELS {
		return .Invalid
	}
	table, terr := make([]Chan, len(channels), o.allocator)
	if terr != nil {
		return .Resource
	}
	o.channels = table
	for c, i in channels {
		if !records.valid_scope(c.workflow) || !valid_text(c.workflow) || len(c.shared) > MAX_SHARED {
			return .Invalid
		}
		w, ok := dup_string(c.workflow, o.allocator)
		if !ok {
			return .Resource
		}
		o.channels[i].workflow = w
		o.channels[i].allowed = c.allowed
		shared, serr := make([]string, len(c.shared), o.allocator)
		if serr != nil {
			return .Resource
		}
		o.channels[i].shared = shared
		for s, j in c.shared {
			if !records.valid_scope(s) || !valid_text(s) {
				return .Invalid
			}
			v, vok := dup_string(s, o.allocator)
			if !vok {
				return .Resource
			}
			o.channels[i].shared[j] = v
		}
	}
	return .None
}

// A trusted root is an absolute path made of plain components.
@(private)
plain_root :: proc(root: string) -> bool {
	if len(root) < 2 || len(root) > MAX_ROOT || root[0] != '/' || root[len(root) - 1] == '/' {
		return false
	}
	start := 1
	for i := 1; i <= len(root); i += 1 {
		if i < len(root) && root[i] != '/' {
			if root[i] == 0 {
				return false
			}
			continue
		}
		part := root[start:i]
		if len(part) == 0 || part == "." || part == ".." {
			return false
		}
		start = i + 1
	}
	return true
}

// Open the private store of one principal. root is the canonical private
// directory chosen by the trusted host. The exclusive lock is taken before
// the database file is touched, so a second owner fails before recovery.
open :: proc(root, principal: string, channels: []Channel, cfg: Config) -> (o: ^Owner, err: Error) {
	allocator := cfg.allocator
	if allocator.procedure == nil {
		allocator = context.allocator
	}
	if len(principal) < 1 || len(principal) > MAX_PRINCIPAL || !valid_text(principal) || !plain_root(root) {
		return nil, .Invalid
	}
	fresh, aerr := new(Owner, allocator)
	if aerr != nil {
		return nil, .Resource
	}
	fresh.allocator = allocator
	fresh.dir, fresh.lock = -1, -1
	fresh.create = cfg.create
	fresh.pin = cfg.pin
	fresh.wait_ms = cfg.wait_ms if cfg.wait_ms > 0 else DEFAULT_WAIT_MS
	fresh.clock = cfg.clock if cfg.clock != nil else system_clock
	defer if err != .None {
		close(fresh)
	}
	ok1, ok2: bool
	fresh.root_c, ok1 = dup_cstring(root, allocator)
	if ok1 {
		// root aliases the single copy that root_c owns.
		fresh.root = string(fresh.root_c)
	}
	fresh.principal, ok2 = dup_string(principal, allocator)
	if !ok1 || !ok2 {
		return nil, .Resource
	}
	if e := copy_channels(fresh, channels); e != .None {
		return nil, e
	}
	if e := pin_directory(fresh); e != .None {
		return nil, e
	}
	if e := take_lock(fresh); e != .None {
		return nil, e
	}
	if e := open_database(fresh); e != .None {
		return nil, e
	}
	return fresh, .None
}

// Release everything. Uncommitted work rolls back, the database closes, then
// the lock and the directory are released. Safe after a partial open.
close :: proc(o: ^Owner) {
	if o == nil {
		return
	}
	drop_database(o)
	if o.lock >= 0 {
		posix.close(o.lock)
		o.lock = -1
	}
	if o.dir >= 0 {
		posix.close(o.dir)
		o.dir = -1
	}
	allocator := o.allocator
	if o.root_c != nil {
		delete(([^]u8)(rawptr(o.root_c))[:len(o.root) + 1], allocator)
	}
	delete(o.principal, allocator)
	for c in o.channels {
		delete(c.workflow, allocator)
		for s in c.shared {
			delete(s, allocator)
		}
		delete(c.shared, allocator)
	}
	delete(o.channels, allocator)
	free(o, allocator)
}

@(private)
drop_database :: proc(o: ^Owner) {
	if o.db != nil {
		if o.in_txn {
			_ = exec(o.db, "ROLLBACK")
			o.in_txn = false
		}
		_ = sqlite3_close(o.db)
		o.db = nil
	}
}

// Hold the directory by descriptor and pin its device and inode. The root
// must already be canonical, owned by the caller and exactly 0700.
@(private)
pin_directory :: proc(o: ^Owner) -> Error {
	buf: [1100]u8
	resolved := canonical(o.root_c, &buf)
	if len(resolved) == 0 {
		return .Not_Found if posix.errno() == .ENOENT else .Unsafe
	}
	if resolved != o.root {
		return .Unsafe
	}
	o.dir = posix.open(o.root_c, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if o.dir < 0 {
		return .Not_Found if posix.errno() == .ENOENT else .Unsafe
	}
	st: posix.stat_t
	if posix.fstat(o.dir, &st) != .OK {
		return .Io
	}
	if sys_mode(st) != 0o040700 || u32(st.st_uid) != u32(posix.geteuid()) {
		return .Unsafe
	}
	o.dir_id = Identity{i32(st.st_dev), u64(st.st_ino)}
	// The actual descriptor must be the directory the host holds. This runs
	// before the lock, the database or any write.
	if o.pin.set && (o.pin.device != o.dir_id.device || o.pin.inode != o.dir_id.inode) {
		return .Unsafe
	}
	return .None
}

// The name still leads to the pinned directory.
@(private)
verify_directory :: proc(o: ^Owner) -> Error {
	st: posix.stat_t
	if posix.stat(o.root_c, &st) != .OK {
		return .Unsafe
	}
	if (Identity{i32(st.st_dev), u64(st.st_ino)}) != o.dir_id {
		return .Unsafe
	}
	return .None
}

// Open or create the fixed lock file and take the exclusive process lock.
@(private)
take_lock :: proc(o: ^Owner) -> Error {
	fd := posix.openat(o.dir, LOCK_NAME, {.RDWR, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {
		if posix.errno() != .ENOENT {
			return .Unsafe
		}
		if !o.create {
			return .Not_Found
		}
		fd = posix.openat(o.dir, LOCK_NAME, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		if fd < 0 {
			return .Unsafe
		}
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		posix.close(fd)
		return .Io
	}
	if sys_mode(st) != 0o100600 || u32(st.st_uid) != u32(posix.geteuid()) || st.st_nlink != 1 {
		posix.close(fd)
		return .Unsafe
	}
	if c_flock(i32(fd), LOCK_EX_NB) != 0 {
		posix.close(fd)
		return .In_Use
	}
	// The name must still be this locked file.
	named: posix.stat_t
	if posix.fstatat(o.dir, LOCK_NAME, &named, {.SYMLINK_NOFOLLOW}) != .OK || named.st_ino != st.st_ino || named.st_dev != st.st_dev {
		posix.close(fd)
		return .Unsafe
	}
	o.lock = fd
	return .None
}

// A sibling that must not exist, or must be a private single link file.
@(private)
check_sibling :: proc(o: ^Owner, name: cstring, may_exist: bool) -> Error {
	st: posix.stat_t
	if posix.fstatat(o.dir, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return .None if posix.errno() == .ENOENT else .Unsafe
	}
	if !may_exist {
		return .Unsafe
	}
	if sys_mode(st) != 0o100600 || u32(st.st_uid) != u32(posix.geteuid()) || st.st_nlink != 1 {
		return .Unsafe
	}
	return .None
}

// Check or create the fixed database file and return its identity.
@(private)
check_file :: proc(o: ^Owner) -> (id: Identity, err: Error) {
	if e := check_sibling(o, WAL_NAME, false); e != .None {
		return {}, e
	}
	if e := check_sibling(o, SHM_NAME, false); e != .None {
		return {}, e
	}
	if e := check_sibling(o, JOURNAL_NAME, true); e != .None {
		return {}, e
	}
	fd := posix.openat(o.dir, DB_NAME, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		if posix.errno() != .ENOENT {
			return {}, .Unsafe
		}
		if !o.create {
			return {}, .Not_Found
		}
		fd = posix.openat(o.dir, DB_NAME, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600))
		if fd < 0 {
			return {}, .Unsafe
		}
	}
	// Close before SQLite opens the path so no descriptor of ours drops its locks.
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return {}, .Io
	}
	if sys_mode(st) != 0o100600 || u32(st.st_uid) != u32(posix.geteuid()) || st.st_nlink != 1 {
		return {}, .Unsafe
	}
	return Identity{i32(st.st_dev), u64(st.st_ino)}, .None
}

@(private)
stat_database :: proc(o: ^Owner) -> (id: Identity, err: Error) {
	st: posix.stat_t
	if posix.fstatat(o.dir, DB_NAME, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return {}, .Unsafe
	}
	if sys_mode(st) != 0o100600 || u32(st.st_uid) != u32(posix.geteuid()) || st.st_nlink != 1 {
		return {}, .Unsafe
	}
	return Identity{i32(st.st_dev), u64(st.st_ino)}, .None
}

// Open the database over the held lock. Pinned SQLite recovers a valid hot
// journal on the first read inside the immediate transaction, before the
// schema, integrity and heads are validated. On any error the handle is
// already closed.
@(private)
open_database :: proc(o: ^Owner) -> (err: Error) {
	defer if err != .None {
		drop_database(o)
	}
	if e := verify_directory(o); e != .None {
		return e
	}
	file_id := check_file(o) or_return
	if sqlite3_libversion_number() < 3037000 {
		return .Corrupt
	}
	full: [1200]u8
	n := copy(full[:len(full) - 1], o.root)
	n += copy(full[n:len(full) - 1], "/" + DB_NAME)
	rc := sqlite3_open_v2(cstring(raw_data(full[:])), &o.db, SQLITE_OPEN_READWRITE, nil)
	if rc != SQLITE_OK {
		return rc_error(rc) if rc_error(rc) != .None else .Io
	}
	// A swapped file between the check and the open is rejected.
	if after, aerr := stat_database(o); aerr != .None || after != file_id {
		return .Unsafe
	}
	if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 1 {
		extension: i32
		if sqlite3_db_config(o.db, SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION, i32(0), &extension) != SQLITE_OK || extension != 0 {
			return .Io
		}
	}
	defensive: i32
	if sqlite3_db_config(o.db, SQLITE_DBCONFIG_DEFENSIVE, i32(1), &defensive) != SQLITE_OK || defensive != 1 {
		return .Io
	}
	if sqlite3_limit(o.db, SQLITE_LIMIT_LENGTH, SQL_LENGTH_LIMIT) < 0 || sqlite3_limit(o.db, SQLITE_LIMIT_LENGTH, -1) != SQL_LENGTH_LIMIT {
		return .Io
	}
	settings := [4]cstring{"PRAGMA foreign_keys=ON", "PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}
	for s in settings {
		exec(o.db, s) or_return
	}
	trusted, terr := scalar(o.db, "PRAGMA trusted_schema")
	if terr != .None {
		return terr
	}
	sync, serr := scalar(o.db, "PRAGMA synchronous")
	if serr != .None {
		return serr
	}
	if trusted != 0 || sync != 2 {
		return .Corrupt
	}
	exec(o.db, "BEGIN IMMEDIATE") or_return
	o.in_txn = true
	validate(o) or_return
	exec(o.db, "COMMIT") or_return
	o.in_txn = false
	return .None
}

// Inside the open transaction, check or create the format and the principal.
@(private)
validate :: proc(o: ^Owner) -> Error {
	app := scalar(o.db, "PRAGMA application_id") or_return
	ver := scalar(o.db, "PRAGMA user_version") or_return
	rows := scalar(o.db, "SELECT count(*) FROM sqlite_master") or_return
	if app == 0 && ver == 0 && rows == 0 {
		if !o.create {
			return .Corrupt
		}
		exec(o.db, SCHEMA_META) or_return
		exec(o.db, SCHEMA_STREAMS) or_return
		insert_principal(o) or_return
		exec(o.db, "PRAGMA user_version=1") or_return
		exec(o.db, "PRAGMA application_id=1380270897") or_return
		app, ver = APPLICATION_ID, SCHEMA_VERSION
	}
	if app != APPLICATION_ID || ver != SCHEMA_VERSION {
		return .Corrupt
	}
	n1 := count_table(o.db, "meta", SCHEMA_META) or_return
	n2 := count_table(o.db, "streams", SCHEMA_STREAMS) or_return
	// Exactly the two tables, their automatic indexes and nothing else.
	others := scalar(o.db, "SELECT count(*) FROM sqlite_master WHERE NOT (type='table' AND name IN ('meta','streams')) AND NOT (type='index' AND sql IS NULL)") or_return
	if n1 != 1 || n2 != 1 || others != 0 {
		return .Corrupt
	}
	check_journal_mode(o) or_return
	check_principal(o) or_return
	check_integrity(o) or_return
	// The heads must satisfy the format rules the schema also states.
	bad := scalar(o.db, "SELECT count(*) FROM streams WHERE revision<1 OR (live=0 AND length(value)>0)") or_return
	if bad != 0 {
		return .Corrupt
	}
	return .None
}

@(private)
count_table :: proc(db: rawptr, name: string, sql: string) -> (i64, Error) {
	stmt, err := prepare(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?1 AND sql=?2")
	if err != .None {
		return 0, err
	}
	defer finish(stmt)
	if rc_error(sqlite3_bind_text(stmt, 1, raw_data(name), i32(len(name)), rawptr(~uintptr(0)))) != .None {
		return 0, .Io
	}
	if rc_error(sqlite3_bind_text(stmt, 2, raw_data(sql), i32(len(sql)), rawptr(~uintptr(0)))) != .None {
		return 0, .Io
	}
	if sqlite3_step(stmt) != SQLITE_ROW {
		return 0, .Corrupt
	}
	v, ok := col_int(stmt, 0)
	if !ok || sqlite3_step(stmt) != SQLITE_DONE {
		return 0, .Corrupt
	}
	return v, .None
}

@(private)
insert_principal :: proc(o: ^Owner) -> Error {
	stmt, err := prepare(o.db, "INSERT INTO meta(id, principal) VALUES(1, ?1)")
	if err != .None {
		return err
	}
	defer finish(stmt)
	bind_bytes(stmt, 1, o.principal) or_return
	rc := sqlite3_step(stmt)
	if rc != SQLITE_DONE {
		return rc_error(rc) if rc_error(rc) != .None else .Io
	}
	return .None
}

// The store belongs to the principal the host bound at launch.
@(private)
check_principal :: proc(o: ^Owner) -> Error {
	count := scalar(o.db, "SELECT count(*) FROM meta") or_return
	if count != 1 {
		return .Corrupt
	}
	stmt, err := prepare(o.db, "SELECT principal FROM meta WHERE id=1")
	if err != .None {
		return err
	}
	defer finish(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {
		return .Corrupt
	}
	view, ok := col_view(stmt, 0, MAX_PRINCIPAL)
	if !ok {
		return .Corrupt
	}
	if string(view) != o.principal {
		return .Denied
	}
	return .None
}

// Rollback journaling only.
@(private)
check_journal_mode :: proc(o: ^Owner) -> Error {
	stmt, err := prepare(o.db, "PRAGMA journal_mode")
	if err != .None {
		return err
	}
	defer finish(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {
		return .Corrupt
	}
	text, ok := col_str(stmt, 0, 16)
	if !ok || text != "delete" {
		return .Corrupt
	}
	return .None
}

@(private)
check_integrity :: proc(o: ^Owner) -> Error {
	stmt, err := prepare(o.db, "PRAGMA integrity_check(1)")
	if err != .None {
		return err
	}
	defer finish(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {
		return .Corrupt
	}
	text, ok := col_str(stmt, 0, 16)
	if !ok || text != "ok" || sqlite3_step(stmt) != SQLITE_DONE {
		return .Corrupt
	}
	return .None
}

// After an uncertain outcome the handle is gone. The next call reopens it
// under the same lock, which recovers any hot journal.
@(private)
ensure_database :: proc(o: ^Owner) -> Error {
	if o.db != nil {
		return .None
	}
	return open_database(o)
}
