#+build darwin
package researchstore

// Private SQLite primitives over Hako's pinned archive. No system SQLite and no
// extension loading. Declarations match odin/memory/store exactly.

import "../../sqlitefile"
import "core:mem"
import "core:sys/posix"

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"

@(private)
foreign sqlite {
	sqlite3_file_control :: proc "c" (db: rawptr, schema: cstring, op: i32, arg: rawptr) -> i32 ---
	sqlite3_db_readonly :: proc "c" (db: rawptr, schema: cstring) -> i32 ---

	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_busy_timeout :: proc "c" (db: rawptr, ms: i32) -> i32 ---
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
}

Error :: enum u8 {
	None,
	Not_Found,
	Invalid,
	Busy,
	Resource,
	Corrupt,
	Io,
	Stale_Page, // the requested continuation does not match the snapshot
	Conflict, // the admission or compare in the write transaction refused
	Cancelled,
	Expired,
	Full, // the append would pass the turn or transcript bound
}

@(private) DB_NAME :: "research.db"
@(private) BUSY_MS :: 2000
@(private) VALUE_LIMIT :: 1 << 20

@(private)
rc_error :: proc(rc: i32) -> Error {
	switch rc & 255 {
	case 0, 100, 101: return .None
	case 5, 6: return .Busy
	case 7, 13, 18: return .Resource
	case 11, 26: return .Corrupt
	}
	return .Io
}

@(private)
Arg :: union {
	i64,
	string,
}

// Prepare one statement and bind every argument. Text is stored as blobs.
@(private)
prepare :: proc(db: rawptr, sql: cstring, args: ..Arg) -> (stmt: rawptr, err: Error) {
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != 0 {
		if stmt != nil {_ = sqlite3_finalize(stmt)}
		return nil, rc_error(rc)
	}
	empty: u8
	for arg, i in args {
		index := i32(i + 1)
		switch v in arg {
		case i64:
			rc = sqlite3_bind_int64(stmt, index, v)
		case string:
			if len(v) > VALUE_LIMIT {
				_ = sqlite3_finalize(stmt)
				return nil, .Invalid
			}
			data := rawptr(raw_data(v))
			if len(v) == 0 {data = &empty}
			// SQLITE_TRANSIENT copies the bytes before the call returns.
			rc = sqlite3_bind_blob(stmt, index, data, i32(len(v)), rawptr(~uintptr(0)))
		}
		if rc != 0 {
			_ = sqlite3_finalize(stmt)
			return nil, rc_error(rc)
		}
	}
	return stmt, .None
}

@(private)
finish :: proc(stmt: rawptr) {
	if stmt != nil {_ = sqlite3_finalize(stmt)}
}

@(private)
exec :: proc(db: rawptr, sql: cstring, args: ..Arg) -> Error {
	stmt := prepare(db, sql, ..args) or_return
	defer finish(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {return .None}
		if rc != 100 {return rc_error(rc)}
	}
}

// Advance once. found is false at the end of the rows.
@(private)
step :: proc(stmt: rawptr) -> (found: bool, err: Error) {
	rc := sqlite3_step(stmt)
	if rc == 100 {return true, .None}
	if rc == 101 {return false, .None}
	return false, rc_error(rc)
}

@(private)
col_int :: proc(stmt: rawptr, col: i32) -> (i64, Error) {
	if sqlite3_column_type(stmt, col) != 1 {return 0, .Corrupt}
	return sqlite3_column_int64(stmt, col), .None
}

// An owned copy of one bounded blob column.
@(private)
col_text :: proc(stmt: rawptr, col: i32, a: mem.Allocator) -> (string, Error) {
	if sqlite3_column_type(stmt, col) != 4 {return "", .Corrupt}
	n := int(sqlite3_column_bytes(stmt, col))
	if n < 0 || n > VALUE_LIMIT {return "", .Corrupt}
	if n == 0 {return "", .None}
	data := sqlite3_column_blob(stmt, col)
	if data == nil {return "", .Resource}
	out, aerr := make([]u8, n, a)
	if aerr != nil {return "", .Resource}
	copy(out, ([^]u8)(data)[:n])
	return string(out), .None
}

