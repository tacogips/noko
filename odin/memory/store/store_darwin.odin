#+build darwin
package memorystore

import memory ".."
import "core:mem"
import "core:sys/posix"

SCHEMA_BLOBS :: "CREATE TABLE blobs (digest BLOB PRIMARY KEY CHECK(length(digest)=32), size INTEGER NOT NULL CHECK(size BETWEEN 0 AND 65536), bytes BLOB NOT NULL CHECK(length(bytes)=size)) STRICT"
SCHEMA_REVISIONS :: "CREATE TABLE revisions (scope TEXT NOT NULL CHECK(length(scope) BETWEEN 1 AND 128), key TEXT NOT NULL CHECK(length(key) BETWEEN 1 AND 128), version INTEGER NOT NULL CHECK(version>0), parent INTEGER NOT NULL CHECK(parent=version-1), verb INTEGER NOT NULL CHECK(verb BETWEEN 0 AND 2), delivery TEXT NOT NULL UNIQUE CHECK(length(delivery) BETWEEN 1 AND 128), state INTEGER NOT NULL CHECK(state IN (0,1)), digest BLOB REFERENCES blobs(digest), PRIMARY KEY(scope,key,version), CHECK((state=1 AND digest IS NOT NULL AND length(digest)=32) OR (state=0 AND digest IS NULL)), CHECK((verb=2)=(state=0))) STRICT"

@(private)
Mode :: enum u8 {
	Read, // snapshot of an existing store
	Write, // BEGIN IMMEDIATE on an existing store
	Init, // Write that may initialize a fresh store
}

// One open store. Closing rolls back anything uncommitted.
@(private)
Conn :: struct {
	db:     rawptr,
	dir:    posix.FD,
	in_txn: bool,
}

@(private)
Identity :: struct {
	device: i32,
	inode:  u64,
}

@(private)
sys_mode :: proc(st: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode)
}

@(private)
close_conn :: proc(c: ^Conn) {
	if c.db != nil {
		if c.in_txn {
			_ = exec(c.db, "ROLLBACK")
			c.in_txn = false
		}
		_ = sqlite3_close(c.db)
		c.db = nil
	}
	if c.dir != -1 {
		posix.close(c.dir)
		c.dir = -1
	}
}

