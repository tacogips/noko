#+build darwin
package workdeliverables_store

// One private SQLite database below the opened work root. The root descriptor
// is borrowed. The database lives in the fixed child directory deliverables,
// bound to the board identity. Reads create nothing. Every open checks owner,
// mode, type and link count before and after SQLite opens the pinned path.

import wb "../../workboard"
import wd ".."
import "core:sys/posix"

DIR_NAME :: "deliverables"
DB_NAME :: "deliverables.db"
APP_ID :: 0x4E4B5744
SCHEMA_VERSION :: 1
MAX_PAGES :: 16384
BUSY_MS :: 1000

#assert(APP_ID == 1313560388)

SCHEMA_BINDING :: "CREATE TABLE binding (one INTEGER PRIMARY KEY CHECK(one=1), device INTEGER NOT NULL, inode INTEGER NOT NULL, nonce BLOB NOT NULL CHECK(length(nonce)=16)) STRICT"
SCHEMA_ROWS :: "CREATE TABLE deliverables (seq INTEGER PRIMARY KEY CHECK(seq>0), id BLOB NOT NULL UNIQUE CHECK(length(id)=32), topic TEXT NOT NULL CHECK(length(topic) BETWEEN 7 AND 70), task INTEGER NOT NULL CHECK(task>0), revision INTEGER NOT NULL CHECK(revision>=0), generation INTEGER NOT NULL CHECK(generation>0), attempt INTEGER NOT NULL CHECK(attempt>0), delivery BLOB NOT NULL CHECK(length(delivery)=32), accept BLOB NOT NULL CHECK(length(accept)=32), kind INTEGER NOT NULL CHECK(kind BETWEEN 1 AND 4), meta BLOB NOT NULL CHECK(length(meta) BETWEEN 2 AND 16384), digest BLOB NOT NULL CHECK(length(digest)=32), size INTEGER NOT NULL CHECK(size BETWEEN 1 AND 4096), payload BLOB NOT NULL CHECK(length(payload)=size), board_version INTEGER NOT NULL CHECK(board_version>=0)) STRICT"

@(private)
Mode :: enum u8 {
	Read,
	Write,
}

// Identity of the board directory the database is bound to.
@(private)
Binding_Id :: struct {
	device: u64,
	inode:  u64,
	nonce:  [16]u8,
}

@(private)
Conn :: struct {
	db:     rawptr,
	child:  posix.FD,
	in_txn: bool,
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
	if c.child >= 0 {
		posix.close(c.child)
		c.child = -1
	}
}

@(private)
File_Id :: struct {
	device: i32,
	inode:  u64,
}

// The named database file below the child directory: mode 0600, owned by the
// caller and one link. Missing is reported as not found.
@(private)
stat_db :: proc(child: posix.FD) -> (id: File_Id, found: bool, why: wd.Reason) {
	st: posix.stat_t
	if posix.fstatat(child, DB_NAME, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		if posix.errno() == .ENOENT {return {}, false, .None}
		return {}, false, .IO
	}
	if sys_mode(st) != 0o100600 || u32(st.st_uid) != u32(posix.geteuid()) || st.st_nlink != 1 {return {}, true, .Unsafe}
	if i64(st.st_size) < 0 || i64(st.st_size) > i64(MAX_PAGES) * 4096 {return {}, true, .Corrupt}
	return File_Id{i32(st.st_dev), u64(st.st_ino)}, true, .None
}

@(private)
sidecar :: proc(child: posix.FD, name: cstring) -> bool {
	st: posix.stat_t
	return posix.fstatat(child, name, &st, {.SYMLINK_NOFOLLOW}) == .OK
}