// One open database. Closing rolls back anything uncommitted.
@(private)
Conn :: struct {
	db:      rawptr,
	in_txn:  bool,
	version: i64,
	writing: bool, // the transaction holds the writer
}

@(private)
close_conn :: proc(c: ^Conn) {
	if c.db == nil {return}
	if c.in_txn {_ = exec(c.db, "ROLLBACK")}
	_ = sqlite3_close(c.db)
	c^ = {}
}

// Selected publication reports connection teardown failures before disclosing
// a receipt. All statements have been finalized by the transaction.
@(private)
close_conn_checked :: proc(c: ^Conn) -> Error {
	if c.db == nil {return .None}
	result: Error
	if c.in_txn {result = exec(c.db, "ROLLBACK")}
	closed := rc_error(sqlite3_close(c.db))
	c^ = {}
	return result != .None ? result : closed
}

@(private)
commit :: proc(c: ^Conn) -> Error {
	exec(c.db, "COMMIT") or_return
	c.in_txn = false
	return .None
}

when ODIN_TEST {
	// A host test swaps the path only while SQLite opens it: false before the
	// open, true right after it. No product build has this variable.
	@(private, thread_local)
	around_open: proc(opened: bool)
}

// Check the 0700 directory and its 0600 database, then begin a transaction and
// validate the format. A read never creates anything. On an error no connection
// stays open.
@(private)
open_conn :: proc(root: string, write, create: bool, busy_ms: i32 = BUSY_MS) -> (Conn, Error) {
	c: Conn
	if err := open_into(&c, root, write, create, busy_ms = busy_ms); err != .None {
		close_conn(&c)
		return {}, err
	}
	return c, .None
}