// Open the 0700 root and its fixed 0600 database, then begin the transaction
// and validate the format. On any error the connection is already closed.
@(private)
open_conn :: proc(root: string, mode: Mode) -> (c: Conn, err: Error) {
	c.dir = -1
	defer if err != .None {
		close_conn(&c)
	}
	if len(root) < 1 || len(root) > 1024 {
		return c, .Invalid
	}
	path_buf: [1100]u8
	for b in transmute([]u8)root {
		if b == 0 {
			return c, .Invalid
		}
	}
	copy(path_buf[:], root)
	root_c := cstring(&path_buf[0])
	c.dir = posix.open(root_c, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if c.dir < 0 {
		if posix.errno() == .ENOENT {
			return c, .Not_Found
		}
		return c, .Invalid
	}
	dst: posix.stat_t
	if posix.fstat(c.dir, &dst) != .OK {
		return c, .Io
	}
	// Directory, exactly 0700, owned by the caller.
	if sys_mode(dst) != 0o040700 || u32(dst.st_uid) != u32(posix.geteuid()) {
		return c, .Invalid
	}
	file_id, found, ferr := check_file(c.dir, mode)
	if ferr != .None {
		return c, ferr
	}
	if !found {
		return c, .Not_Found
	}
	// The name is bound to the directory by the checked descriptor above.
	full: [1200]u8
	n := copy(full[:], root)
	n += copy(full[n:], "/" + DB_NAME)
	if sqlite3_libversion_number() < 3037000 {
		return c, .Corrupt
	}
	rc := sqlite3_open_v2(cstring(&full[0]), &c.db, SQLITE_OPEN_READWRITE, nil)
	if rc != SQLITE_OK {
		if c.db != nil {
			_ = sqlite3_close(c.db)
			c.db = nil
		}
		return c, rc_error(rc)
	}
	// A swapped file between the check and the open is rejected.
	after, still, aerr := stat_name(c.dir)
	if aerr != .None || !still || after != file_id {
		return c, .Invalid
	}
	if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 1 {
		extension: i32
		if sqlite3_db_config(c.db, SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION, i32(0), &extension) != SQLITE_OK || extension != 0 {
			return c, .Io
		}
	}
	defensive: i32
	if sqlite3_db_config(c.db, SQLITE_DBCONFIG_DEFENSIVE, i32(1), &defensive) != SQLITE_OK || defensive != 1 {
		return c, .Io
	}
	if sqlite3_limit(c.db, SQLITE_LIMIT_LENGTH, SQL_LENGTH_LIMIT) < 0 || sqlite3_limit(c.db, SQLITE_LIMIT_LENGTH, -1) != SQL_LENGTH_LIMIT {
		return c, .Io
	}
	if sqlite3_busy_timeout(c.db, BUSY_MS) != SQLITE_OK {
		return c, .Io
	}
	settings := [4]cstring{"PRAGMA foreign_keys=ON", "PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}
	for s in settings {
		if e := exec(c.db, s); e != .None {
			return c, e
		}
	}
	checks := [3]struct {
		sql:      cstring,
		expected: i64,
	}{{"PRAGMA foreign_keys", 1}, {"PRAGMA trusted_schema", 0}, {"PRAGMA synchronous", 2}}
	for chk in checks {
		v, e := scalar(c.db, chk.sql)
		if e != .None {
			return c, e
		}
		if v != chk.expected {
			return c, .Corrupt
		}
	}
	begin: cstring = "BEGIN IMMEDIATE"
	if mode == .Read {
		begin = "BEGIN"
	}
	if e := exec(c.db, begin); e != .None {
		return c, e
	}
	c.in_txn = true
	return c, validate(&c, mode == .Init)
}

// Create the database file for an initializing put. An existing file,
// including an interrupted empty initialization, is used as is.
@(private)
check_file :: proc(dir: posix.FD, mode: Mode) -> (id: Identity, found: bool, err: Error) {
	fd := posix.openat(dir, DB_NAME, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		if posix.errno() != .ENOENT {
			return {}, false, .Invalid
		}
		if mode != .Init {
			return {}, false, .None
		}
		fd = posix.openat(dir, DB_NAME, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600))
		if fd < 0 {
			if posix.errno() != .EEXIST {
				return {}, false, .Io
			}
			fd = posix.openat(dir, DB_NAME, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
			if fd < 0 {
				return {}, false, .Invalid
			}
		}
	}
	// Close before SQLite opens the path so no descriptor of ours can drop its locks.
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return {}, false, .Io
	}
	if sys_mode(st) != 0o100600 || u32(st.st_uid) != u32(posix.geteuid()) || st.st_nlink != 1 {
		return {}, false, .Invalid
	}
	return Identity{i32(st.st_dev), u64(st.st_ino)}, true, .None
}

@(private)
stat_name :: proc(dir: posix.FD) -> (id: Identity, ok: bool, err: Error) {
	st: posix.stat_t
	if posix.fstatat(dir, DB_NAME, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return {}, false, .None
	}
	if sys_mode(st) != 0o100600 || u32(st.st_uid) != u32(posix.geteuid()) || st.st_nlink != 1 {
		return {}, false, .Invalid
	}
	return Identity{i32(st.st_dev), u64(st.st_ino)}, true, .None
}

// Inside the open transaction, check or create the format.
@(private)
validate :: proc(c: ^Conn, may_init: bool) -> Error {
	app, e1 := scalar(c.db, "PRAGMA application_id")
	if e1 != .None {
		return e1
	}
	ver, e2 := scalar(c.db, "PRAGMA user_version")
	if e2 != .None {
		return e2
	}
	rows, e3 := scalar(c.db, "SELECT count(*) FROM sqlite_master")
	if e3 != .None {
		return e3
	}
	if app == 0 && ver == 0 && rows == 0 {
		if !may_init {
			return .Corrupt
		}
		if e := exec(c.db, SCHEMA_BLOBS); e != .None {
			return e
		}
		if e := exec(c.db, SCHEMA_REVISIONS); e != .None {
			return e
		}
		if e := exec(c.db, "PRAGMA user_version=1"); e != .None {
			return e
		}
		if e := exec(c.db, "PRAGMA application_id=1296387377"); e != .None {
			return e
		}
		app, ver = APPLICATION_ID, SCHEMA_VERSION
	}
	if app != APPLICATION_ID || ver != SCHEMA_VERSION {
		return .Corrupt
	}
	n1, e4 := count_table(c.db, "blobs", SCHEMA_BLOBS)
	n2, e5 := count_table(c.db, "revisions", SCHEMA_REVISIONS)
	if e4 != .None || e5 != .None {
		return e4 if e4 != .None else e5
	}
	// Exactly the two tables, their automatic indexes and nothing else.
	others, e6 := scalar(c.db, "SELECT count(*) FROM sqlite_master WHERE NOT (type='table' AND name IN ('blobs','revisions')) AND NOT (type='index' AND sql IS NULL)")
	if e6 != .None {
		return e6
	}
	if n1 != 1 || n2 != 1 || others != 0 {
		return .Corrupt
	}
	// Rollback journaling only.
	stmt, perr := prepare(c.db, "PRAGMA journal_mode")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {
		return .Corrupt
	}
	text, ok := col_blob_text(stmt, 0)
	if !ok || text != "delete" {
		return .Corrupt
	}
	return .None
}

@(private)
col_blob_text :: proc(stmt: rawptr, col: i32) -> (string, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_TEXT {
		return "", false
	}
	n := int(sqlite3_column_bytes(stmt, col))
	data := sqlite3_column_text(stmt, col)
	if n < 0 || n > 16 || data == nil {
		return "", false
	}
	return string(([^]u8)(data)[:n]), true
}

// Decode columns col .. col+3 as version, parent, state, digest.
@(private)
read_revision :: proc(stmt: rawptr, col: i32) -> (memory.Revision, bool) {
	version, ok1 := col_int(stmt, col)
	parent, ok2 := col_int(stmt, col + 1)
	state, ok3 := col_int(stmt, col + 2)
	if !ok1 || !ok2 || !ok3 || version < 1 || parent != version - 1 || state < 0 || state > 1 {
		return {}, false
	}
	rev := memory.Revision {
		version = u64(version),
		parent  = u64(parent),
		state   = memory.State(state),
	}
	if rev.state == .Live {
		view, ok := col_blob_view(stmt, col + 3, 32)
		if !ok || len(view) != 32 {
			return {}, false
		}
		copy(rev.digest[:], view)
	} else if sqlite3_column_type(stmt, col + 3) != SQLITE_NULL {
		return {}, false
	}
	return rev, true
}

// The greatest committed revision of one stream.
@(private)
query_head :: proc(c: ^Conn, scope, key: string) -> (memory.Head, Error) {
	stmt, err := prepare(c.db, "SELECT version, parent, state, digest FROM revisions WHERE scope=?1 AND key=?2 ORDER BY version DESC LIMIT 1")
	if err != .None {
		return {}, err
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return {}, e
	}
	if e := bind_text(stmt, 2, key); e != .None {
		return {}, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return {}, .None
	}
	if rc != SQLITE_ROW {
		return {}, rc_error(rc)
	}
	rev, ok := read_revision(stmt, 0)
	if !ok {
		return {}, .Corrupt
	}
	return memory.Head{exists = true, version = rev.version, state = rev.state}, .None
}

// One revision of a stream by version.
@(private)
query_revision :: proc(c: ^Conn, scope, key: string, version: u64) -> (memory.Revision, bool, Error) {
	stmt, err := prepare(c.db, "SELECT version, parent, state, digest FROM revisions WHERE scope=?1 AND key=?2 AND version=?3")
	if err != .None {
		return {}, false, err
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return {}, false, e
	}
	if e := bind_text(stmt, 2, key); e != .None {
		return {}, false, e
	}
	if e := bind_int(stmt, 3, version); e != .None {
		return {}, false, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return {}, false, .None
	}
	if rc != SQLITE_ROW {
		return {}, false, rc_error(rc)
	}
	rev, ok := read_revision(stmt, 0)
	if !ok || u64(sqlite3_column_int64(stmt, 0)) != version {
		return {}, false, .Corrupt
	}
	return rev, true, .None
}

// Check one referenced blob: type, bounds, stored size and SHA-256. When dst
// is requested the bytes are copied out before the statement finishes.
@(private)
check_blob :: proc(c: ^Conn, digest: memory.Digest, copy_out: bool, allocator: mem.Allocator) -> (out: []u8, err: Error) {
	stmt, perr := prepare(c.db, "SELECT size, bytes FROM blobs WHERE digest=?1")
	if perr != .None {
		return nil, perr
	}
	defer finish(stmt)
	d := digest
	if e := bind_bytes(stmt, 1, d[:]); e != .None {
		return nil, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return nil, .Corrupt
	}
	if rc != SQLITE_ROW {
		return nil, rc_error(rc)
	}
	size, ok := col_int(stmt, 0)
	if !ok || size < 0 || size > memory.MAX_VALUE {
		return nil, .Corrupt
	}
	view, vok := col_blob_view(stmt, 1, memory.MAX_VALUE)
	if !vok || i64(len(view)) != size || memory.digest_of(view) != digest {
		return nil, .Corrupt
	}
	if copy_out {
		buf, aerr := make([]u8, len(view), allocator)
		if aerr != nil {
			return nil, .Resource
		}
		copy(buf, view)
		out = buf
	}
	if sqlite3_step(stmt) != SQLITE_DONE {
		delete(out, allocator)
		return nil, .Corrupt
	}
	return out, .None
}
