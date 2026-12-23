#+build darwin
// Package wblocal is the default local board of one trusted home. One SQLite
// database at HOME/.noko/nokoapp/tasks/tasks.sqlite holds the validated board
// image together with the public identifier and time of every row, published
// in one transaction. Only an edit creates anything. A reader never creates,
// migrates or repairs, and an unknown database is never replaced.
package wblocal

import wb ".."
import store "../store"
import tp "../../topics"
import ts "../../topics/store"
import "core:mem"
import "core:sys/posix"

// Hako's pinned amalgamation archive, built by build:hako-sqlite. Signatures
// match the other users of the same archive.
foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
	@(private)
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
}

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "mkdirat")
	local_mkdirat :: proc(fd: i32, path: cstring, mode: u16) -> i32 ---
}

@(private)
SQLITE_OK :: 0
@(private)
SQLITE_BUSY :: 5
@(private)
SQLITE_LOCKED :: 6
@(private)
SQLITE_NOMEM :: 7
@(private)
SQLITE_CORRUPT :: 11
@(private)
SQLITE_NOTADB :: 26
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
SQLITE_INTEGER :: 1
@(private)
SQLITE_TEXT :: 3
@(private)
SQLITE_BLOB :: 4
@(private)
SQLITE_OPEN_READONLY :: 0x1
@(private)
SQLITE_OPEN_READWRITE :: 0x2

Error :: enum u8 {
	None,
	Missing, // no board storage exists
	Home, // HOME is not an absolute path
	Unsafe,
	Busy,
	Unsupported, // another application's database or schema
	Corrupt,
	IO,
	Indeterminate, // the edit may be committed
	Out_Of_Memory,
}

APP_PARTS := [3]cstring{".noko", "nokoapp", "tasks"}
TOPIC_PARTS := [3]cstring{".noko", "nokoapp", "topics"}
DATABASE_SUFFIX :: "/.noko/nokoapp/tasks/tasks.sqlite"
DATABASE_LEAF :: "tasks.sqlite"
@(private)
SIDE_LEAVES := [3]cstring{"tasks.sqlite-journal", "tasks.sqlite-wal", "tasks.sqlite-shm"}
@(private)
PATH_LIMIT :: 1024
@(private)
APPLICATION_ID :: 1313555012
@(private)
SCHEMA_VERSION :: 1
@(private)
LOCAL_BOT :: tp.MainBot_ID(1)

@(private)
SCHEMA_IMAGE :: "CREATE TABLE noko_board (slot INTEGER PRIMARY KEY CHECK(slot=1), image BLOB NOT NULL) STRICT"
@(private)
SCHEMA_ITEMS :: "CREATE TABLE noko_board_items (task INTEGER PRIMARY KEY, public TEXT NOT NULL UNIQUE, created INTEGER NOT NULL CHECK(created>=0), updated INTEGER NOT NULL CHECK(updated>=0)) STRICT"
@(private)
SCHEMA_COMMENTS :: "CREATE TABLE noko_board_comments (comment INTEGER PRIMARY KEY, public TEXT NOT NULL UNIQUE) STRICT"

Session :: struct {
	db:    rawptr,
	dir:   i32,
	write: bool,
	// A transaction is open and must be rolled back on close.
	open:  bool,
	// The database holds no schema yet.
	blank: bool,
}

// ---------------------------------------------------------------------------
// Custody
// ---------------------------------------------------------------------------

@(private)
owned_dir :: proc(fd: i32, private: bool) -> bool {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !posix.S_ISDIR(st.st_mode) {return false}
	mode := transmute(u16)st.st_mode
	if st.st_uid != posix.geteuid() {return false}
	return private ? mode & 0o777 == 0o700 : mode & 0o022 == 0
}