@(private)
open_child :: proc(root: posix.FD, mode: Mode) -> (child: posix.FD, found: bool, why: wd.Reason) {
	child = posix.openat(root, DIR_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if child < 0 {
		if posix.errno() != .ENOENT {return -1, false, .Unsafe}
		if mode == .Read {return -1, false, .None}
		if posix.mkdirat(root, DIR_NAME, transmute(posix.mode_t)u16(0o700)) != .OK {
			if posix.errno() != .EEXIST {return -1, false, .IO}
		}
		child = posix.openat(root, DIR_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if child < 0 {return -1, false, .Unsafe}
	}
	st: posix.stat_t
	if posix.fstat(child, &st) != .OK {
		posix.close(child)
		return -1, false, .IO
	}
	if sys_mode(st) != 0o040700 || u32(st.st_uid) != u32(posix.geteuid()) {
		posix.close(child)
		return -1, false, .Unsafe
	}
	return child, true, .None
}

// Open the database for one decision. found is false when no storage exists
// and the mode is Read, in which case nothing was created. On any error the
// connection is already closed.
@(private)
open_conn :: proc(root_fd: i32, id: Binding_Id, mode: Mode) -> (c: Conn, found: bool, why: wd.Reason) {
	c.child = -1
	defer if why != .None || !found {close_conn(&c)}
	child, cfound, cwhy := open_child(posix.FD(root_fd), mode)
	if cwhy != .None {return c, false, cwhy}
	if !cfound {return c, false, .None}
	c.child = child

	if sidecar(child, "deliverables.db-wal") || sidecar(child, "deliverables.db-shm") {return c, false, .Corrupt}
	if sidecar(child, "deliverables.db-journal") && mode == .Read {return c, false, .Indeterminate}

	before, dfound, dwhy := stat_db(child)
	if dwhy != .None {return c, false, dwhy}
	if !dfound {
		if mode == .Read {return c, false, .None}
		fd := posix.openat(child, DB_NAME, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600))
		if fd < 0 {
			if posix.errno() != .EEXIST {return c, false, .IO}
		} else {
			posix.close(fd)
		}
		before, dfound, dwhy = stat_db(child)
		if dwhy != .None {return c, false, dwhy}
		if !dfound {return c, false, .IO}
	}

	dir_path: [1100]u8
	if posix.fcntl(child, transmute(posix.FCNTL_Cmd)i32(50), &dir_path[0]) != 0 {return c, false, .IO}
	n := 0
	for n < len(dir_path) && dir_path[n] != 0 {n += 1}
	if n == 0 || n > 1024 {return c, false, .IO}
	full: [1200]u8
	at := copy(full[:], dir_path[:n])
	at += copy(full[at:], "/" + DB_NAME)

	if sqlite3_libversion_number() < 3037000 {return c, false, .Unsupported}
	flags: i32 = mode == .Read ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
	rc := sqlite3_open_v2(cstring(&full[0]), &c.db, flags, nil)
	if rc != SQLITE_OK {
		if c.db != nil {
			_ = sqlite3_close(c.db)
			c.db = nil
		}
		return c, false, rc_reason(rc)
	}
	// A swapped file between the check and the open is refused.
	after, still, awhy := stat_db(child)
	if awhy != .None || !still || after != before {return c, false, .Unsafe}
	if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 1 {
		extension: i32
		if sqlite3_db_config(c.db, SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION, i32(0), &extension) != SQLITE_OK || extension != 0 {return c, false, .IO}
	}
	defensive: i32
	if sqlite3_db_config(c.db, SQLITE_DBCONFIG_DEFENSIVE, i32(1), &defensive) != SQLITE_OK || defensive != 1 {return c, false, .IO}
	if sqlite3_limit(c.db, SQLITE_LIMIT_LENGTH, SQL_LENGTH_LIMIT) < 0 || sqlite3_limit(c.db, SQLITE_LIMIT_LENGTH, -1) != SQL_LENGTH_LIMIT {return c, false, .IO}
	if sqlite3_busy_timeout(c.db, BUSY_MS) != SQLITE_OK {return c, false, .IO}
	settings := [5]cstring{"PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON", "PRAGMA temp_store=MEMORY", "PRAGMA max_page_count=16384"}
	for s in settings {
		if e := exec(c.db, s); e != .None {return c, false, e}
	}
	checks := [4]struct {
		sql:      cstring,
		expected: i64,
	}{{"PRAGMA trusted_schema", 0}, {"PRAGMA synchronous", 2}, {"PRAGMA temp_store", 2}, {"PRAGMA page_size", 4096}}
	for chk in checks {
		v, e := scalar(c.db, chk.sql)
		if e != .None {return c, false, e}
		if v != chk.expected {return c, false, .Corrupt}
	}
	begin: cstring = mode == .Read ? "BEGIN" : "BEGIN IMMEDIATE"
	if e := exec(c.db, begin); e != .None {return c, false, e}
	c.in_txn = true
	initialized := false
	if why = validate(&c, id, mode == .Write, &initialized); why != .None {return c, false, why}
	if initialized {
		// Bind a valid empty store before the first row transaction. A first
		// write that rolls back must leave an empty store readable on reopen.
		if e := exec(c.db, "COMMIT"); e != .None {return c, false, .Indeterminate}
		c.in_txn = false
		if e := exec(c.db, begin); e != .None {return c, false, e}
		c.in_txn = true
	}
	return c, true, .None
}

@(private)
count_table :: proc(db: rawptr, name: string, sql: string) -> (i64, wd.Reason) {
	stmt, err := prepare(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?1 AND sql=?2")
	if err != .None {return 0, err}
	defer finish(stmt)
	if rc_reason(sqlite3_bind_text(stmt, 1, raw_data(name), i32(len(name)), rawptr(~uintptr(0)))) != .None {return 0, .IO}
	if rc_reason(sqlite3_bind_text(stmt, 2, raw_data(sql), i32(len(sql)), rawptr(~uintptr(0)))) != .None {return 0, .IO}
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		if rc == SQLITE_DONE {return 0, .Corrupt}
		return 0, rc_reason(rc)
	}
	v, ok := col_int(stmt, 0)
	if !ok || sqlite3_step(stmt) != SQLITE_DONE {return 0, .Corrupt}
	return v, .None
}

// Inside the open transaction, check or create the format and the binding to
// the board identity. Nothing is ever reset.
@(private)
validate :: proc(c: ^Conn, id: Binding_Id, may_init: bool, initialized: ^bool) -> wd.Reason {
	app, e1 := scalar(c.db, "PRAGMA application_id")
	if e1 != .None {return e1}
	ver, e2 := scalar(c.db, "PRAGMA user_version")
	if e2 != .None {return e2}
	rows, e3 := scalar(c.db, "SELECT count(*) FROM sqlite_master")
	if e3 != .None {return e3}
	if app == 0 && ver == 0 && rows == 0 {
		if !may_init {return .Corrupt}
		if e := exec(c.db, SCHEMA_BINDING); e != .None {return e}
		if e := exec(c.db, SCHEMA_ROWS); e != .None {return e}
		stmt, perr := prepare(c.db, "INSERT INTO binding(one, device, inode, nonce) VALUES(1, ?1, ?2, ?3)")
		if perr != .None {return perr}
		nonce := id.nonce
		berr := bind_int(stmt, 1, id.device)
		if berr == .None {berr = bind_int(stmt, 2, id.inode)}
		if berr == .None {berr = bind_bytes(stmt, 3, nonce[:])}
		if berr == .None {
			if rc := sqlite3_step(stmt); rc != SQLITE_DONE {berr = rc_reason(rc)}
		}
		finish(stmt)
		if berr != .None {return berr}
		if e := exec(c.db, "PRAGMA user_version=1"); e != .None {return e}
		if e := exec(c.db, "PRAGMA application_id=1313560388"); e != .None {return e}
		app, ver = APP_ID, SCHEMA_VERSION
		initialized^ = true
	}
	if app != APP_ID || ver != SCHEMA_VERSION {return .Corrupt}
	n1, e4 := count_table(c.db, "binding", SCHEMA_BINDING)
	n2, e5 := count_table(c.db, "deliverables", SCHEMA_ROWS)
	if e4 != .None {return e4}
	if e5 != .None {return e5}
	others, e6 := scalar(c.db, "SELECT count(*) FROM sqlite_master WHERE NOT (type='table' AND name IN ('binding','deliverables')) AND NOT (type='index' AND sql IS NULL)")
	if e6 != .None {return e6}
	if n1 != 1 || n2 != 1 || others != 0 {return .Corrupt}

	stmt, perr := prepare(c.db, "SELECT device, inode, nonce FROM binding")
	if perr != .None {return perr}
	defer finish(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {return .Corrupt}
	dev, ok1 := col_int(stmt, 0)
	ino, ok2 := col_int(stmt, 1)
	nonce, ok3 := col_blob(stmt, 2, 16)
	if !ok1 || !ok2 || !ok3 || len(nonce) != 16 {return .Corrupt}
	if u64(dev) != id.device || u64(ino) != id.inode {return .Foreign}
	for i in 0 ..< 16 {
		if nonce[i] != id.nonce[i] {return .Foreign}
	}
	if sqlite3_step(stmt) != SQLITE_DONE {return .Corrupt}

	jm, jerr := prepare(c.db, "PRAGMA journal_mode")
	if jerr != .None {return jerr}
	defer finish(jm)
	if sqlite3_step(jm) != SQLITE_ROW {return .Corrupt}
	text, tok := col_text(jm, 0, 16)
	if !tok || text != "delete" {return .Corrupt}
	return .None
}

@(private)
board_reason :: proc(r: wb.Reason) -> wd.Reason {
	#partial switch r {
	case .None: return .None
	case .Unsafe_Path: return .Unsafe
	case .Busy: return .Busy
	case .IO: return .IO
	case .Out_Of_Memory: return .Out_Of_Memory
	case .Foreign_Store: return .Foreign
	case .Unsupported: return .Unsupported
	case .Indeterminate: return .Indeterminate
	case .Invalid: return .Invalid
	}
	return .Corrupt
}