// The caller closes c on every result.
@(private)
open_into :: proc(c: ^Conn, root: string, write, create: bool, page: ^Page_Open = nil, busy_ms: i32 = BUSY_MS, bound: Maybe(Page_Directory) = nil) -> Error {
	if page != nil && (write || create) {return .Invalid}
	if len(root) < 1 || len(root) > 4096 {return .Invalid}
	path: [4200]u8
	n := copy(path[:], root)
	dir := posix.open(cstring(&path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return .Invalid}
	if page != nil {page.dir = dir}
	result := open_admitted(c, &path, n, dir, write, create, page, busy_ms, bound)
	if page == nil {
		closed := posix.close(dir)
		if bound != nil && closed != .OK {return .Io}
	}
	return result
}

@(private)
open_admitted :: proc(c: ^Conn, path: ^[4200]u8, root_len: int, dir: posix.FD, write, create: bool,
                     page: ^Page_Open, busy_ms: i32, bound: Maybe(Page_Directory)) -> Error {
	dst: posix.stat_t
	if posix.fstat(dir, &dst) != .OK {return .Io}
	if u32(transmute(posix._mode_t)dst.st_mode) != 0o040700 || u32(dst.st_uid) != u32(posix.geteuid()) {return .Invalid}
	if binding, ok := bound.?; ok && binding != (Page_Directory{u64(u32(dst.st_dev)), u64(dst.st_ino)}) {return .Invalid}
	if page != nil && (page.bound != Page_Directory{u64(dst.st_dev), u64(dst.st_ino)} || !page_no_wal(dir)) {
		return .Invalid
	}
	// No descriptor of ours is left on an existing database: SQLite owns them all.
	leaf, admission := sqlitefile.admit(dir, DB_NAME, create)
	switch admission {
	case .Admitted:
	case .Absent: return .Not_Found
	case .Unsafe: return .Invalid
	case .Io: return .Io
	}
	if page != nil {page.leaf = leaf}
	copy(path[root_len:], "/" + DB_NAME)
	when ODIN_TEST {if around_open != nil {around_open(false)}}
	rc := sqlite3_open_v2(cstring(&path[0]), &c.db, page != nil ? 0x1 : 0x2, sqlitefile.VFS)
	when ODIN_TEST {if around_open != nil {around_open(true)}}
	if rc != 0 {return rc_error(rc)}
	// Before the first statement: nothing is read from or written to another file.
	if !sqlitefile.opened_file_is(c.db, leaf.device, leaf.inode) {return .Invalid}
	after: posix.stat_t
	if posix.fstatat(dir, DB_NAME, &after, {.SYMLINK_NOFOLLOW}) != .OK || !sqlitefile.private_file(after) || u64(after.st_ino) != leaf.inode || u64(after.st_dev) != leaf.device {
		return .Invalid
	}
	if sqlite3_busy_timeout(c.db, busy_ms) != 0 {return .Io}
	exec(c.db, "PRAGMA trusted_schema=OFF") or_return
	if page == nil {
		exec(c.db, "PRAGMA synchronous=FULL") or_return
		exec(c.db, "PRAGMA fullfsync=ON") or_return
	} else {
		page_check_journal(c.db, after.st_size != 0) or_return
	}
	exec(c.db, write ? "BEGIN IMMEDIATE" : "BEGIN") or_return
	c.in_txn, c.writing = true, write
	return validate(c, create)
}

@(private) APPLICATION_ID :: 1313755731
@(private) SCHEMA_VERSION :: 3

@(private)
scalar :: proc(db: rawptr, sql: cstring) -> (v: i64, err: Error) {
	stmt := prepare(db, sql) or_return
	defer finish(stmt)
	found := step(stmt) or_return
	if !found {return 0, .Corrupt}
	return col_int(stmt, 0)
}

@(private)
validate :: proc(c: ^Conn, may_init: bool) -> Error {
	app := scalar(c.db, "PRAGMA application_id") or_return
	ver := scalar(c.db, "PRAGMA user_version") or_return
	rows := scalar(c.db, "SELECT count(*) FROM sqlite_master") or_return
	if app == 0 && ver == 0 && rows == 0 {
		// An interrupted initialization reads as an absent database.
		if !may_init {return .Not_Found}
		for sql in SCHEMA {exec(c.db, sql) or_return}
		exec(c.db, "PRAGMA application_id=1313755731") or_return
		return upgrade_control(c)
	}
	if app != APPLICATION_ID || (ver != 1 && ver != SCHEMA_VERSION) {return .Corrupt}
	tables := scalar(c.db, "SELECT count(*) FROM sqlite_master WHERE type='table'") or_return
	others := scalar(c.db, "SELECT count(*) FROM sqlite_master WHERE type<>'table' AND NOT (type='index' AND sql IS NULL)") or_return
	extra := ver == SCHEMA_VERSION ? len(CONTROL_SCHEMA) : 0
	if tables != i64(len(SCHEMA) + extra) || others != 0 {return .Corrupt}
	for sql in SCHEMA {validate_table(c, sql) or_return}
	if ver == SCHEMA_VERSION {
		for sql in CONTROL_SCHEMA {validate_table(c, sql) or_return}
	}
	c.version = ver
	if ver == 1 && c.writing {return upgrade_control(c)}
	return .None
}

@(private)
validate_table :: proc(c: ^Conn, sql: cstring) -> Error {
	stmt := prepare(c.db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND CAST(sql AS BLOB)=?1", string(sql)) or_return
	defer finish(stmt)
	found := step(stmt) or_return
	if !found {return .Corrupt}
	n := col_int(stmt, 0) or_return
	return n == 1 ? .None : .Corrupt
}

@(private)
upgrade_control :: proc(c: ^Conn) -> Error {
	if !c.writing {return .Corrupt}
	for sql in CONTROL_SCHEMA {exec(c.db, sql) or_return}
	exec(c.db, "PRAGMA user_version=3") or_return
	c.version = SCHEMA_VERSION
	return .None
}