// The final directory below HOME, opened without following links. An edit
// creates missing components with mode 0700.
@(private)
open_below :: proc(home: string, parts: [3]cstring, create: bool) -> (fd: i32, why: Error) {
	if len(home) < 1 || home[0] != '/' || len(home) + len(DATABASE_SUFFIX) >= PATH_LIMIT {return -1, .Home}
	path: [PATH_LIMIT]u8
	copy(path[:], home)
	cur := i32(posix.open(cstring(&path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if cur < 0 {return -1, posix.errno() == .ENOENT ? .Missing : .Unsafe}
	if !owned_dir(cur, false) {
		posix.close(posix.FD(cur))
		return -1, .Unsafe
	}
	for part, i in parts {
		// An existing entry is judged by the open that follows.
		if create {_ = local_mkdirat(cur, part, 0o700)}
		next := i32(posix.openat(posix.FD(cur), part, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		absent := next < 0 && posix.errno() == .ENOENT
		posix.close(posix.FD(cur))
		if next < 0 {return -1, absent && !create ? .Missing : .Unsafe}
		cur = next
		if !owned_dir(cur, i == len(parts) - 1) {
			posix.close(posix.FD(cur))
			return -1, .Unsafe
		}
	}
	return cur, .None
}

// An owned, private, single link regular file.
@(private)
leaf :: proc(dir: i32, name: cstring) -> (inode: u64, exists: bool, safe: bool) {
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return 0, false, posix.errno() == .ENOENT
	}
	mode := transmute(u16)st.st_mode
	safe = posix.S_ISREG(st.st_mode) && st.st_uid == posix.geteuid() && mode & 0o7777 == 0o600 && st.st_nlink == 1
	return u64(st.st_ino), true, safe
}

// ---------------------------------------------------------------------------
// SQL
// ---------------------------------------------------------------------------

@(private)
sql_error :: proc(rc: i32) -> Error {
	switch rc & 255 {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE: return .None
	case SQLITE_BUSY, SQLITE_LOCKED: return .Busy
	case SQLITE_NOMEM: return .Out_Of_Memory
	case SQLITE_CORRUPT, SQLITE_NOTADB: return .Corrupt
	}
	return .IO
}

@(private)
Arg :: union {
	i64,
	string,
	[]u8,
}

// Arguments stay alive until the statement is finalized, so SQLite borrows them.
@(private)
prepare :: proc(db: rawptr, sql: cstring, args: []Arg) -> (stmt: rawptr, why: Error) {
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != SQLITE_OK {return nil, sql_error(rc)}
	@(static) empty: u8
	for a, i in args {
		index := i32(i + 1)
		switch v in a {
		case i64: rc = sqlite3_bind_int64(stmt, index, v)
		case string:
			// A nil pointer would bind NULL.
			data := raw_data(v)
			if len(v) == 0 {data = &empty}
			rc = sqlite3_bind_text(stmt, index, data, i32(len(v)), nil)
		case []u8:
			data := raw_data(v)
			if len(v) == 0 {data = &empty}
			rc = sqlite3_bind_blob(stmt, index, data, i32(len(v)), nil)
		}
		if rc != SQLITE_OK {
			sqlite3_finalize(stmt)
			return nil, sql_error(rc)
		}
	}
	return stmt, .None
}

// Run one statement to completion, ignoring any row a pragma echoes.
@(private)
run :: proc(db: rawptr, sql: cstring, args: []Arg = nil) -> Error {
	stmt, why := prepare(db, sql, args)
	if why != .None {return why}
	rc := sqlite3_step(stmt)
	fin := sqlite3_finalize(stmt)
	if rc != SQLITE_ROW && rc != SQLITE_DONE {return sql_error(rc)}
	return sql_error(fin)
}

@(private)
scalar :: proc(db: rawptr, sql: cstring, args: []Arg = nil) -> (value: i64, why: Error) {
	stmt := prepare(db, sql, args) or_return
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {return 0, rc == SQLITE_DONE ? .Corrupt : sql_error(rc)}
	if sqlite3_column_type(stmt, 0) != SQLITE_INTEGER {return 0, .Corrupt}
	return sqlite3_column_int64(stmt, 0), .None
}

// Borrowed until the next step or finalize.
@(private)
column_bytes :: proc(stmt: rawptr, col: i32, kind: i32) -> ([]u8, bool) {
	if sqlite3_column_type(stmt, col) != kind {return nil, false}
	data := sqlite3_column_blob(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if n < 0 || n > wb.MAX_IMAGE || (n > 0 && data == nil) {return nil, false}
	return ([^]u8)(data)[:n], true
}

// Exactly the three tables of this schema, or a database never used at all.
@(private)
check_schema :: proc(db: rawptr) -> (blank: bool, why: Error) {
	application := scalar(db, "PRAGMA application_id") or_return
	version := scalar(db, "PRAGMA user_version") or_return
	objects := scalar(db, "SELECT count(*) FROM sqlite_master") or_return
	if application == 0 && version == 0 && objects == 0 {return true, .None}
	exact := scalar(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND sql IN (?1,?2,?3)",
		{string(SCHEMA_IMAGE), string(SCHEMA_ITEMS), string(SCHEMA_COMMENTS)}) or_return
	other := scalar(db, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='table' AND name NOT IN ('noko_board','noko_board_items','noko_board_comments')) OR (type='index' AND sql IS NOT NULL)") or_return
	if application != APPLICATION_ID || version != SCHEMA_VERSION || exact != 3 || other != 0 {return false, .Unsupported}
	return false, .None
}

close :: proc(s: ^Session) {
	if s.db != nil {
		if s.open {_ = run(s.db, "ROLLBACK")}
		sqlite3_close(s.db)
	}
	if s.dir >= 0 {posix.close(posix.FD(s.dir))}
	s^ = {dir = -1}
}

// A reader holds one read transaction. An editor holds the immediate writer
// lock before any fact of the edit is resolved.
open :: proc(home: string, write: bool) -> (s: Session, why: Error) {
	s = Session{dir = -1, write = write}
	s.dir = open_below(home, APP_PARTS, write) or_return
	why = open_database(&s, home)
	if why != .None {close(&s)}
	return
}

@(private)
open_database :: proc(s: ^Session, home: string) -> Error {
	for side in SIDE_LEAVES {
		if _, _, safe := leaf(s.dir, side); !safe {return .Unsafe}
	}
	inode, exists, safe := leaf(s.dir, DATABASE_LEAF)
	if !safe {return .Unsafe}
	if !exists {
		if !s.write {return .Missing}
		made := posix.openat(posix.FD(s.dir), DATABASE_LEAF, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
		if i32(made) >= 0 {
			_ = posix.fchmod(made, {.IRUSR, .IWUSR})
			posix.close(made)
		} else if posix.errno() != .EEXIST {
			return .IO
		}
		inode, exists, safe = leaf(s.dir, DATABASE_LEAF)
		if !exists || !safe {return .Unsafe}
	}
	path: [PATH_LIMIT]u8
	n := copy(path[:], home)
	n += copy(path[n:], DATABASE_SUFFIX)
	flags: i32 = s.write ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
	if rc := sqlite3_open_v2(cstring(&path[0]), &s.db, flags, nil); rc != SQLITE_OK {return sql_error(rc)}
	for pragma in ([]cstring{"PRAGMA busy_timeout=5000", "PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}) {
		run(s.db, pragma) or_return
	}
	again, still, private := leaf(s.dir, DATABASE_LEAF)
	if !still || !private || again != inode {return .Unsafe}
	run(s.db, s.write ? "BEGIN IMMEDIATE" : "BEGIN") or_return
	s.open = true
	s.blank = check_schema(s.db) or_return
	if s.blank && !s.write {return .Missing}
	return .None
}

// ---------------------------------------------------------------------------
// Load and publish
// ---------------------------------------------------------------------------

@(private)
load_state :: proc(db: rawptr, allocator: mem.Allocator) -> (state: wb.State, why: Error) {
	stmt := prepare(db, "SELECT image FROM noko_board WHERE slot=1", nil) or_return
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {return wb.state_init(allocator), .None}
	if rc != SQLITE_ROW {return {}, sql_error(rc)}
	data, ok := column_bytes(stmt, 0, SQLITE_BLOB)
	if !ok {return {}, .Corrupt}
	decoded, dwhy := store.decode(data, allocator)
	if dwhy != .None {return {}, dwhy == .Out_Of_Memory ? .Out_Of_Memory : .Corrupt}
	return decoded, .None
}

@(private)
column_public :: proc(stmt: rawptr, col: i32) -> (wb.Public_ID, bool) {
	text, ok := column_bytes(stmt, col, SQLITE_TEXT)
	if !ok {return {}, false}
	id, parsed := wb.public_parse(string(text))
	if !parsed {return {}, false}
	local := id
	return id, wb.public_text(&local) == string(text)
}

@(private)
load_items :: proc(db: rawptr, reg: ^wb.Registry) -> Error {
	stmt := prepare(db, "SELECT task,public,created,updated FROM noko_board_items ORDER BY task", nil) or_return
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {return .None}
		if rc != SQLITE_ROW {return sql_error(rc)}
		public, ok := column_public(stmt, 1)
		if !ok || len(reg.items) >= wb.MAX_ROWS {return .Corrupt}
		rec := wb.Item_Record{wb.Task_ID(sqlite3_column_int64(stmt, 0)), public, sqlite3_column_int64(stmt, 2), sqlite3_column_int64(stmt, 3)}
		if _, err := append(&reg.items, rec); err != .None {return .Out_Of_Memory}
	}
}

@(private)
load_comments :: proc(db: rawptr, reg: ^wb.Registry) -> Error {
	stmt := prepare(db, "SELECT comment,public FROM noko_board_comments ORDER BY comment", nil) or_return
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {return .None}
		if rc != SQLITE_ROW {return sql_error(rc)}
		public, ok := column_public(stmt, 1)
		if !ok || len(reg.comments) >= wb.MAX_ROWS {return .Corrupt}
		rec := wb.Comment_Record{wb.Comment_ID(sqlite3_column_int64(stmt, 0)), public}
		if _, err := append(&reg.comments, rec); err != .None {return .Out_Of_Memory}
	}
}

// The caller releases both on success.
load :: proc(s: ^Session, allocator := context.allocator) -> (state: wb.State, reg: wb.Registry, why: Error) {
	reg.items = make([dynamic]wb.Item_Record, allocator)
	reg.comments = make([dynamic]wb.Comment_Record, allocator)
	if s.blank {
		state = wb.state_init(allocator)
		return
	}
	state, why = load_state(s.db, allocator)
	if why == .None {why = load_items(s.db, &reg)}
	if why == .None {why = load_comments(s.db, &reg)}
	if why == .None {
		graph, _ := wb.graph_ok(&state)
		if !graph || !wb.registry_valid(&state, &reg) {why = .Corrupt}
	}
	if why != .None {
		wb.state_release(&state)
		wb.registry_release(&reg)
	}
	return
}

@(private)
write_rows :: proc(s: ^Session, image: []u8, reg: ^wb.Registry) -> Error {
	if s.blank {
		for sql in ([]cstring{SCHEMA_IMAGE, SCHEMA_ITEMS, SCHEMA_COMMENTS, "PRAGMA application_id=1313555012", "PRAGMA user_version=1"}) {
			run(s.db, sql) or_return
		}
	}
	for sql in ([]cstring{"DELETE FROM noko_board", "DELETE FROM noko_board_items", "DELETE FROM noko_board_comments"}) {
		run(s.db, sql) or_return
	}
	run(s.db, "INSERT INTO noko_board(slot,image) VALUES (1,?1)", {image}) or_return
	for &r in reg.items {
		run(s.db, "INSERT INTO noko_board_items(task,public,created,updated) VALUES (?1,?2,?3,?4)",
			{i64(r.task), wb.public_text(&r.public), r.created, r.updated}) or_return
	}
	for &r in reg.comments {
		run(s.db, "INSERT INTO noko_board_comments(comment,public) VALUES (?1,?2)", {i64(r.comment), wb.public_text(&r.public)}) or_return
	}
	return .None
}

// Publish one checked candidate. A failure before commit changes nothing.
// A busy commit keeps the transaction and is rolled back by close. Any other
// commit failure is uncertain and is never retried.
commit :: proc(s: ^Session, state: ^wb.State, reg: ^wb.Registry) -> Error {
	if !s.write || !s.open || !wb.registry_valid(state, reg) {return .Corrupt}
	image, ierr := store.encode(state, state.allocator)
	if ierr != .None {return ierr == .Out_Of_Memory ? .Out_Of_Memory : .Corrupt}
	defer delete(image, state.allocator)
	write_rows(s, image, reg) or_return
	why := run(s.db, "COMMIT")
	if why == .Busy {return .Busy}
	s.open = false
	return why == .None ? .None : .Indeterminate
}

// Whether the default topic store of this home lists the topic. Read only.
topic_listed :: proc(home: string, topic: wb.Topic_ID, allocator := context.allocator) -> (listed: bool, why: Error) {
	fd, derr := open_below(home, TOPIC_PARTS, false)
	if derr == .Missing {return false, .None}
	if derr != .None {return false, derr}
	defer posix.close(posix.FD(fd))
	views, err := new([tp.MAX_TOPICS]tp.View, allocator)
	if err != .None {return false, .Out_Of_Memory}
	defer free(views, allocator)
	n, reason := ts.list(fd, LOCAL_BOT, views, allocator)
	#partial switch reason {
	case .None:
	case .Missing: return false, .None
	case .Busy: return false, .Busy
	case .Unsafe: return false, .Unsafe
	case .Out_Of_Memory: return false, .Out_Of_Memory
	case: return false, .Corrupt
	}
	for i in 0 ..< n {
		if views[i].id == topic {return true, .None}
	}
	return false, .None
}
